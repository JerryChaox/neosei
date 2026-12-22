import AppKit
import CoreGraphics
import Observation
import OSLog
import SharedCore
import SwiftUI

/// Shields attached physical display(s) during a remote Neosei stream using shielding-level black panels
/// (excluded from `ScreenCaptureKit` so the remote desktop remains 100% visible) and a `CGEventTap` that
/// blocks local physical input while passing Neosei's own remote input through.
///
/// Crash-safe by construction: both `NSPanel` windows and `CGEventTap` Mach ports are kernel/WindowServer
/// resources automatically destroyed the instant the process terminates or crashes.
@MainActor @Observable
final class CurtainController {
    private static let enabledKey = "curtainModeEnabled"

    private var machine: CurtainStateMachine
    var isEnabled: Bool { machine.isEnabled }
    var hasPhysicalDisplay: Bool { machine.hasPhysicalDisplay }
    var isShieldActive: Bool { machine.isShieldActive }
    var status: CurtainStatus { machine.status }
    var wireState: Bool? { machine.wireState }

    /// Current curtain window IDs that `ScreenCaptureKit` must exclude from capture.
    var excludedWindowIDs: Set<CGWindowID> {
        Set(panels.compactMap { panel in
            let num = panel.windowNumber
            return num > 0 ? CGWindowID(num) : nil
        })
    }

    @ObservationIgnored var onStateChanged: (@MainActor () -> Void)?
    @ObservationIgnored var onLocalEscape: (@MainActor () -> Void)?
    @ObservationIgnored var onNeedsShieldActivation: (@MainActor () -> Void)?
    @ObservationIgnored var onExcludeWindowIDs: (@MainActor (Set<CGWindowID>) async -> Bool)?

    @ObservationIgnored private var panels: [CurtainPanel] = []
    @ObservationIgnored private let hintModel = CurtainHintModel()
    @ObservationIgnored private var hintTask: Task<Void, Never>?
    @ObservationIgnored private var escapeDetector = CurtainEscapeDetector()

    @ObservationIgnored private var eventTap: CFMachPort?
    @ObservationIgnored private var tapSource: CFRunLoopSource?
    @ObservationIgnored private var tapRetained: Unmanaged<CurtainController>?
    @ObservationIgnored private var fallbackGlobalMonitor: Any?
    @ObservationIgnored private var fallbackLocalMonitor: Any?
    @ObservationIgnored private var screenObserver: NSObjectProtocol?

    init() {
        let saved = UserDefaults.standard.bool(forKey: Self.enabledKey)
        let hasPhysical = !DisplayMirror.onlinePhysicalDisplays().isEmpty
        machine = CurtainStateMachine(isEnabled: saved, isStreaming: false, hasPhysicalDisplay: hasPhysical)

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleScreenParametersChanged() }
        }
    }

    isolated deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        hideAllImmediately()
    }

    // MARK: - State Transitions

    /// Updates user preference (persisted). Caller is responsible for orchestrating shield activation
    /// when `transition.shouldActivateShield` is true so `SCContentFilter` excludes panels before reveal.
    @discardableResult
    func setEnabled(_ enabled: Bool) -> CurtainStateMachine.Transition {
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        let transition = machine.setEnabled(enabled)
        if transition.shouldDeactivateShield {
            hideAllImmediately()
        }
        if transition.wireStateChanged {
            onStateChanged?()
        }
        return transition
    }

    /// Remote preview-card or stream toggle: immediately shields (or unshields) the physical Mac display
    /// without waiting for a stream to start, while keeping remote previews & streams unblocked.
    @discardableResult
    func setRemoteRequested(_ enabled: Bool) -> CurtainStateMachine.Transition {
        let hasPhysical = !DisplayMirror.onlinePhysicalDisplays().isEmpty
        _ = machine.setHasPhysicalDisplay(hasPhysical)
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        let transition = machine.setRemoteRequested(enabled)
        if transition.shouldDeactivateShield {
            hideAllImmediately()
        }
        if transition.wireStateChanged {
            onStateChanged?()
        }
        return transition
    }

    /// Updates streaming lifecycle state. When streaming ends, the physical shield drops immediately and
    /// synchronously so the local Mac screen and keyboard/mouse recover in 0 ms.
    @discardableResult
    func setStreaming(_ streaming: Bool) -> CurtainStateMachine.Transition {
        let hasPhysical = !DisplayMirror.onlinePhysicalDisplays().isEmpty
        _ = machine.setHasPhysicalDisplay(hasPhysical)
        let transition = machine.setStreaming(streaming)
        if transition.shouldDeactivateShield || !streaming {
            hideAllImmediately()
        }
        return transition
    }

    /// Refreshes physical display presence (e.g. before showing settings or starting a stream).
    func refreshPhysicalDisplays() {
        let hasPhysical = !DisplayMirror.onlinePhysicalDisplays().isEmpty
        let transition = machine.setHasPhysicalDisplay(hasPhysical)
        if transition.shouldDeactivateShield {
            hideAllImmediately()
            Task { [weak self] in _ = await self?.onExcludeWindowIDs?([]) }
        }
        if transition.wireStateChanged {
            onStateChanged?()
        }
    }

    // MARK: - Zero-Flicker Shield Control

    /// Creates/orders opaque curtain panels immediately at `alphaValue = 1.0` BEFORE `DisplayMirror` /
    /// `SCStream` starts, so zero sensitive frames flash on physical monitors during stream startup.
    func activateBeforeStreamStart() -> Set<CGWindowID> {
        guard machine.isShieldActive else { return [] }
        ensurePanels(initialAlpha: 1.0)
        for panel in panels {
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        }
        startInputBlocker()
        hostLog.info("Curtain Mode engaged (\(self.panels.count, privacy: .public) panel(s))")
        return excludedWindowIDs
    }

    /// Creates/orders invisible (`alphaValue = 0.005`) panels on-screen so WindowServer registers their
    /// `CGWindowID`s in `SCShareableContent` before `SCStream` excludes them.
    func prepareHiddenPanelsForExclusion() -> Set<CGWindowID> {
        guard machine.isShieldActive else { return [] }
        ensurePanels(initialAlpha: 0.005)
        for panel in panels {
            panel.orderFrontRegardless()
        }
        return excludedWindowIDs
    }

    /// Reveals previously prepared panels once `SCStream` has excluded their window IDs.
    func revealPreparedPanels(animated: Bool = true) {
        guard machine.isShieldActive else {
            hideAllImmediately()
            return
        }
        for panel in panels {
            panel.orderFrontRegardless()
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 1.0
                }
            } else {
                panel.alphaValue = 1.0
            }
        }
        startInputBlocker()
        hostLog.info("Curtain Mode revealed (\(self.panels.count, privacy: .public) panel(s))")
    }

    /// Synchronizes panel frames to current `NSScreen.screens` (e.g. after `DisplayMirror` activates or resizes).
    /// Returns any newly added panels' full window ID set if a brand-new screen appeared.
    @discardableResult
    func syncPanelFrames() -> Bool {
        guard machine.isShieldActive, !panels.isEmpty else { return false }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return false }

        var addedPanels: [CurtainPanel] = []
        for (index, screen) in screens.enumerated() {
            if index < panels.count {
                let panel = panels[index]
                if panel.frame != screen.frame {
                    panel.setFrame(screen.frame, display: true)
                }
                panel.orderFrontRegardless()
            } else {
                let panel = makePanel(for: screen, alpha: 0.005, showsHint: false)
                panel.orderFrontRegardless()
                panels.append(panel)
                addedPanels.append(panel)
            }
        }
        if panels.count > screens.count {
            let extras = panels.suffix(from: screens.count)
            for panel in extras {
                panel.orderOut(nil)
                panel.close()
            }
            panels.removeLast(panels.count - screens.count)
        }
        if !addedPanels.isEmpty {
            let ids = excludedWindowIDs
            Task { [weak self] in
                guard let self else { return }
                let excluded = await self.onExcludeWindowIDs?(ids) ?? true
                guard self.machine.isShieldActive, excluded else { return }
                for panel in addedPanels where self.panels.contains(where: { $0 === panel }) {
                    panel.alphaValue = 1.0
                }
            }
            return true
        }
        return false
    }

    /// Synchronous, zero-await full teardown: removes input blocker and destroys all curtain panels immediately.
    /// Safe to call from `endSession`, `willTerminateNotification`, `deinit`, or local escape.
    func hideAllImmediately() {
        stopInputBlocker()
        hintTask?.cancel()
        hintTask = nil
        hintModel.visible = false
        escapeDetector.reset()
        guard !panels.isEmpty else { return }
        for panel in panels {
            panel.alphaValue = 0
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        hostLog.info("Curtain Mode lifted")
    }

    // MARK: - Panels

    private func ensurePanels(initialAlpha: CGFloat) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        for (index, screen) in screens.enumerated() {
            if index < panels.count {
                panels[index].setFrame(screen.frame, display: true)
            } else {
                panels.append(makePanel(for: screen, alpha: initialAlpha, showsHint: index == 0))
            }
        }
        if panels.count > screens.count {
            for panel in panels.suffix(from: screens.count) {
                panel.orderOut(nil)
                panel.close()
            }
            panels.removeLast(panels.count - screens.count)
        }
    }

    private func makePanel(for screen: NSScreen, alpha: CGFloat, showsHint: Bool) -> CurtainPanel {
        let panel = CurtainPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .black
        panel.isOpaque = true
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.sharingType = .none
        panel.alphaValue = alpha
        if showsHint {
            let hosting = NSHostingView(rootView: CurtainSurfaceView(model: hintModel))
            hosting.frame = CGRect(origin: .zero, size: screen.frame.size)
            hosting.autoresizingMask = [.width, .height]
            panel.contentView = hosting
        }
        return panel
    }

    private func handleScreenParametersChanged() {
        let hasPhysical = !DisplayMirror.onlinePhysicalDisplays().isEmpty
        let transition = machine.setHasPhysicalDisplay(hasPhysical)
        if transition.shouldDeactivateShield {
            hideAllImmediately()
            Task { [weak self] in _ = await self?.onExcludeWindowIDs?([]) }
            if transition.wireStateChanged { onStateChanged?() }
            return
        }
        if transition.shouldActivateShield {
            onNeedsShieldActivation?()
            if transition.wireStateChanged { onStateChanged?() }
            return
        }
        if transition.wireStateChanged {
            onStateChanged?()
        }
        if machine.isShieldActive {
            syncPanelFrames()
        }
    }

    // MARK: - Local Input Blocker & Emergency Escape

    private func startInputBlocker() {
        guard eventTap == nil && fallbackGlobalMonitor == nil else { return }
        escapeDetector.reset()

        let blockedTypes: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .mouseMoved, .scrollWheel,
        ]
        let mask = blockedTypes.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let retained = Unmanaged.passRetained(self)

        if let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, info in
                let controller = Unmanaged<CurtainController>.fromOpaque(info!).takeUnretainedValue()
                let swallow = MainActor.assumeIsolated { controller.handleTapEvent(type, event) }
                return swallow ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: retained.toOpaque()
        ) {
            eventTap = tap
            tapRetained = retained
            tapSource = CFMachPortCreateRunLoopSource(nil, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            return
        }

        // Accessibility permission may not be granted yet: keep emergency exit alive via NSEvent monitors.
        retained.release()
        hostLog.warning("Curtain CGEventTap unavailable; falling back to key monitors for local escape")
        fallbackGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handleFallbackKeyDown(event) }
        }
        fallbackLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handleFallbackKeyDown(event) }
            return event
        }
    }

    private func stopInputBlocker() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let tapSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        eventTap = nil
        tapSource = nil
        tapRetained?.release()
        tapRetained = nil

        if let monitor = fallbackGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            fallbackGlobalMonitor = nil
        }
        if let monitor = fallbackLocalMonitor {
            NSEvent.removeMonitor(monitor)
            fallbackLocalMonitor = nil
        }
    }

    /// Returns `true` to swallow a local physical event, `false` to pass through remote Neosei events.
    private func handleTapEvent(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap, machine.isShieldActive {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return false
        }
        guard machine.isShieldActive else { return false }

        // Always pass Neosei's own remotely injected CGEvents straight through.
        let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
        let tag = event.getIntegerValueField(.eventSourceUserData)
        if pid == Int64(getpid()) || tag == InputInjector.remoteEventTag {
            return false
        }

        switch type {
        case .keyDown:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let modifiers = Self.keyModifiers(from: event.flags)
            if escapeDetector.handleKeyDown(
                keyCode: keyCode,
                modifiers: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime
            ) {
                triggerLocalEscape()
                return true
            }
            flashHint()
            return true
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            flashHint()
            return true
        default:
            return true
        }
    }

    private func handleFallbackKeyDown(_ event: NSEvent) {
        guard machine.isShieldActive else { return }
        let modifiers = Self.keyModifiers(from: event.modifierFlags)
        if escapeDetector.handleKeyDown(
            keyCode: event.keyCode,
            modifiers: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime
        ) {
            triggerLocalEscape()
        } else {
            flashHint()
        }
    }

    private func triggerLocalEscape() {
        hostLog.info("Local escape shortcut triggered; lifting Curtain Mode")
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        let transition = machine.localEscapeTriggered()
        hideAllImmediately()
        if transition.wireStateChanged {
            onStateChanged?()
        }
        onLocalEscape?()
    }

    private func flashHint() {
        hintTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) {
            hintModel.visible = true
        }
        hintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeIn(duration: 0.35)) {
                self.hintModel.visible = false
            }
        }
    }

    private static func keyModifiers(from flags: CGEventFlags) -> KeyModifiers {
        var result: KeyModifiers = []
        if flags.contains(.maskShift) { result.insert(.shift) }
        if flags.contains(.maskControl) { result.insert(.control) }
        if flags.contains(.maskAlternate) { result.insert(.option) }
        if flags.contains(.maskCommand) { result.insert(.command) }
        return result
    }

    private static func keyModifiers(from flags: NSEvent.ModifierFlags) -> KeyModifiers {
        var result: KeyModifiers = []
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.command) { result.insert(.command) }
        return result
    }
}

/// Borderless shielding panel that is never clamped below the menu bar and never steals key/main focus.
private final class CurtainPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor @Observable
private final class CurtainHintModel {
    var visible = false
}

/// Pure black display cover; briefly reveals a minimal Liquid Glass exit hint only when local input is blocked.
private struct CurtainSurfaceView: View {
    let model: CurtainHintModel

    var body: some View {
        ZStack {
            Color.black
            if model.visible {
                HStack(spacing: 10) {
                    Image(systemName: "eye.slash.fill")
                    Text("Curtain Mode")
                    Text("⌃⌥⌘C")
                        .font(.caption.monospaced().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.white.opacity(0.1), in: .capsule)
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .glassEffect(.regular.tint(.black.opacity(0.55)), in: .capsule)
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
    }
}
