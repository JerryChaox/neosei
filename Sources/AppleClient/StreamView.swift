import SharedCore
import SwiftUI

struct StreamView: View {
    let mac: MacEntry
    let directory: MacDirectory
    let onExit: () -> Void

    @State private var session: ClientSession
    /// Each layout keeps its own pointer mode: a fold must not leave Portrait Split's Mac screen
    /// acting as the trackpad the full-screen canvas was.
    @State private var fullMode: PointerMode = .touch
    @State private var splitMode: PointerMode = .touch
    @State private var keyboardActive = false
    /// The unlock pill's own password field has the keyboard.
    @State private var enteringPassword = false
    /// The bottom safe-area inset as it is without a keyboard, remembered while one is up.
    @State private var restingBottomInset: CGFloat = 0
    @State private var hoveringChrome = false
    @State private var chromeHidden = false
    @State private var isZoomed = false
    @State private var resetZoomToken = 0
    @State private var wasBackgrounded = false
    /// Set by the user's own exit, so the "closed" pill does not flash while the view animates out.
    @State private var isExiting = false
    @Environment(\.scenePhase) private var scenePhase

    init(
        mac: MacEntry,
        directory: MacDirectory,
        onLearnedMacAddress: ((String, String) -> Void)? = nil,
        onExit: @escaping () -> Void
    ) {
        self.mac = mac
        self.directory = directory
        self.onExit = onExit
        let learnedMacAddress: @MainActor (String, String) -> Void = { hostID, macAddress in
            directory.recordMacAddress(macAddress, for: hostID)
            onLearnedMacAddress?(hostID, macAddress)
        }
        _session = State(initialValue: ClientSession(
            target: mac.target,
            initialRoute: mac.route,
            candidatesProvider: { directory.candidates(for: mac) },
            onResolvedIdentity: { hostID, hostName, target in
                directory.recordIdentity(hostID: hostID, hostName: hostName, for: target)
            },
            onUpdatedTailscaleHosts: { hostID, hostName, hosts in
                directory.recordTailscaleHosts(hosts, forHostID: hostID, hostName: hostName)
            },
            onLearnedMacAddress: learnedMacAddress
        ))
    }

    var body: some View {
        stage
            .background(.black)
            #if os(iOS)
            .statusBarHidden()
            .persistentSystemOverlays(.hidden)
            .onAppear {
                UIApplication.shared.isIdleTimerDisabled = true
                OrientationController.shared.enterStream()
            }
            .onDisappear {
                UIApplication.shared.isIdleTimerDisabled = false
                OrientationController.shared.set(.portrait)
            }
            #else
            .overlay {
                if !isExiting { status }
            }
            .overlay {
                if !chromeHidden {
                    StreamChrome(session: session, hovering: $hoveringChrome, onDisconnect: exit)
                        .transition(.opacity)
                }
            }
            .toolbar(removing: .title)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            #endif
            .task { session.connect() }
            // Also covers a Mac window closed by its traffic light, which never reaches `exit()`.
            .onDisappear { session.disconnect() }
            .onChange(of: scenePhase) { _, phase in
                session.setAppActive(phase == .active)
                if phase == .background {
                    wasBackgrounded = true
                    #if os(iOS)
                    session.stopTalking()
                    #endif
                } else if phase == .active, wasBackgrounded {
                    wasBackgrounded = false
                    session.resumeFromBackground()
                }
            }
            .preferredColorScheme(.dark)
    }

    #if os(iOS)
    /// Everything is placed by `StreamLayout` in window coordinates. The reader itself stays inside
    /// the safe area, keyboard included, so it always knows where both are.
    private var stage: some View {
        GeometryReader { geo in
            let bottomInset = geo.safeAreaInsets.bottom
            let layout = StreamLayout(
                geo,
                keyboardActive: keyboardActive,
                restingBottomInset: bottomInset < StreamLayout.keyboardMinimumHeight ? bottomInset : restingBottomInset
            )
            let mode = layout.isSplit ? $splitMode : $fullMode
            let splitStream = layout.isSplit && isStreaming
            ZStack(alignment: .topLeading) {
                // Only with a stream to drive, and dropped while the software keyboard leaves it no room.
                if splitStream, layout.trackpad.height > 44 {
                    let pad = ConcentricRectangle(corners: .concentric(minimum: .fixed(28)))
                    IOSTrackpadSurface(session: session, onToggleChrome: toggleChrome)
                        .background(.white.opacity(0.08))
                        .clipShape(pad)
                        .overlay { pad.stroke(.white.opacity(0.12), lineWidth: 1) }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                        .padding(.top, 2)
                        .placed(in: layout.trackpad)
                        .transition(.opacity)
                }
                IOSStreamCanvas(
                    session: session,
                    mode: mode.wrappedValue,
                    softKeyboard: keyboardActive,
                    capturesKeyboard: !isPairing && !enteringPassword,
                    hidesPointer: isStreaming,
                    obscuredBottom: layout.obscuredBottom,
                    resetZoomToken: resetZoomToken,
                    onMetrics: { session.updateViewport($0) },
                    onZoomStateChanged: { zoomed in
                        withAnimation(.spring(duration: 0.25)) { isZoomed = zoomed }
                    },
                    onSoftKeyboardChanged: { active in
                        withAnimation(.spring(duration: 0.3)) { keyboardActive = active }
                    },
                    onToggleChrome: toggleChrome
                )
                .placed(in: layout.canvas)
                // Portrait Split docks one unified bar between the Mac screen and the trackpad, riding
                // the keyboard while it is up; landscape shows its key row only above the keyboard.
                if splitStream {
                    PortraitSplitBar(
                        session: session,
                        mode: mode,
                        keyboardActive: $keyboardActive,
                        isZoomed: isZoomed,
                        onResetZoom: { resetZoomToken &+= 1 },
                        onRotateToLandscape: layout.steersOrientation ? {
                            OrientationController.shared.set(.allButUpsideDown, preferred: .landscapeRight)
                        } : nil,
                        onDisconnect: exit
                    )
                    .padding(.horizontal, 10)
                    .placed(in: layout.bar)
                    .transition(.opacity)
                } else if isStreaming, keyboardActive {
                    KeyboardAccessoryBar(session: session, keyboardActive: $keyboardActive)
                        .padding(.horizontal, 8)
                        .placed(in: layout.bar)
                        .transition(.opacity)
                }
                if !isExiting {
                    status
                        .placed(in: layout.visible)
                }
                // A live microphone always shows.
                if !chromeHidden || session.isTalking, !splitStream {
                    LandscapeCornerChrome(
                        session: session,
                        mode: mode,
                        keyboardActive: $keyboardActive,
                        isZoomed: isZoomed,
                        isSplit: layout.isSplit,
                        steersOrientation: layout.steersOrientation,
                        cornerInset: layout.chromeCornerInset,
                        onResetZoom: { resetZoomToken &+= 1 },
                        onDisconnect: exit
                    )
                    .placed(in: layout.content)
                    .transition(.opacity)
                }
                // Above the chrome: expanded, it covers the screen with a layer that swallows the first tap.
                unlockHUD
                    .placed(in: layout.hud)
            }
            .frame(width: layout.window.width, height: layout.window.height, alignment: .topLeading)
            .offset(x: -geo.safeAreaInsets.leading, y: -geo.safeAreaInsets.top)
            .animation(.spring(duration: 0.3), value: keyboardActive)
            // The viewport itself is reported by the platform view, which knows the real refresh rate.
            .onChange(of: layout.canvas.size) {
                isZoomed = false
            }
            // Portrait Split has no chrome to hide, so a rotation never comes back to a hidden one.
            .onChange(of: layout.isSplit) {
                chromeHidden = false
            }
            .onChange(of: bottomInset, initial: true) { _, inset in
                if inset < StreamLayout.keyboardMinimumHeight { restingBottomInset = inset }
            }
            // An upward stroke from the foot of the trackpad belongs to the Mac, not to the Home Indicator.
            .defersSystemGestures(on: layout.isSplit ? .bottom : [])
        }
    }
    #else
    private var stage: some View {
        ZStack {
            VideoDecoderView(decoder: session.decoder) { session.updateViewport($0) }
            InputSurface(
                session: session,
                hideLocalCursor: isStreaming && !hoveringChrome,
                capturesKeyboard: !isPairing && !enteringPassword,
                onToggleChrome: toggleChrome
            )
            unlockHUD
        }
        .clipped()
        .ignoresSafeArea()
    }
    #endif

    @ViewBuilder
    private var unlockHUD: some View {
        if case let .streaming(hostName) = session.connectionState {
            UnlockPill(
                hostID: session.resolvedHostID ?? mac.hostID,
                hostName: hostName.isEmpty ? mac.name : hostName,
                isLocked: session.hostIsLocked,
                promptsUnasked: !session.lockedFromHere,
                isEntering: $enteringPassword,
                isHovered: $hoveringChrome,
                onPassword: { session.sendUnlock(password: $0) }
            )
            // The field replaces the Mac's keyboard for as long as it is up.
            .onChange(of: enteringPassword) { _, entering in
                if entering { keyboardActive = false }
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch session.connectionState {
        case .idle, .connecting:
            ProgressView()
                .controlSize(.large)
                .tint(.white)
        case .failed, .closed:
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                if let reason = failureReason, !reason.isEmpty {
                    Text(reason)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }
                Button("Retry", systemImage: "arrow.clockwise") { session.connect() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                Button("Close", systemImage: "xmark", action: exit)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
            }
            .font(.title3)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .fixedSize()
            .glassEffect(.regular.interactive(), in: .capsule)
        case let .awaitingApproval(hostName):
            PairingCard(hostName: hostName, invalidCode: false, awaitingHostTrust: true, onSubmit: session.submitPairingCode, onCancel: exit)
        case let .pairingRequired(hostName, invalidCode):
            PairingCard(hostName: hostName, invalidCode: invalidCode, awaitingHostTrust: false, onSubmit: session.submitPairingCode, onCancel: exit)
        case let .sessionBusy(hostName, activeClientName):
            BusyCard(hostName: hostName, activeClientName: activeClientName, onTakeOver: session.confirmTakeOver, onCancel: exit)
        case .reconnecting:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("Reconnecting")
                    .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
        case .streaming:
            EmptyView()
        }
    }

    private var isStreaming: Bool {
        if case .streaming = session.connectionState { return true }
        return false
    }

    private var isPairing: Bool {
        switch session.connectionState {
        case .pairingRequired, .awaitingApproval, .sessionBusy: true
        default: false
        }
    }

    private var failureReason: String? {
        if case let .failed(reason) = session.connectionState { return reason }
        return nil
    }

    private func exit() {
        isExiting = true
        #if os(iOS)
        OrientationController.shared.set(.portrait)
        #endif
        session.disconnect()
        onExit()
    }

    private func toggleChrome() {
        withAnimation(.spring(duration: 0.3)) { chromeHidden.toggle() }
        hoveringChrome = false
    }
}

// MARK: - Pairing

/// Confirmation card when another user is actively streaming this Mac; prevents accidental takeover.
private struct BusyCard: View {
    let hostName: String
    let activeClientName: String
    let onTakeOver: () -> Void
    let onCancel: () -> Void

    private var deviceSymbol: String {
        let lower = hostName.lowercased()
        if lower.contains("macbook") || lower.contains("laptop") { return "laptopcomputer" }
        if lower.contains("mini") { return "macmini" }
        if lower.contains("studio") { return "macstudio" }
        return "desktopcomputer"
    }

    var body: some View {
        VStack(spacing: 18) {
            Label(hostName, systemImage: deviceSymbol)
                .font(.headline)
                .lineLimit(1)
            HStack(spacing: 8) {
                Circle()
                    .fill(.orange)
                    .frame(width: 7, height: 7)
                Text(activeClientName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 12) {
                Button("Cancel", action: onCancel)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                Button("Take Over", action: onTakeOver)
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
            }
            .controlSize(.regular)
        }
        .padding(26)
        .frame(width: 300)
        .glassEffect(.regular, in: .rect(cornerRadius: 28, style: .continuous))
        .shadow(color: .black.opacity(0.28), radius: 24, y: 12)
    }
}

/// Six-digit code entry for a host that doesn't trust this device yet; submits on the sixth digit.
private struct PairingCard: View {
    let hostName: String
    let invalidCode: Bool
    let awaitingHostTrust: Bool
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    @State private var code = ""
    @State private var showCodeEntry: Bool
    @State private var shakes: CGFloat = 0
    @FocusState private var focused: Bool

    private static let length = 6

    init(
        hostName: String,
        invalidCode: Bool,
        awaitingHostTrust: Bool,
        onSubmit: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.hostName = hostName
        self.invalidCode = invalidCode
        self.awaitingHostTrust = awaitingHostTrust
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _showCodeEntry = State(initialValue: !awaitingHostTrust || invalidCode)
    }

    var body: some View {
        VStack(spacing: 18) {
            Label(hostName, systemImage: "lock.shield")
                .font(.headline)
                .lineLimit(1)
            if awaitingHostTrust && !showCodeEntry {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Trust on \(hostName)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                .padding(.vertical, 6)
                HStack(spacing: 16) {
                    Button("Use Code") {
                        withAnimation(.spring(duration: 0.3)) { showCodeEntry = true }
                        Task {
                            try? await Task.sleep(for: .milliseconds(120))
                            focused = true
                        }
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    Button("Cancel", action: onCancel)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
            } else {
                digits
                    .background {
                        TextField("", text: $code)
                            .textFieldStyle(.plain)
                            .focusEffectDisabled()
                            .focused($focused)
                            .textContentType(.oneTimeCode)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                            .opacity(0.01)
                    }
                    .contentShape(.rect)
                    .onTapGesture { focused = true }
                    .modifier(Shake(phase: shakes))
                Button("Cancel", action: onCancel)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(28)
        .frame(width: 300)
        .glassEffect(.regular, in: .rect(cornerRadius: 28, style: .continuous))
        .task {
            if invalidCode {
                showCodeEntry = true
                withAnimation(.linear(duration: 0.4)) { shakes += 1 }
            }
            if showCodeEntry {
                // The stream's input surface claims first responder as it lands in the window; focus after it.
                try? await Task.sleep(for: .milliseconds(150))
                focused = true
            }
        }
        .onChange(of: code) { _, newValue in
            let digitsOnly = String(newValue.filter(\.isWholeNumber).prefix(Self.length))
            if digitsOnly != newValue {
                code = digitsOnly
            } else if digitsOnly.count == Self.length {
                onSubmit(digitsOnly)
            }
        }
    }

    private var digits: some View {
        let entered = Array(code)
        return HStack(spacing: 6) {
            ForEach(0..<Self.length, id: \.self) { index in
                Text(index < entered.count ? String(entered[index]) : "0")
                    .foregroundStyle(digitStyle(filled: index < entered.count))
                    .padding(.leading, index == 3 ? 12 : 0)
            }
        }
        .font(.system(size: 34, weight: .semibold, design: .monospaced))
    }

    private func digitStyle(filled: Bool) -> AnyShapeStyle {
        if filled { return AnyShapeStyle(.primary) }
        return invalidCode && code.isEmpty ? AnyShapeStyle(.red.opacity(0.6)) : AnyShapeStyle(.tertiary)
    }
}

private struct Shake: GeometryEffect {
    var phase: CGFloat

    var animatableData: CGFloat {
        get { phase }
        set { phase = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 8 * sin(phase * .pi * 6), y: 0))
    }
}

// MARK: - Layout

#if os(iOS)
/// Where everything sits, in window coordinates: a full-screen canvas everywhere, except an iPhone
/// held upright, where the Mac screen takes the top 57%, above one slim bar and a dedicated trackpad:
/// any more, and the bar riding the keyboard covers its foot.
/// The canvas never moves or resizes for the keyboard; `obscuredBottom` says how much of it is covered.
@MainActor
struct StreamLayout {
    static let barZone: CGFloat = 48
    static let keyRowZone: CGFloat = 60
    static let splitCanvasRatio: CGFloat = 0.57
    /// No resting safe-area inset is this tall: a bottom inset beyond it is the keyboard.
    static let keyboardMinimumHeight: CGFloat = 80

    let window: CGSize
    let isSplit: Bool
    /// False where the screen rotates freely, so there is nothing for a rotate button to do.
    let steersOrientation: Bool
    /// The window less the insets this screen keeps the Mac clear of.
    let content: CGRect
    /// `content` down to the keyboard.
    let visible: CGRect
    let canvas: CGRect
    /// Portrait Split's bar, or the landscape key row above the keyboard.
    let bar: CGRect
    let trackpad: CGRect
    let obscuredBottom: CGFloat
    let chromeCornerInset: CGFloat

    /// The part of the Mac screen still in view.
    var hud: CGRect {
        // A keyboard the Mac isn't using (the unlock field's) obscures nothing, yet still covers the screen.
        let bottom = min(canvas.maxY - obscuredBottom, visible.maxY)
        return CGRect(x: canvas.minX, y: canvas.minY, width: canvas.width, height: max(bottom - canvas.minY, 0))
    }

    /// Upright, a short wide screen already gives the Mac a landscape canvas; a tall narrow one cannot.
    static func uprightCanvasIsLandscape(short: CGFloat, long: CGFloat, topInset: CGFloat) -> Bool {
        short >= (long - topInset) * 0.58
    }

    init(_ geo: GeometryProxy, keyboardActive: Bool, restingBottomInset: CGFloat) {
        let safe = geo.safeAreaInsets
        // Holds with the keyboard up too: it shrinks `size` and grows the bottom inset by as much.
        let window = CGSize(
            width: geo.size.width + safe.leading + safe.trailing,
            height: geo.size.height + safe.top + safe.bottom
        )
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let compact = phone && min(window.width, window.height) < ViewportMetrics.roomyShortSide
        // A roomy screen goes edge to edge. A phone keeps the Mac below the Dynamic Island, between
        // the equal margins it leaves in landscape and above the Home Indicator; an inset on one
        // side only is a sensor strip, and the picture runs under it.
        let side = compact ? min(safe.leading, safe.trailing) : 0
        let top = compact ? safe.top : 0
        let bottom = compact ? restingBottomInset : 0
        let width = window.width - side * 2
        let keyboardTop = window.height - safe.bottom

        self.window = window
        steersOrientation = compact
        content = CGRect(x: side, y: top, width: width, height: window.height - top - bottom)
        visible = CGRect(x: side, y: top, width: width, height: keyboardTop - top)
        chromeCornerInset = phone && side == 0 && top == 0 ? 18 : 10
        isSplit = phone && window.height > window.width
        if isSplit {
            if let crease = Self.crease(geo, in: window) {
                // Half open, the keyboard's inset reaches up to the crease, far above its keys. A bar that rode
                // it would cover the Mac screen, so it stays above the crease for good.
                bar = CGRect(x: side, y: crease.minY - Self.barZone, width: width, height: Self.barZone)
                canvas = CGRect(x: side, y: top, width: width, height: bar.minY - top)
                let bottom = keyboardActive ? keyboardTop : window.height
                trackpad = CGRect(x: side, y: crease.maxY, width: width, height: max(bottom - crease.maxY, 0))
            } else {
                let canvasBottom = top + ((window.height - top) * Self.splitCanvasRatio).rounded()
                canvas = CGRect(x: side, y: top, width: width, height: canvasBottom - top)
                if keyboardActive {
                    // The bar leaves its slot under the Mac screen for the one above the keyboard.
                    bar = CGRect(x: side, y: keyboardTop - Self.barZone, width: width, height: Self.barZone)
                    trackpad = CGRect(x: side, y: canvasBottom, width: width, height: max(bar.minY - canvasBottom, 0))
                } else {
                    bar = CGRect(x: side, y: canvasBottom, width: width, height: Self.barZone)
                    trackpad = CGRect(x: side, y: bar.maxY, width: width, height: max(window.height - bar.maxY, 0))
                }
            }
        } else {
            canvas = content
            bar = CGRect(x: side, y: keyboardTop - Self.keyRowZone, width: width, height: Self.keyRowZone)
            trackpad = .zero
        }
        obscuredBottom = keyboardActive ? min(max(canvas.maxY - bar.minY, 0), canvas.height) : 0
    }

    /// The fold of a half-open phone, where it lies across the screen: the Mac screen and its bar end above
    /// it and the trackpad starts below, like a laptop.
    private static func crease(_ geo: GeometryProxy, in window: CGSize) -> CGRect? {
        guard #available(iOS 27.1, *) else { return nil }
        let safe = geo.safeAreaInsets
        return geo.reservedRegions(kind: .division)
            .filter(\.isActive)
            .map { $0.frame.offsetBy(dx: safe.leading, dy: safe.top) }
            .first { $0.width >= window.width * 0.9 && $0.minY > window.height * 0.3 && $0.maxY < window.height * 0.7 }
    }
}

private extension View {
    /// Sizes and positions a view inside a top-leading aligned container.
    func placed(in rect: CGRect) -> some View {
        frame(width: max(rect.width, 0), height: max(rect.height, 0))
            .offset(x: rect.minX, y: rect.minY)
    }
}
#endif

// MARK: - Unlock

/// Floats over a locked Mac. With a saved password it asks for Face ID / Touch ID by itself and sends
/// it; otherwise a tap turns it into a password field, and a password that unlocked the Mac can be kept.
private struct UnlockPill: View {
    let hostID: String?
    let hostName: String
    let isLocked: Bool
    let promptsUnasked: Bool
    @Binding var isEntering: Bool
    @Binding var isHovered: Bool
    let onPassword: (String) -> Void

    private enum Phase: Equatable {
        case resting, entering, unlocking, offer, saved
    }

    @State private var phase = Phase.resting
    @State private var password = ""
    /// Sent and not yet known to be right: saved only if the Mac then unlocks.
    @State private var candidate: String?
    @State private var promptedThisLock = false
    @State private var authenticating = false
    /// The saved password was sent and the Mac stayed locked.
    @State private var savedIsStale = false
    @State private var rejections = 0
    /// The one thing in flight: a prompt, an unlock being waited on, a pill about to leave. A lock change cancels it.
    @State private var pending: Task<Void, Never>?
    @FocusState private var focused: Bool
    @Environment(\.scenePhase) private var scenePhase

    private var vault: MacPowerController { .shared }
    private var biometry: (name: String, symbol: String) { MacPowerController.biometry }
    private var hasBiometry: Bool { biometry.name != "Password" }
    private var hasSaved: Bool { hostID.map(vault.hasSavedPassword(for:)) ?? false }
    private var usesSaved: Bool { hasSaved && !savedIsStale }

    /// The host wakes a sleeping display before it types, and its lock state trails the unlock.
    private static let unlockTimeout: Duration = .seconds(8)

    var body: some View {
        ZStack {
            if isVisible {
                content
                    .font(.subheadline.weight(.medium))
                    // It outlives the lock screen, onto whatever the Mac shows: clear glass over a white page loses the label.
                    .glassEffect(.regular.tint(.black.opacity(0.35)).interactive(), in: .capsule)
                    .modifier(Shake(phase: CGFloat(rejections)))
                    .onHover { isHovered = $0 }
                    .onDisappear { isHovered = false }
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.3), value: phase)
        .animation(.spring(duration: 0.3), value: isVisible)
        .animation(.linear(duration: 0.4), value: rejections)
        .onChange(of: isLocked, initial: true) { _, locked in lockChanged(locked) }
        .onChange(of: scenePhase) { promptIfDue() }
        .onChange(of: phase) { _, phase in isEntering = phase == .entering }
        .onDisappear {
            pending?.cancel()
            isEntering = false
        }
    }

    private var isVisible: Bool {
        isLocked || phase == .offer || phase == .saved
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .resting where usesSaved:
            pill(biometry.symbol, hasBiometry ? "Unlock with \(biometry.name)" : "Unlock", busy: authenticating) {
                unlockWithSaved(askedByUser: true)
            }
        case .resting:
            pill("lock.fill", "Locked") { phase = .entering }
        case .entering:
            field
        case .unlocking:
            pill("lock.open.fill", "Unlocking", busy: true)
        case .offer:
            pill(biometry.symbol, hasBiometry ? "Use \(biometry.name)" : "Save Password", action: save)
        case .saved:
            pill("checkmark", "Saved")
        }
    }

    private func pill(_ symbol: String, _ title: String, busy: Bool = false, action: (() -> Void)? = nil) -> some View {
        // Never let a tap through to the Mac underneath, even with nothing to do.
        Button {
            if !busy { action?() }
        } label: {
            HStack(spacing: 10) {
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: symbol)
                }
                Text(title)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
    }

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.fill")
            SecureField("Mac Password", text: $password)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.go)
                #endif
                .focused($focused)
                .onSubmit(submit)
                .onAppear { focused = true }
                #if os(macOS)
                // A click on the Mac takes focus away: hand the keyboard back with it. Not on iOS, where
                // the system's own password sheet takes focus too.
                .onChange(of: focused) { was, now in
                    if was, !now, phase == .entering { phase = .resting }
                }
                #endif
            Button(
                password.isEmpty ? "Cancel" : "Unlock",
                systemImage: password.isEmpty ? "xmark.circle.fill" : "arrow.right.circle.fill"
            ) {
                if password.isEmpty { phase = .resting } else { submit() }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .font(.title3)
            .foregroundStyle(password.isEmpty ? .secondary : .primary)
        }
        .padding(.leading, 18)
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .frame(width: 260)
    }

    private func lockChanged(_ locked: Bool) {
        pending?.cancel()
        if locked {
            promptedThisLock = false
            savedIsStale = false
            candidate = nil
            phase = .resting
            promptIfDue()
        } else if candidate != nil, hostID != nil {
            phase = .offer
            // Declined by being left alone.
            pending = Task {
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { forget() }
            }
        } else {
            forget()
        }
    }

    /// Once per lock, and only in front of the user: the prompt itself takes the app out of `.active`.
    /// Without biometry it would be a passcode dialog nobody asked for.
    private func promptIfDue() {
        guard isLocked, promptsUnasked, scenePhase == .active, phase == .resting, usesSaved, !promptedThisLock,
              MacPowerController.biometryIsReady else { return }
        unlockWithSaved(askedByUser: false)
    }

    private func unlockWithSaved(askedByUser: Bool) {
        guard let hostID, !authenticating else { return }
        promptedThisLock = true
        authenticating = true
        pending = Task {
            defer { authenticating = false }
            do {
                let saved = try await vault.authenticateAndFetchPassword(for: hostID, hostName: hostName)
                if !Task.isCancelled { send(saved, keeping: false) }
            } catch MacPowerController.VaultError.cancelled {
            } catch {
                // Biometry is off, locked out or its item is gone: the password still works.
                if askedByUser, !Task.isCancelled { phase = .entering }
            }
        }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        send(password, keeping: true)
        password = ""
    }

    private func send(_ password: String, keeping: Bool) {
        candidate = keeping ? password : nil
        onPassword(password)
        phase = .unlocking
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: Self.unlockTimeout)
            guard !Task.isCancelled else { return }
            // Still locked: the password was wrong.
            if !keeping { savedIsStale = true }
            candidate = nil
            rejections += 1
            phase = .entering
        }
    }

    private func save() {
        guard let hostID, let candidate else { return }
        pending?.cancel()
        guard (try? vault.savePassword(candidate, for: hostID)) != nil else { return forget() }
        self.candidate = nil
        phase = .saved
        pending = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { forget() }
        }
    }

    private func forget() {
        candidate = nil
        password = ""
        phase = .resting
    }
}

// MARK: - Chrome

/// Power actions, shared by each platform's chrome and the Portrait Split bar.
struct PowerMenuItems: View {
    let session: ClientSession

    var body: some View {
        Button("Lock Screen", systemImage: "lock") { session.sendPowerAction(.lock) }
        Button("Display Sleep", systemImage: "moon.stars") { session.sendPowerAction(.displaySleep) }
        Button("Sleep Mac", systemImage: "moon") { session.sendPowerAction(.sleep) }
        Divider()
        Toggle(
            "Keep Awake",
            systemImage: session.hostKeepAwake ? "bolt.fill" : "bolt",
            isOn: Binding(
                get: { session.hostKeepAwake },
                set: { session.sendPowerAction($0 ? .setKeepAwakeOn : .setKeepAwakeOff) }
            )
        )
    }
}

#if os(iOS)
/// Makes the phone the Mac's microphone: hold to talk, or tap to leave it on until the next tap.
struct MicrophoneButton: View {
    let session: ClientSession
    let size: CGFloat

    private static let holdThreshold: TimeInterval = 0.4
    @State private var pressedAt: Date?
    @GestureState private var isTouching = false
    @State private var wasTalking = false
    @State private var offersInstall = false

    var body: some View {
        if session.hostMicrophoneReady != nil {
            Image(systemName: session.isTalking ? "microphone.fill" : "microphone")
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(session.isTalking ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
                .frame(width: size, height: size)
                .contentShape(.circle)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($isTouching) { _, isTouching, _ in isTouching = true }
                        .onChanged { _ in if pressedAt == nil { press() } }
                        .onEnded { _ in release() }
                )
                .onChange(of: isTouching) { _, touching in if !touching { cancelPress() } }
                .onDisappear { cancelPress() }
                .sensoryFeedback(.impact, trigger: session.isTalking)
                .opacity(session.connectionState == .reconnecting ? 0.3 : 1)
                .disabled(session.connectionState == .reconnecting)
                .accessibilityLabel("Microphone")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    press()
                    if wasTalking { session.stopTalking() }
                    pressedAt = nil
                }
                // macOS words its own password prompt and never says what it is for.
                .alert("Install Microphone", isPresented: $offersInstall) {
                    Button("Install") { session.installMicrophone() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("To hear this \(UIDevice.current.model), your Mac will ask for its password once.")
                }
                .alert("Microphone Ready", isPresented: Bindable(session).microphoneJustInstalled) {
                    Button("OK") {}
                } message: {
                    Text("Hold to talk, or tap to keep it on.")
                }
        }
    }

    private func press() {
        guard session.hostMicrophoneReady == true else {
            offersInstall = true
            return
        }
        pressedAt = .now
        wasTalking = session.isTalking
        session.startTalking()
    }

    private func release() {
        let held = pressedAt.map { Date.now.timeIntervalSince($0) >= Self.holdThreshold } ?? false
        pressedAt = nil
        if wasTalking || held { session.stopTalking() }
    }

    /// The system took the touch, or the button went away under it: there is no `onEnded`, and nobody is holding.
    private func cancelPress() {
        guard pressedAt != nil else { return }
        pressedAt = nil
        session.stopTalking()
    }
}

/// Larger Text, Default or More Space, shared by the corner chrome and the Portrait Split bar.
struct DisplayScalePicker: View {
    let session: ClientSession

    var body: some View {
        Picker(
            "Display Scale",
            systemImage: "textformat.size",
            selection: Binding(get: { session.displayScaleFactor }, set: { session.setDisplayScale($0) })
        ) {
            ForEach(session.displayScaleOptions) { option in
                Text(option.title).tag(option.factor)
            }
        }
        .pickerStyle(.menu)
    }
}

/// iPhone and iPad controls: one small glass button in the top-right corner that unfolds into a
/// vertical stack, so the Mac menu bar stays clear.
private struct LandscapeCornerChrome: View {
    let session: ClientSession
    @Binding var mode: PointerMode
    @Binding var keyboardActive: Bool
    let isZoomed: Bool
    /// iPhone held upright while not streaming; `PortraitSplitBar` takes over once the stream is up.
    let isSplit: Bool
    let steersOrientation: Bool
    /// Wider where the button sits in the screen's own rounded corner rather than inside an inset.
    let cornerInset: CGFloat
    let onResetZoom: () -> Void
    let onDisconnect: () -> Void

    @State private var expanded = false
    @Namespace private var glass

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if expanded {
                // A tap anywhere else folds the stack instead of clicking through to the Mac.
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture(perform: toggleExpanded)
            }
            stack
                .padding(.top, cornerInset)
                .padding(.trailing, cornerInset)
        }
        .font(.body.weight(.medium))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .onChange(of: keyboardActive) { _, active in
            // The keyboard would cover the lower half of the stack.
            if active { collapse() }
        }
        .onChange(of: isSplit) { collapse() }
    }

    private var stack: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 8) {
                if expanded {
                    button("Collapse", "chevron.up", action: toggleExpanded)
                        .glassEffectID("toggle", in: glass)
                    microphoneButton
                    button(
                        mode == .touch ? "Touch" : "Trackpad",
                        mode == .touch ? "hand.point.up.left" : "rectangle.and.hand.point.up.left",
                        tinted: mode == .trackpad
                    ) {
                        mode = mode == .touch ? .trackpad : .touch
                    }
                    button(
                        "Keyboard",
                        keyboardActive ? "keyboard.chevron.compact.down" : "keyboard",
                        tinted: keyboardActive
                    ) {
                        withAnimation(.spring(duration: 0.3)) { keyboardActive.toggle() }
                    }
                    if steersOrientation {
                        button(
                            isSplit ? "Landscape" : "Portrait Split",
                            isSplit ? "rectangle.landscape.rotate" : "rectangle.portrait.rotate"
                        ) {
                            // Turns the screen once; it goes on following the phone after that.
                            OrientationController.shared.set(.allButUpsideDown, preferred: isSplit ? .landscapeRight : .portrait)
                        }
                    }
                    // A roomy screen has the height for it; elsewhere it is in the menu.
                    if !steersOrientation { menu("Power", "power") { PowerMenuItems(session: session) } }
                    menu("More", "ellipsis") { moreItems }
                    button("Disconnect", "xmark", action: onDisconnect)
                } else {
                    button(
                        "Controls",
                        mode == .trackpad ? "rectangle.and.hand.point.up.left" : "slider.horizontal.3",
                        tinted: mode == .trackpad,
                        action: toggleExpanded
                    )
                    .glassEffectID("toggle", in: glass)
                    microphoneButton
                    if isZoomed {
                        button("Reset Zoom", "arrow.down.right.and.arrow.up.left", action: onResetZoom)
                    }
                }
            }
        }
    }

    /// In reach even when the stack is folded: talking is a hold, and nobody finds it behind another button.
    @ViewBuilder
    private var microphoneButton: some View {
        if session.hostMicrophoneReady != nil {
            MicrophoneButton(session: session, size: 36)
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID("microphone", in: glass)
        }
    }

    private func toggleExpanded() {
        withAnimation(.spring(duration: 0.35, bounce: 0.2)) { expanded.toggle() }
    }

    private func collapse() {
        guard expanded else { return }
        toggleExpanded()
    }

    @ViewBuilder
    private var moreItems: some View {
        Button(
            session.isMuted ? "Unmute" : "Mute",
            systemImage: session.isMuted ? "speaker.wave.2" : "speaker.slash"
        ) {
            session.isMuted.toggle()
        }
        DisplayScalePicker(session: session)
        if isZoomed {
            Button("Reset Zoom", systemImage: "arrow.down.right.and.arrow.up.left", action: onResetZoom)
        }
        Button("Refresh Stream", systemImage: "arrow.triangle.2.circlepath") { session.requestIDR() }
        if steersOrientation { Menu("Power", systemImage: "power") { PowerMenuItems(session: session) } }
        Divider()
        Text("\(session.fps)fps · \(session.rttMs.map { "\($0)ms" } ?? "–")")
    }

    private func button(
        _ title: String,
        _ symbol: String,
        tinted: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { icon(symbol) }
            .buttonStyle(.plain)
            .foregroundStyle(tinted ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(title)
    }

    private func menu(_ title: String, _ symbol: String, @ViewBuilder items: () -> some View) -> some View {
        Menu(content: items) { icon(symbol) }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(title)
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 36, height: 36)
            .contentShape(.circle)
    }
}
#else
private enum ChromeDock: Equatable {
    case top
    case leading
    case trailing
    case floating(CGSize)

    var isSide: Bool { self == .leading || self == .trailing }

    var alignment: Alignment {
        switch self {
        case .top: .top
        case .leading: .leading
        case .trailing: .trailing
        case .floating: .center
        }
    }
}

private struct StreamChrome: View {
    let session: ClientSession
    @Binding var hovering: Bool
    let onDisconnect: () -> Void

    @State private var expanded = false
    @State private var dock: ChromeDock = Self.defaultDock
    @State private var drag: CGSize = .zero
    @Namespace private var glass

    private static let edgeInset: CGFloat = 8
    private static let snapDistance: CGFloat = 90
    private static let defaultDock: ChromeDock = .trailing // clear of app toolbars on the remote Mac

    var body: some View {
        GeometryReader { geo in
            GlassEffectContainer(spacing: 10) {
                axisStack(spacing: 10) {
                    if expanded {
                        controlBar
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .glassEffectID("chrome", in: glass)
                            .onHover { hovering = $0 }
                    } else {
                        handle(in: geo.size)
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .glassEffectID("chrome", in: glass)
                            .onHover { hovering = $0 }
                    }
                }
            }
            .padding(Self.edgeInset)
            .offset(floatingOffset)
            .offset(drag)
            .frame(width: geo.size.width, height: geo.size.height, alignment: dock.alignment)
        }
        .onDisappear { hovering = false }
    }

    private var floatingOffset: CGSize {
        if case let .floating(offset) = dock { return offset }
        return .zero
    }

    /// Concrete stacks (not `AnyLayout`) so the glass capsule sizes exactly to its content.
    @ViewBuilder
    private func axisStack<Content: View>(spacing: CGFloat, @ViewBuilder _ content: () -> Content) -> some View {
        if dock.isSide {
            VStack(spacing: spacing, content: content).fixedSize()
        } else {
            HStack(spacing: spacing, content: content).fixedSize()
        }
    }

    private func toggleExpanded() {
        withAnimation(.spring(duration: 0.35, bounce: 0.2)) { expanded.toggle() }
    }

    // MARK: Handle

    private func handle(in container: CGSize) -> some View {
        Image(systemName: "ellipsis")
            .font(.body.weight(.semibold))
            .rotationEffect(dock.isSide ? .degrees(90) : .zero)
            .frame(width: dock.isSide ? 28 : 52, height: dock.isSide ? 52 : 28)
            .contentShape(.capsule)
            .onTapGesture(perform: toggleExpanded)
            .gesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .global)
                    .onChanged { drag = $0.translation }
                    .onEnded { value in
                        withAnimation(.spring(duration: 0.35, bounce: 0.2)) {
                            dock = snappedDock(after: value.translation, in: container)
                            drag = .zero
                        }
                    }
            )
            .accessibilityLabel("Controls")
            .accessibilityAddTraits(.isButton)
    }

    /// Docks to the nearest edge when released close to it, otherwise floats where dropped.
    private func snappedDock(after translation: CGSize, in container: CGSize) -> ChromeDock {
        let w = container.width, h = container.height
        let base: CGPoint = switch dock {
        case .top: CGPoint(x: w / 2, y: 30)
        case .leading: CGPoint(x: 30, y: h / 2)
        case .trailing: CGPoint(x: w - 30, y: h / 2)
        case let .floating(o): CGPoint(x: w / 2 + o.width, y: h / 2 + o.height)
        }
        let p = CGPoint(x: base.x + translation.width, y: base.y + translation.height)
        if p.y < Self.snapDistance { return .top }
        if p.x < Self.snapDistance { return .leading }
        if p.x > w - Self.snapDistance { return .trailing }
        let clampedY = min(p.y, h - Self.snapDistance)
        return .floating(CGSize(width: p.x - w / 2, height: clampedY - h / 2))
    }

    // MARK: Expanded bar

    private var controlBar: some View {
        axisStack(spacing: 6) {
            Button("Controls", systemImage: "ellipsis", action: toggleExpanded)
                .rotationEffect(dock.isSide ? .degrees(90) : .zero)
            Button(
                session.isMuted ? "Unmute" : "Mute",
                systemImage: session.isMuted ? "speaker.slash" : "speaker.wave.2"
            ) {
                session.isMuted.toggle()
            }
            .contentTransition(.symbolEffect(.replace))
            Button("Refresh", systemImage: "arrow.triangle.2.circlepath") { session.requestIDR() }
            powerMenu
            telemetry
                .padding(dock.isSide ? .vertical : .horizontal, 4)
            Button("Disconnect", systemImage: "xmark", action: onDisconnect)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(ChromeIconButtonStyle())
        .font(.body.weight(.medium))
        .padding(dock.isSide ? .vertical : .horizontal, 10)
        .padding(dock.isSide ? .horizontal : .vertical, 6)
    }

    private var telemetry: some View {
        let rtt = session.rttMs.map { "\($0)ms" } ?? "–"
        return Group {
            if dock.isSide {
                VStack(spacing: 0) {
                    Text("\(session.fps)fps")
                    Text(rtt)
                }
            } else {
                Text("\(session.fps)fps · \(rtt)")
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .fixedSize()
    }

    private var powerMenu: some View {
        Menu {
            PowerMenuItems(session: session)
        } label: {
            Image(systemName: "power")
                .frame(width: 30, height: 30)
                .contentShape(.circle)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Power")
    }
}

/// 30pt circular hit target with a subtle hover highlight on macOS.
private struct ChromeIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ChromeIcon(configuration: configuration)
    }

    private struct ChromeIcon: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .frame(width: 30, height: 30)
                .background(.primary.opacity(configuration.isPressed ? 0.16 : hovering ? 0.08 : 0), in: .circle)
                .contentShape(.circle)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}
#endif
