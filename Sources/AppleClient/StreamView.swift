import SharedCore
import SwiftUI

struct StreamView: View {
    let mac: MacEntry
    let directory: MacDirectory
    /// Returns the Mac's login password once the user passes Face ID / Touch ID.
    let onRequestBiometricUnlock: (() async -> String?)?
    let onExit: () -> Void

    @State private var session: ClientSession
    @State private var mode: PointerMode = .touch
    @State private var keyboardActive = false
    @State private var isSplit = false
    @State private var hoveringChrome = false
    @State private var chromeHidden = false
    @State private var isZoomed = false
    @State private var resetZoomToken = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale

    init(
        mac: MacEntry,
        directory: MacDirectory,
        onRequestBiometricUnlock: (() async -> String?)? = nil,
        onLearnedMacAddress: ((String, String) -> Void)? = nil,
        onExit: @escaping () -> Void
    ) {
        self.mac = mac
        self.directory = directory
        self.onRequestBiometricUnlock = onRequestBiometricUnlock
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
        GeometryReader { geo in
            let layout = StreamLayout(geo, keyboardActive: keyboardActive)
            ZStack(alignment: .top) {
                #if os(iOS)
                // Dropped while the software keyboard leaves it no room.
                if layout.isSplit, layout.trackpadHeight > 44 {
                    let pad = RoundedRectangle(cornerRadius: 28, style: .continuous)
                    IOSTrackpadSurface(session: session, onToggleChrome: toggleChrome)
                        .background(.white.opacity(0.08))
                        .clipShape(pad)
                        .overlay { pad.stroke(.white.opacity(0.12), lineWidth: 1) }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                        .padding(.top, 2)
                        .frame(height: layout.trackpadHeight)
                        .offset(y: layout.trackpadTop)
                        .transition(.opacity)
                }
                IOSStreamCanvas(
                    session: session,
                    mode: mode,
                    softKeyboard: keyboardActive,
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
                .frame(width: layout.canvas.width, height: layout.canvas.height)
                #else
                VideoDecoderView(decoder: session.decoder) { session.updateViewport($0) }
                InputSurface(
                    session: session,
                    hideLocalCursor: isStreaming && !hoveringChrome,
                    capturesKeyboard: !isPairing,
                    onToggleChrome: toggleChrome
                )
                #endif
                unlockHUD
                    .frame(width: layout.canvas.width, height: layout.canvas.height)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            #if os(macOS)
            .clipped()
            #endif
            .animation(.spring(duration: 0.3), value: keyboardActive)
            .onAppear {
                if layout.canvas.width > 0, layout.canvas.height > 0 {
                    session.updateViewport(ViewportMetrics(pointSize: layout.canvas, scale: displayScale, maximumFramesPerSecond: 60))
                }
            }
            .onChange(of: layout.canvas) { _, newSize in
                isZoomed = false
                if newSize.width > 0, newSize.height > 0 {
                    session.updateViewport(ViewportMetrics(pointSize: newSize, scale: displayScale, maximumFramesPerSecond: 60))
                }
            }
            .onChange(of: layout.isSplit, initial: true) { _, split in
                isSplit = split
            }
        }
        .ignoresSafeArea(edges: Self.fullBleedEdges)
        .background(.black)
        #if os(iOS)
        .overlay { accessoryBar }
        #endif
        .overlay { status }
        .overlay {
            if !chromeHidden, !(isSplit && isStreaming) {
                #if os(iOS)
                LandscapeCornerChrome(
                    session: session,
                    mode: $mode,
                    keyboardActive: $keyboardActive,
                    isZoomed: isZoomed,
                    isSplit: isSplit,
                    onResetZoom: { resetZoomToken &+= 1 },
                    onDisconnect: exit
                )
                .transition(.opacity)
                #else
                StreamChrome(session: session, hovering: $hoveringChrome, onDisconnect: exit)
                    .transition(.opacity)
                #endif
            }
        }
        #if os(iOS)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            OrientationController.shared.set(.allButUpsideDown, preferred: .landscapeRight)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            OrientationController.shared.set(.portrait)
        }
        #else
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        #endif
        .task { session.connect() }
        .onChange(of: scenePhase) { _, phase in
            session.setAppActive(phase == .active)
            if phase == .active { session.resumeFromBackground() }
        }
        .preferredColorScheme(.dark)
    }

    #if os(iOS)
    /// Portrait Split docks one unified bar between the Mac screen and the trackpad, riding the
    /// keyboard while it is up; landscape shows its key row only above the keyboard.
    private var accessoryBar: some View {
        GeometryReader { geo in
            let layout = StreamLayout(geo, keyboardActive: keyboardActive)
            if isStreaming, layout.isSplit {
                PortraitSplitBar(
                    session: session,
                    mode: $mode,
                    keyboardActive: $keyboardActive,
                    isZoomed: isZoomed,
                    onResetZoom: { resetZoomToken &+= 1 },
                    onRotateToLandscape: {
                        OrientationController.shared.set(.allButUpsideDown, preferred: .landscapeRight)
                    },
                    onDisconnect: exit
                )
                .padding(.horizontal, 10)
                .frame(height: StreamLayout.barZone)
                .padding(.top, keyboardActive ? 0 : layout.canvas.height)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: keyboardActive ? .bottom : .top)
                .transition(.opacity)
            } else if isStreaming, keyboardActive {
                KeyboardAccessoryBar(
                    session: session,
                    mode: $mode,
                    keyboardActive: $keyboardActive,
                    expanded: keyRowExpanded
                )
                .padding(.horizontal, 8)
                .frame(height: 60)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .transition(.opacity)
            }
        }
        .animation(.spring(duration: 0.3), value: keyboardActive)
    }

    /// The landscape key row lives and dies with the keyboard: its Hide chevron dismisses both.
    private var keyRowExpanded: Binding<Bool> {
        Binding(
            get: { true },
            set: { if !$0 { withAnimation(.spring(duration: 0.3)) { keyboardActive = false } } }
        )
    }
    #endif

    @ViewBuilder
    private var unlockHUD: some View {
        if case let .streaming(hostName) = session.connectionState, session.hostIsLocked {
            UnlockPill(
                authenticate: biometricUnlockHandler(hostName: hostName),
                onPassword: { session.sendUnlock(password: $0) },
                onTypePassword: { withAnimation(.spring(duration: 0.3)) { keyboardActive = true } }
            )
                .onHover { hoveringChrome = $0 }
                .onDisappear { hoveringChrome = false }
                .transition(.scale(scale: 0.9).combined(with: .opacity))
        }
    }

    private func biometricUnlockHandler(hostName: String) -> (() async -> String?)? {
        if let onRequestBiometricUnlock { return onRequestBiometricUnlock }
        guard let hostID = session.resolvedHostID ?? mac.hostID,
              MacPowerController.shared.hasSavedPassword(for: hostID) else { return nil }
        let name = hostName.isEmpty ? mac.name : hostName
        return { try? await MacPowerController.shared.authenticateAndFetchPassword(for: hostID, hostName: name) }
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

    /// iPhone keeps the remote desktop inside the safe area so the menu bar sits below the
    /// Dynamic Island and the Dock above the Home Indicator; iPad and Mac go edge to edge.
    private static var fullBleedEdges: Edge.Set {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone ? [] : .all
        #else
        .all
        #endif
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

/// Full-screen canvas everywhere, except an iPhone held upright: there the Mac screen takes the
/// top 58%, above one slim bar and a dedicated trackpad.
@MainActor
private struct StreamLayout {
    static let barZone: CGFloat = 48

    let isSplit: Bool
    let canvas: CGSize
    let trackpadTop: CGFloat
    let trackpadHeight: CGFloat

    init(_ geo: GeometryProxy, keyboardActive: Bool) {
        let size = geo.size
        #if os(iOS)
        // The keyboard shrinks `size`; the window height does not change with it, so the split
        // (and the remote display's resolution) stays put while typing.
        let windowHeight = size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
        if UIDevice.current.userInterfaceIdiom == .phone, windowHeight > size.width {
            isSplit = true
            let usableHeight = windowHeight - geo.safeAreaInsets.top
            canvas = CGSize(width: size.width, height: (usableHeight * 0.58).rounded())
            // The bar takes the slot under the Mac screen, or the one above the keyboard.
            trackpadTop = canvas.height + (keyboardActive ? 0 : Self.barZone)
            let bottom = size.height + (keyboardActive ? 0 : geo.safeAreaInsets.bottom)
            trackpadHeight = max(bottom - canvas.height - Self.barZone, 0)
            return
        }
        #endif
        isSplit = false
        canvas = size
        trackpadTop = 0
        trackpadHeight = 0
    }
}

// MARK: - Unlock

/// Shown over a locked Mac: one tap authenticates locally and sends the saved password. With
/// none saved, a tap on iOS raises the keyboard to type it; a Mac's keyboard is already live.
private struct UnlockPill: View {
    let authenticate: (() async -> String?)?
    let onPassword: (String) -> Void
    let onTypePassword: () -> Void

    @State private var authenticating = false

    private static var symbol: String { MacPowerController.biometry.symbol }
    private static var title: String {
        let name = MacPowerController.biometry.name
        return name == "Password" ? "Unlock" : "Unlock with \(name)"
    }

    var body: some View {
        if let authenticate {
            Button {
                guard !authenticating else { return }
                authenticating = true
                Task {
                    let password = await authenticate()
                    authenticating = false
                    if let password, !password.isEmpty { onPassword(password) }
                }
            } label: {
                HStack(spacing: 10) {
                    if authenticating {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: Self.symbol)
                    }
                    Text(Self.title)
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
        } else {
            let locked = Label("Locked", systemImage: "lock.fill")
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
            #if os(iOS)
            Button(action: onTypePassword) { locked.contentShape(.capsule) }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
            #else
            locked.glassEffect(.regular, in: .capsule)
            #endif
        }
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
/// iPhone and iPad controls: one small glass button in the top-right corner that unfolds into a
/// vertical stack, so the Mac menu bar stays clear.
private struct LandscapeCornerChrome: View {
    let session: ClientSession
    @Binding var mode: PointerMode
    @Binding var keyboardActive: Bool
    let isZoomed: Bool
    /// iPhone held upright while not streaming; `PortraitSplitBar` takes over once the stream is up.
    let isSplit: Bool
    let onResetZoom: () -> Void
    let onDisconnect: () -> Void

    @State private var expanded = false
    @Namespace private var glass

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 8) {
                if expanded {
                    button("Collapse", "chevron.up", action: toggleExpanded)
                        .glassEffectID("toggle", in: glass)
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
                    if UIDevice.current.userInterfaceIdiom == .phone {
                        button(
                            isSplit ? "Landscape" : "Portrait Split",
                            isSplit ? "rectangle.landscape.rotate" : "rectangle.portrait.rotate"
                        ) {
                            if isSplit {
                                OrientationController.shared.set(.allButUpsideDown, preferred: .landscapeRight)
                            } else {
                                OrientationController.shared.set(.portrait)
                            }
                        }
                    }
                    menu("Power", "power") { PowerMenuItems(session: session) }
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
                    if isZoomed {
                        button("Reset Zoom", "arrow.down.right.and.arrow.up.left", action: onResetZoom)
                    }
                }
            }
        }
        .font(.body.weight(.medium))
        .padding(.top, 10)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .onChange(of: keyboardActive) { _, active in
            // The keyboard would cover the lower half of the stack.
            if active { withAnimation(.spring(duration: 0.35, bounce: 0.2)) { expanded = false } }
        }
    }

    private func toggleExpanded() {
        withAnimation(.spring(duration: 0.35, bounce: 0.2)) { expanded.toggle() }
    }

    @ViewBuilder
    private var moreItems: some View {
        Button(
            session.isMuted ? "Unmute" : "Mute",
            systemImage: session.isMuted ? "speaker.wave.2" : "speaker.slash"
        ) {
            session.isMuted.toggle()
        }
        Button("Display Scale (\(displayScale)×)", systemImage: "textformat.size", action: session.cycleDisplayScale)
        if isZoomed {
            Button("Reset Zoom", systemImage: "arrow.down.right.and.arrow.up.left", action: onResetZoom)
        }
        Button("Refresh Stream", systemImage: "arrow.triangle.2.circlepath") { session.requestIDR() }
        Divider()
        Text("\(session.fps)fps · \(session.rttMs.map { "\($0)ms" } ?? "–")")
    }

    private var displayScale: String {
        session.displayScaleFactor.formatted(.number.precision(.fractionLength(0...2)))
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

/// Local magnification of the stream (iPhone pinch): content point `c` is drawn at
/// `center + (c - center) * scale + offset`.
struct StreamZoom: Equatable {
    static let maxScale: CGFloat = 4

    var scale: CGFloat = 1
    var offset: CGSize = .zero

    var isZoomed: Bool { scale > 1.001 }

    /// Maps a point on screen back to the unzoomed surface.
    func contentPoint(_ point: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(
            x: size.width / 2 + (point.x - size.width / 2 - offset.width) / scale,
            y: size.height / 2 + (point.y - size.height / 2 - offset.height) / scale
        )
    }

    /// Scales by `factor`, keeping the content under `from` pinned under `to` (pinch + pan).
    mutating func pinch(by factor: CGFloat, from: CGPoint, to: CGPoint, in size: CGSize) {
        let anchor = contentPoint(from, in: size)
        scale = min(max(scale * factor, 1), Self.maxScale)
        let maxX = (scale - 1) * size.width / 2
        let maxY = (scale - 1) * size.height / 2
        offset = CGSize(
            width: min(max(to.x - size.width / 2 - (anchor.x - size.width / 2) * scale, -maxX), maxX),
            height: min(max(to.y - size.height / 2 - (anchor.y - size.height / 2) * scale, -maxY), maxY)
        )
    }

    /// Pans the zoomed viewport smoothly without changing scale, clamped to the display edges.
    mutating func pan(by delta: CGSize, in size: CGSize) {
        guard isZoomed else { return }
        let maxX = (scale - 1) * size.width / 2
        let maxY = (scale - 1) * size.height / 2
        offset = CGSize(
            width: min(max(offset.width + delta.width, -maxX), maxX),
            height: min(max(offset.height + delta.height, -maxY), maxY)
        )
    }
}
