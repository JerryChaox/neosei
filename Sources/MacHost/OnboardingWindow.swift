import AppKit
import ApplicationServices
import CoreGraphics
import Observation
import SwiftUI

@MainActor @Observable
final class Permissions {
    private(set) var screen = CGPreflightScreenCaptureAccess()
    private(set) var accessibility = AXIsProcessTrusted()
    /// SCStream only sees a Screen Recording grant made after launch once the process restarts.
    private(set) var needsRelaunch = false
    @ObservationIgnored private let screenAtLaunch = CGPreflightScreenCaptureAccess()
    @ObservationIgnored private lazy var hud = PermissionHUDController(permissions: self)

    /// macOS force-quits the app after a Screen Recording grant; this checkpoint lets the relaunched
    /// process pick the setup flow back up instead of starting cold.
    private static let checkpointKey = "neosei.onboarding.activeAt"
    private static let checkpointLifetime: TimeInterval = 120

    var allGranted: Bool { screen && accessibility }
    var needsAttention: Bool { !allGranted || needsRelaunch }

    init() {
        let activeAt = UserDefaults.standard.double(forKey: Self.checkpointKey)
        guard activeAt > 0, Date().timeIntervalSince1970 - activeAt < Self.checkpointLifetime else { return }
        // Scenes and screens are not ready during App.init.
        DispatchQueue.main.async { self.resumeOnboarding() }
    }

    private func resumeOnboarding() {
        if allGranted {
            Self.clearCheckpoint()
            hud.resume(missing: nil)
            NSApplication.shared.activate()
        } else {
            hud.resume(missing: accessibility ? .screen : .accessibility)
        }
    }

    private static func markCheckpoint() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: checkpointKey)
    }

    private static func clearCheckpoint() {
        UserDefaults.standard.removeObject(forKey: checkpointKey)
    }

    func refresh() {
        screen = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
        needsRelaunch = screen && !screenAtLaunch
        if allGranted && !needsRelaunch { Self.clearCheckpoint() }
    }

    func request(_ permission: Permission) {
        switch permission {
        case .screen: requestScreen()
        case .accessibility: requestAccessibility()
        }
    }

    func requestScreen() {
        Self.markCheckpoint()
        hud.show(.screen)
        CGRequestScreenCaptureAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    func requestAccessibility() {
        Self.markCheckpoint()
        hud.show(.accessibility)
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func relaunch() {
        Self.markCheckpoint()
        NSApplication.shared.relaunch()
    }
}

extension NSApplication {
    /// Launching takes a moment, so `isStillWanted` decides at the end which of the two instances stays.
    func relaunch(activates: Bool = true, isStillWanted: @escaping @MainActor @Sendable () -> Bool = { true }) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = activates
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { replacement, error in
            if let error { hostLog.error("Relaunch failed: \(error.localizedDescription, privacy: .public)") }
            guard let replacement else { return }
            DispatchQueue.main.async {
                if isStillWanted() {
                    NSApplication.shared.terminate(nil)
                } else {
                    replacement.terminate()
                }
            }
        }
    }
}

enum Permission {
    case screen, accessibility

    var title: String {
        switch self {
        case .screen: "Screen Recording"
        case .accessibility: "Accessibility"
        }
    }

    var systemImage: String {
        switch self {
        case .screen: "rectangle.dashed"
        case .accessibility: "cursorarrow"
        }
    }
}

private struct AppLogo: View {
    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        Image(nsImage: NSApplication.shared.applicationIconImage)
            .resizable()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

// MARK: - Setup Card

struct OnboardingView: View {
    static let windowID = "setup"

    let permissions: Permissions
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 10) {
                AppLogo(size: 56, cornerRadius: 14)
                Text("Neosei")
                    .font(.title2.weight(.semibold))
            }

            VStack(spacing: 10) {
                // Accessibility first: only the Screen Recording grant makes macOS restart the app, so it goes last.
                row(.accessibility, granted: permissions.accessibility, allow: permissions.requestAccessibility)
                row(.screen, granted: permissions.screen, allow: permissions.requestScreen)
            }

            if permissions.needsRelaunch {
                Button("Relaunch", systemImage: "arrow.clockwise", action: permissions.relaunch)
                    .buttonStyle(.glass)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(24)
        .frame(width: 340)
        .glassEffect(.regular, in: .rect(cornerRadius: 28, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Button("Close", systemImage: "xmark") { dismissWindow(id: Self.windowID) }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 24, height: 24)
                .contentShape(.circle)
                .padding(12)
        }
        .shadow(color: .black.opacity(0.18), radius: 24, y: 12)
        // Room for the shadow inside the transparent window.
        .padding(32)
        .background(TransparentWindow())
        .containerBackground(.clear, for: .window)
        .ignoresSafeArea()
        .animation(.spring(duration: 0.4), value: permissions.screen)
        .animation(.spring(duration: 0.4), value: permissions.accessibility)
        .animation(.spring(duration: 0.4), value: permissions.needsRelaunch)
        .onAppear { NSApplication.shared.activate() }
        .task {
            while !Task.isCancelled {
                permissions.refresh()
                if permissions.allGranted && !permissions.needsRelaunch {
                    dismissWindow(id: Self.windowID)
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func row(_ permission: Permission, granted: Bool, allow: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: permission.systemImage)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 32, height: 32)
                .background(.primary.opacity(0.07), in: .circle)
            Text(permission.title)
                .font(.body.weight(.medium))
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.green)
                    .symbolEffect(.bounce, value: granted)
                    .transition(.scale.combined(with: .opacity))
            } else {
                Button("Allow", action: allow)
                    .buttonStyle(.glass)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.primary.opacity(0.05), in: .rect(cornerRadius: 14, style: .continuous))
    }
}

/// Strips the hosting window down to the glass card: no chrome, no fill, draggable anywhere.
private struct TransparentWindow: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowConfigurator() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowConfigurator: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.isMovableByWindowBackground = true
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = true
            }
        }
    }
}

// MARK: - Bottom HUD Pill

/// A floating pill at the bottom of the screen that stays above System Settings while the user flips a permission,
/// reacting the moment it is granted.
@MainActor
final class PermissionHUDController {
    @MainActor @Observable
    final class Model {
        var focus = Permission.screen
        var visible = false
        /// Set when resuming after a relaunch: the pill itself offers the next grant.
        var offersAllow = false
    }

    private static let panelSize = CGSize(width: 440, height: 96)

    private let permissions: Permissions
    private let model = Model()
    private var panel: NSPanel?
    private var pollTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?
    private var dismissDelay = Duration.seconds(1.8)

    init(permissions: Permissions) {
        self.permissions = permissions
    }

    /// Tracks a grant the user just started in System Settings.
    func show(_ focus: Permission) {
        present(focus: focus, offersAllow: false, dismissDelay: .seconds(1.8))
    }

    /// Picks up after a relaunch: `Ready` when nothing is missing, otherwise a one-click `Allow` for what is.
    func resume(missing: Permission?) {
        present(focus: missing ?? .screen, offersAllow: missing != nil, dismissDelay: .seconds(2.5))
    }

    private func present(focus: Permission, offersAllow: Bool, dismissDelay: Duration) {
        dismissTask?.cancel()
        dismissTask = nil
        self.dismissDelay = dismissDelay
        model.focus = focus
        model.offersAllow = offersAllow
        let panel = panel ?? makePanel()
        self.panel = panel
        position(panel)
        panel.orderFrontRegardless()
        withAnimation(.spring(duration: 0.5, bounce: 0.25)) { model.visible = true }
        startPolling()
    }

    func hide() {
        pollTask?.cancel()
        pollTask = nil
        dismissTask?.cancel()
        dismissTask = nil
        withAnimation(.spring(duration: 0.4)) { model.visible = false }
        let panel = panel
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            if !model.visible { panel?.orderOut(nil) }
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                withAnimation(.spring(duration: 0.4)) { self.permissions.refresh() }
                self.scheduleDismissIfReady()
                try? await Task.sleep(for: .milliseconds(800))
            }
        }
    }

    /// Glides away shortly after the focused permission lands, unless a relaunch is still needed.
    private func scheduleDismissIfReady() {
        let granted = model.focus == .screen ? permissions.screen : permissions.accessibility
        guard granted, !permissions.needsRelaunch else {
            dismissTask?.cancel()
            dismissTask = nil
            return
        }
        guard dismissTask == nil else { return }
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: self?.dismissDelay ?? .seconds(1.8))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // System Settings takes focus while the user grants access; the pill must survive that.
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = NSHostingView(rootView: PermissionHUDView(
            model: model, permissions: permissions, onClose: { [weak self] in self?.hide() }
        ))
        return panel
    }

    private func position(_ panel: NSPanel) {
        guard let frame = NSScreen.main?.visibleFrame else { return }
        panel.setFrameOrigin(CGPoint(x: frame.midX - Self.panelSize.width / 2, y: frame.minY + 28))
    }
}

private struct PermissionHUDView: View {
    let model: PermissionHUDController.Model
    let permissions: Permissions
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            if model.visible {
                GlassEffectContainer {
                    HStack(spacing: 12) {
                        AppLogo(size: 26, cornerRadius: 7)
                        status
                        Button("Close", systemImage: "xmark", action: onClose)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 16)
                    .padding(.vertical, 8)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 8)
        // The panel never activates Neosei, which would otherwise render its buttons as if disabled.
        .environment(\.controlActiveState, .key)
        .animation(.spring(duration: 0.4), value: permissions.screen)
        .animation(.spring(duration: 0.4), value: permissions.accessibility)
    }

    @ViewBuilder
    private var status: some View {
        let granted = model.focus == .screen ? permissions.screen : permissions.accessibility
        if permissions.needsRelaunch {
            grantedLabel("Enabled")
            Button("Relaunch", action: permissions.relaunch)
                .buttonStyle(.glass)
                .controlSize(.small)
        } else if permissions.allGranted {
            grantedLabel("Ready")
        } else if granted {
            grantedLabel("Enabled")
        } else {
            HStack(spacing: 8) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(.orange)
                    .symbolEffect(.pulse)
                Text(model.focus.title)
                    .font(.callout.weight(.medium))
                if model.offersAllow {
                    Button("Allow") { permissions.request(model.focus) }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
            }
            .transition(.opacity)
        }
    }

    private func grantedLabel(_ title: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .symbolEffect(.bounce, value: title)
            Text(title)
                .font(.callout.weight(.medium))
        }
        .transition(.scale.combined(with: .opacity))
    }
}
