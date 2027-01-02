import SharedCore
import SwiftUI
import TransportKit

struct StreamView: View {
    let mac: MacEntry
    let directory: MacDirectory
    let onExit: () -> Void

    @State private var session: ClientSession
    /// Each layout keeps its own pointer mode, remembered across sessions: a fold must not leave Portrait
    /// Split's Mac screen acting as the trackpad the full-screen canvas was.
    @AppStorage("fullPointerMode") private var fullMode = PointerMode.trackpad
    @AppStorage("splitPointerMode") private var splitMode = PointerMode.touch
    @State private var keyboardActive = false
    #if os(iOS)
    @AppStorage("hardwareShortcutMap") private var shortcutMap = HardwareShortcutMap.option
    @State private var choosesVoiceKey = false
    @State private var editsVoiceKey = false
    #endif
    /// The unlock pill's own password field has the keyboard.
    @State private var enteringPassword = false
    /// The bottom safe-area inset as it is without a keyboard, remembered while one is up.
    @State private var restingBottomInset: CGFloat = 0
    @State private var hoveringChrome = false
    /// Three fingers put every control away, for the picture alone.
    @State private var chromeHidden = false
    #if os(iOS)
    /// A roomy screen gives the bar a strip of its own below the Mac.
    @AppStorage("hidesControlBar") private var hidesDockedBar = false
    /// A phone held sideways has no height to spare: the bar floats over the Mac until it is put away again.
    @State private var showsFloatingBar = false
    /// Where the folded bar waits on a phone held sideways. It unfolds along that edge.
    @AppStorage("foldedBarCorner") private var foldedBarCorner = FoldedBarCorner.topTrailing
    /// A touch of the unfolded bar starts its wait to fold over again.
    @GestureState private var touchingBar = false
    #endif
    @State private var isZoomed = false
    @State private var resetZoomToken = 0
    /// Set by the user's own exit, so the "closed" pill does not flash while the view animates out.
    @State private var isExiting = false
    @Environment(\.scenePhase) private var scenePhase

    init(
        mac: MacEntry,
        directory: MacDirectory,
        pairingCode: String? = nil,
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
            onUpdatedIroh: { hostID, hostName, endpointID, relayURL in
                directory.recordIroh(endpointID: endpointID, relayURL: relayURL, forHostID: hostID, hostName: hostName)
            },
            onLearnedMacAddress: learnedMacAddress,
            pairingCode: pairingCode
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
            // Here, not on the microphone button the folding bar may take away. An alert: a confirmation dialog
            // asked for from the Microphone Ready alert never showed.
            .onChange(of: session.voiceKeyPrompt) { _, prompt in
                guard let prompt else { return }
                session.voiceKeyPrompt = nil
                switch prompt {
                case .keys: choosesVoiceKey = true
                case .custom: editsVoiceKey = true
                }
            }
            .alert("Voice Key", isPresented: $choosesVoiceKey) {
                ForEach(VoiceKey.Key.presets, id: \.self) { key in
                    Button(key.title) { session.setVoiceKey(VoiceKey(key: key, trigger: session.hostVoiceKey?.trigger ?? .tap)) }
                }
                Button("Custom…") { session.voiceKeyPrompt = .custom }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The key that starts the voice app on your Mac.")
            }
            .sheet(isPresented: $editsVoiceKey) { VoiceKeyEditor(session: session) }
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
                    session.suspendForBackground()
                    #if os(iOS)
                    directory.stopBrowsing()
                    #endif
                }
                #if os(iOS)
                if phase == .active {
                    // The gallery that normally refreshes routes is offscreen during a stream.
                    directory.startBrowsing()
                    Task { await EmbeddedTailscale.shared.refreshNow() }
                }
                #endif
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
                docksBar: !hidesDockedBar && !chromeHidden,
                barAtTop: foldedBarCorner.isTop,
                restingBottomInset: bottomInset <= StreamLayout.homeIndicatorInset ? bottomInset : restingBottomInset
            )
            let mode = layout.isSplit ? $splitMode : $fullMode
            let splitStream = layout.isSplit && isStreaming
            let barWanted = !chromeHidden && (layout.steersOrientation ? showsFloatingBar : !hidesDockedBar)
            let showsBar = isLive && (layout.isSplit || keyboardActive || barWanted)
            let folds = layout.steersOrientation && !layout.isSplit
            let foldsNow = folds && showsBar && !keyboardActive && !enteringPassword && !touchingBar && !session.isTalking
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
                    shortcutMap: shortcutMap,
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
                .id(session.videoSurfaceGeneration)
                .onChange(of: session.videoSurfaceGeneration) { isZoomed = false }
                .placed(in: layout.canvas)
                if showsBar {
                    let bar = layout.bar.insetBy(dx: layout.chromeCornerInset, dy: 0)
                    ControlBar(
                        session: session,
                        width: bar.width,
                        mode: mode,
                        shortcutMap: $shortcutMap,
                        keyboardActive: $keyboardActive,
                        isZoomed: isZoomed,
                        floats: layout.canvas.maxY > layout.bar.minY && !keyboardActive,
                        onResetZoom: { resetZoomToken &+= 1 },
                        // Turns the screen once; it goes on following the phone after that.
                        onRotate: layout.steersOrientation ? {
                            OrientationController.shared.set(
                                .allButUpsideDown, preferred: layout.isSplit ? .landscapeRight : .portrait
                            )
                        } : nil,
                        onHide: layout.isSplit ? nil : { setBar(shown: false, floating: layout.steersOrientation) },
                        hidesUpward: folds && foldedBarCorner.isTop && !keyboardActive,
                        onDisconnect: exit
                    )
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 0).updating($touchingBar) { _, touching, _ in touching = true },
                        isEnabled: folds && !keyboardActive
                    )
                    .placed(in: bar)
                    .transition(.opacity)
                }
                if !isExiting {
                    status
                        .placed(in: layout.visible)
                }
                // A live microphone always shows.
                if !chromeHidden || session.isTalking, !showsBar {
                    let corner = folds ? foldedBarCorner : .topTrailing
                    let margin = folds ? layout.margin(leading: corner.isLeading) : nil
                    let inset = layout.chromeCornerInset
                    CornerControls(
                        session: session,
                        isLive: isLive,
                        isTrackpad: mode.wrappedValue == .trackpad,
                        isZoomed: isZoomed,
                        onShowBar: { setBar(shown: true, floating: layout.steersOrientation) },
                        onResetZoom: { resetZoomToken &+= 1 },
                        onDisconnect: exit,
                        onDrop: folds && isLive ? { end in
                            withAnimation(CornerControls.snap) {
                                foldedBarCorner = FoldedBarCorner(
                                    leading: end.x < layout.window.width / 2, top: end.y < layout.window.height / 2
                                )
                            }
                        } : nil
                    )
                    // In a margin, as far from the foot of the screen as from its head.
                    .padding(
                        margin == nil
                            ? EdgeInsets(top: inset, leading: inset, bottom: inset, trailing: inset)
                            : EdgeInsets(top: 30, leading: 0, bottom: 10, trailing: 0)
                    )
                    .placed(in: margin ?? layout.visible, alignment: margin == nil ? corner.alignment : corner.edge)
                    .transition(.opacity)
                }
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
            // Turned sideways, the bar shows itself in full before it folds away.
            .onChange(of: layout.isSplit, initial: true) {
                chromeHidden = false
                if folds { showsFloatingBar = true }
            }
            .task(id: foldsNow) {
                guard foldsNow else { return }
                // Never from under one of its menus, its share sheet or an alert, which would go with it.
                var idle = 0
                while idle < 6 {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    idle = Self.presentsOverStream ? 0 : idle + 1
                }
                setBar(shown: false, floating: true)
            }
            .onChange(of: bottomInset, initial: true) { _, inset in
                if inset <= StreamLayout.homeIndicatorInset { restingBottomInset = inset }
            }
            // An upward stroke from the foot of the trackpad belongs to the Mac, not to the Home Indicator. A quick
            // drag of the handle from the head of a phone held sideways would pull down Notification Center instead.
            .defersSystemGestures(on: layout.isSplit ? .bottom : folds && !showsBar && foldedBarCorner.isTop ? .top : [])
        }
    }

    private static var presentsOverStream: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }
            .contains { $0.presentedViewController != nil }
    }

    private func setBar(shown: Bool, floating: Bool) {
        withAnimation(.spring(duration: 0.3)) {
            if shown { chromeHidden = false } else { keyboardActive = false }
            if floating { showsFloatingBar = shown } else { hidesDockedBar = !shown }
        }
    }
    #else
    private var stage: some View {
        ZStack {
            VideoDecoderView(decoder: session.decoder) { session.updateViewport($0) }
                .id(session.videoSurfaceGeneration)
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
        switch session.isRecoveringVideo ? .reconnecting : session.connectionState {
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

    /// A stream, or one about to come back: the controls stay put under a finger on its way to them.
    private var isLive: Bool { isStreaming || session.connectionState == .reconnecting }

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
        withAnimation(.spring(duration: 0.3)) {
            chromeHidden.toggle()
            if chromeHidden { keyboardActive = false }
        }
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
                HStack(spacing: 16) {
                    // The field is hidden behind the digits, so it offers no paste of its own: a code
                    // copied on the Mac arrives here through Universal Clipboard.
                    PasteButton(payloadType: String.self) { strings in
                        // Only a whole code: a stray number would spend one of the host's few attempts.
                        guard let pasted = strings.first.flatMap(PairingInvite.code(in:)) else { return }
                        code = pasted
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    Button("Cancel", action: onCancel)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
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
/// The corner the folded bar waits in on a phone held sideways.
enum FoldedBarCorner: String {
    case topLeading, topTrailing, bottomLeading, bottomTrailing

    init(leading: Bool, top: Bool) {
        self = top ? (leading ? .topLeading : .topTrailing) : (leading ? .bottomLeading : .bottomTrailing)
    }

    var isTop: Bool { self == .topLeading || self == .topTrailing }
    var isLeading: Bool { self == .topLeading || self == .bottomLeading }
    var edge: Alignment { isTop ? .top : .bottom }

    var alignment: Alignment {
        switch self {
        case .topLeading: .topLeading
        case .topTrailing: .topTrailing
        case .bottomLeading: .bottomLeading
        case .bottomTrailing: .bottomTrailing
        }
    }
}

/// Where everything sits, in window coordinates: a full-screen canvas everywhere, except an iPhone
/// held upright, where the Mac screen takes the top 57%, above one slim bar and a dedicated trackpad:
/// any more, and the bar riding the keyboard covers its foot. A roomy screen can give the bar a strip at its foot.
/// The canvas never moves or resizes for the keyboard; `obscuredBottom` says how much of it is covered.
@MainActor
struct StreamLayout {
    static let barZone: CGFloat = 48
    /// The tallest inset a screen rests at: beyond it is a keyboard, or the shortcut bar of a hardware one.
    static let homeIndicatorInset: CGFloat = 34
    static let splitCanvasRatio: CGFloat = 0.57

    let window: CGSize
    let isSplit: Bool
    /// False where the screen rotates freely, so there is nothing for a rotate button to do.
    let steersOrientation: Bool
    /// The window less the insets this screen keeps the Mac clear of.
    let content: CGRect
    /// `content` down to the keyboard.
    let visible: CGRect
    let canvas: CGRect
    /// Between the Mac and the trackpad when upright, else along the foot of the screen; above the keyboard
    /// while that is up.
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

    init(_ geo: GeometryProxy, keyboardActive: Bool, docksBar: Bool, barAtTop: Bool, restingBottomInset: CGFloat) {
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
            // Just clear of the Home Indicator, which needs less than the whole inset. The canvas stops where the
            // bar rests, wherever the keyboard then takes it.
            let foot = compact ? 0 : max(restingBottomInset - 12, 12)
            let rest = content.maxY - foot - Self.barZone
            let barTop = safe.bottom > Self.homeIndicatorInset ? min(rest, keyboardTop - Self.barZone) : rest
            // A phone held sideways may keep the bar at its head instead, out of the Dock's way, until the keyboard
            // needs it above its keys.
            let head = compact && barAtTop && !keyboardActive
            bar = CGRect(x: side, y: head ? content.minY + 8 : barTop, width: width, height: Self.barZone)
            canvas = compact || !docksBar ? content : CGRect(x: side, y: top, width: width, height: rest - top)
            trackpad = .zero
        }
        obscuredBottom = keyboardActive ? min(max(canvas.maxY - bar.minY, 0), canvas.height) : 0
    }

    /// The black strip on one side of the Mac on a phone held sideways, where a button covers none of it,
    /// down to the keyboard.
    func margin(leading: Bool) -> CGRect? {
        guard !isSplit, content.minX >= 44 else { return nil }
        return CGRect(x: leading ? 0 : content.maxX, y: visible.minY, width: content.minX, height: visible.height)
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
    func placed(in rect: CGRect, alignment: Alignment = .center) -> some View {
        frame(width: max(rect.width, 0), height: max(rect.height, 0), alignment: alignment)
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

/// Quality and frame-rate choices, shared by iOS's More menu and macOS's StreamChrome.
struct StreamQualityMenuItems: View {
    let session: ClientSession
    let inline: Bool

    var body: some View {
        let quality = Binding(
            get: { session.effectiveStreamQuality },
            set: { session.setStreamQuality($0) }
        )
        let frameRate = Binding(
            get: { session.frameRatePreference },
            set: { session.setFrameRatePreference($0) }
        )
        if inline {
            Picker("Quality", selection: quality) {
                qualityOptions
            }
            .pickerStyle(.inline)
            if session.supportsHighRefreshRate {
                Divider()
                Picker("Frame Rate", selection: frameRate) {
                    frameRateOptions
                }
                .pickerStyle(.inline)
            }
        } else {
            Picker("Quality", systemImage: "sparkles.tv", selection: quality) {
                qualityOptions
            }
            .pickerStyle(.menu)
            if session.supportsHighRefreshRate {
                Picker("Frame Rate", systemImage: "gauge.with.needle", selection: frameRate) {
                    frameRateOptions
                }
                .pickerStyle(.menu)
            }
        }
    }

    @ViewBuilder
    private var qualityOptions: some View {
        Text("Standard").tag(StreamQuality.standard)
        Text("High").tag(StreamQuality.high)
        Text("Sharp Text (4:4:4)").tag(StreamQuality.sharpText)
    }

    @ViewBuilder
    private var frameRateOptions: some View {
        Text("Auto (120 Hz)").tag(FrameRatePreference.auto)
        Text("60 Hz").tag(FrameRatePreference.cap60)
    }
}

/// Power actions, shared by each platform's controls.
struct PowerMenuItems: View {
    let session: ClientSession
    var includesCurtain = true

    var body: some View {
        Button("Lock Screen", systemImage: "lock") { session.sendPowerAction(.lock) }
        Button("Display Sleep", systemImage: "moon.stars") { session.sendPowerAction(.displaySleep) }
        Button("Sleep Mac", systemImage: "moon") { session.sendPowerAction(.sleep) }
        Divider()
        if includesCurtain, let curtain = session.hostCurtainMode {
            Toggle(
                "Curtain Mode",
                systemImage: curtain ? "eye.slash.fill" : "eye.slash",
                isOn: Binding(
                    get: { curtain },
                    set: { session.setCurtainMode($0) }
                )
            )
        }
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
    let size: CGSize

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
                .overlay(alignment: .bottomTrailing) {
                    // The Mac is holding this key for the voice app while the microphone is on.
                    if session.isTalking, let key = session.hostVoiceKey?.key {
                        Image(systemName: key.symbol)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.orange)
                            .offset(x: 9, y: 4)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.spring(duration: 0.25), value: session.isTalking)
                .frame(width: size.width, height: size.height)
                .contentShape(.rect)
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
                    if session.hostVoiceKey != nil {
                        Button("Choose Voice Key…") { session.voiceKeyPrompt = .keys }
                    }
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

/// Larger Text, Default or More Space, for the control bar's menu.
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

/// What stays in reach while the bar is away: the way back to it, the microphone, and out of a zoom.
/// Until there is a stream, the way out.
private struct CornerControls: View {
    let session: ClientSession
    let isLive: Bool
    let isTrackpad: Bool
    let isZoomed: Bool
    let onShowBar: () -> Void
    let onResetZoom: () -> Void
    let onDisconnect: () -> Void
    /// Where a drag of them ends. Nil where they stay in their corner.
    var onDrop: ((CGPoint) -> Void)?

    static let snap = Animation.spring(duration: 0.35, bounce: 0.2)
    /// Back to nothing however the drag ends, cut short included.
    @GestureState(resetTransaction: Transaction(animation: snap)) private var drag = CGSize.zero

    var body: some View {
        VStack(spacing: 8) {
            if isLive {
                button("Controls", isTrackpad ? "rectangle.and.hand.point.up.left" : "slider.horizontal.3", action: onShowBar)
                    .foregroundStyle(isTrackpad ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .gesture(
                        DragGesture(minimumDistance: 8, coordinateSpace: .global)
                            .updating($drag) { value, drag, _ in drag = value.translation }
                            .onEnded { onDrop?($0.predictedEndLocation) },
                        isEnabled: onDrop != nil
                    )
                // Never behind another button: talking is a hold.
                if session.hostMicrophoneReady != nil {
                    MicrophoneButton(session: session, size: CGSize(width: 36, height: 36))
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                if isZoomed {
                    button("Reset Zoom", "arrow.down.right.and.arrow.up.left", action: onResetZoom)
                }
            } else {
                button("Disconnect", "xmark", action: onDisconnect)
            }
        }
        .font(.body.weight(.medium))
        .offset(drag)
    }

    private func button(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 36, height: 36)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(title)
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
            if let curtain = session.hostCurtainMode {
                Button("Curtain Mode", systemImage: curtain ? "eye.slash.fill" : "eye.slash") {
                    session.setCurtainMode(!curtain)
                }
                .foregroundStyle(curtain ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .contentTransition(.symbolEffect(.replace))
                .help("Curtain Mode")
            }
            qualityMenu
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
                    if let path = session.irohPath { Text(path) }
                }
            } else {
                Text(["\(session.fps)fps", rtt, session.irohPath].compactMap(\.self).joined(separator: " · "))
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .fixedSize()
    }

    private var qualityMenu: some View {
        Menu {
            StreamQualityMenuItems(session: session, inline: true)
        } label: {
            Image(systemName: "sparkles.tv")
                .frame(width: 30, height: 30)
                .contentShape(.circle)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Quality")
    }

    private var powerMenu: some View {
        Menu {
            PowerMenuItems(session: session, includesCurtain: false)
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
