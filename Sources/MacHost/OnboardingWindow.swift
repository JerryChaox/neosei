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

    var allGranted: Bool { screen && accessibility }

    func refresh() {
        screen = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
        needsRelaunch = screen && !screenAtLaunch
    }

    func requestScreen() {
        CGRequestScreenCaptureAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    func requestAccessibility() {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            guard error == nil else { return }
            DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
        }
    }
}

struct OnboardingView: View {
    static let windowID = "setup"

    let permissions: Permissions
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Neosei", systemImage: "display.2")
                .font(.title3.weight(.semibold))

            VStack(spacing: 10) {
                row("Screen Recording", systemImage: "rectangle.dashed", granted: permissions.screen, allow: permissions.requestScreen)
                row("Accessibility", systemImage: "cursorarrow", granted: permissions.accessibility, allow: permissions.requestAccessibility)
            }

            if permissions.needsRelaunch {
                Button("Relaunch", systemImage: "arrow.clockwise", action: permissions.relaunch)
                    .buttonStyle(.glass)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .transition(.opacity)
            }
        }
        .padding(18)
        .frame(width: 320)
        .animation(.spring(duration: 0.35), value: permissions.screen)
        .animation(.spring(duration: 0.35), value: permissions.accessibility)
        .animation(.spring(duration: 0.35), value: permissions.needsRelaunch)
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

    private func row(_ title: String, systemImage: String, granted: Bool, allow: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: systemImage)
                .frame(width: 22)
            Text(title)
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .transition(.scale.combined(with: .opacity))
            } else {
                Button("Allow", action: allow)
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .transition(.opacity)
            }
        }
    }
}
