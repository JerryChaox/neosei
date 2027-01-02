import Foundation
import Network
import Observation
import SharedCore
import TransportKit
#if os(iOS)
import AVFAudio
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum MacTarget: Hashable, Sendable {
    case address(host: String, port: UInt16)
    case service(NWEndpoint)
}

@MainActor
@Observable
final class ClientSession {
    enum ConnectionState: Equatable {
        case idle
        case connecting
        case streaming(hostName: String)
        /// Host popped a one-tap Trust prompt; user can tap Trust on the Host or enter the 6-digit code.
        case awaitingApproval(hostName: String)
        /// The host doesn't trust this device yet and wants its 6-digit code.
        case pairingRequired(hostName: String, invalidCode: Bool)
        /// Another user is actively streaming this Mac; ask before taking over.
        case sessionBusy(hostName: String, activeClientName: String)
        /// A live stream dropped; retrying with backoff.
        case reconnecting
        case failed(String)
        case closed
    }

    private(set) var connectionState: ConnectionState = .idle {
        didSet {
            #if os(macOS)
            switch connectionState {
            case .idle, .failed, .closed: Self.live.remove(ObjectIdentifier(self))
            default: Self.live.insert(ObjectIdentifier(self))
            }
            #endif
        }
    }
    #if os(macOS)
    private static var live: Set<ObjectIdentifier> = []
    /// Whether a window of this Mac is showing, or trying to show, another one.
    static var isViewing: Bool { !live.isEmpty }
    #endif
    private(set) var activeRoute: ConnectionRoute
    private(set) var isRecoveringVideo = false
    private(set) var videoSurfaceGeneration = 0
    private(set) var fps = 0
    private(set) var rttMs: Int?
    /// Over iroh: whether the connection runs direct or through a relay right now.
    private(set) var irohPath: String?
    private(set) var activeDisplay: DisplaySpec?
    /// Sticky modifiers from the on-screen modifier row, applied to the next key or character.
    var latchedModifiers: KeyModifiers = []
    #if os(iOS)
    /// Hardware keyboard remap & held-key state for iPad/iPhone external keyboards.
    @ObservationIgnored var hardwareKeyboard = HardwareKeyboardState()
    #endif
    /// Remote resolution relative to the viewport: below 1 enlarges macOS UI, above 1 fits more on screen.
    private(set) var displayScaleFactor = 1.0
    private(set) var displayScaleOptions: [DisplayScaleOption] = []
    /// User-selected encoding quality tier, remembered per screen class.
    private(set) var streamQuality: StreamQuality = .standard
    /// User-selected refresh rate cap (Auto vs 60 Hz power saver), remembered per screen class.
    private(set) var frameRatePreference: FrameRatePreference = .auto
    /// True when the local display supports 120 Hz (ProMotion), so a 60 Hz cap is meaningful.
    private(set) var supportsHighRefreshRate = false
    /// Set if either peer fell back from 4:4:4 during this session, so the UI shows the active fallback.
    private(set) var chroma444Unavailable = false
    /// Active quality after applying any session-level 4:4:4 hardware fallback.
    var effectiveStreamQuality: StreamQuality {
        chroma444Unavailable ? streamQuality.fallbackWithoutChroma444 : streamQuality
    }
    var isMuted = false {
        didSet { audioPlayer.isMuted = isMuted }
    }
    private(set) var hostIsLocked = false
    /// The lock was asked for from this device: unlocking it unasked would undo that. Outlives a reconnect.
    private(set) var lockedFromHere = false
    private(set) var hostKeepAwake = false
    /// Nil when the host doesn't support Curtain Mode or has no physical display.
    private(set) var hostCurtainMode: Bool?
    private(set) var hostMacAddress: String?
    #if os(iOS)
    /// Nil when the host can't take a microphone, false until its audio driver is installed. Outlives a reconnect:
    /// a lost connection doesn't uninstall anything.
    private(set) var hostMicrophoneReady: Bool?
    private(set) var isTalking = false
    /// The key the Mac presses for its own voice app while the microphone is on; nil from a host that can't.
    private(set) var hostVoiceKey: VoiceKey?
    /// Set when the driver arrives during the session, until the user has been told how to talk.
    var microphoneJustInstalled = false
    /// What the stream view should open to choose the voice key: the controls that ask for it may be gone by then.
    var voiceKeyPrompt: VoiceKeyPrompt?
    @ObservationIgnored private let microphone = MicrophoneCapture()
    #endif
    private(set) var resolvedHostID: String?

    @ObservationIgnored let decoder = VideoStreamDecoder()
    @ObservationIgnored private let audioPlayer = AudioStreamPlayer()
    /// Last text exchanged with the host, so a synced value is never echoed back.
    @ObservationIgnored private var lastSyncedClipboard: String?
    @ObservationIgnored private var lastPasteboardChangeCount: Int?
    @ObservationIgnored private var activeTarget: MacTarget
    @ObservationIgnored private var activeTransport: TailnetRoute.Transport?
    @ObservationIgnored var onLearnedMacAddress: (@MainActor (String, String) -> Void)?
    @ObservationIgnored private var isAppActive = true
    #if os(iOS)
    @ObservationIgnored private var clipboardObserver: NSObjectProtocol?
    #else
    @ObservationIgnored private var clipboardTask: Task<Void, Never>?
    #endif
    @ObservationIgnored private let candidatesProvider: @MainActor () -> [MacRouteCandidate]
    @ObservationIgnored private let onResolvedIdentity: (@MainActor (String, String, MacTarget) -> Void)?
    @ObservationIgnored private let onUpdatedTailscaleHosts: (@MainActor (String, String, [String]) -> Void)?
    @ObservationIgnored private let onUpdatedIroh: (@MainActor (String, String, String, String?) -> Void)?
    @ObservationIgnored private var mediaClient: MediaStreamClient?
    @ObservationIgnored private var mediaPort: UInt16?
    @ObservationIgnored private var mediaRoute: TailnetRoute?
    @ObservationIgnored private var reopeningMedia = false
    @ObservationIgnored private let proxies = TailnetProxies()
    @ObservationIgnored private var control: ControlSession?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var activeRace: RouteRace?
    @ObservationIgnored private var pendingProbes: [ObjectIdentifier: (session: ControlSession, proxy: TailnetRoute?, candidate: MacRouteCandidate, transport: TailnetRoute.Transport?, tier: TailnetRoute.DialSpec.Tier)] = [:]
    /// Set once the host accepts our identity; the control channel is encrypted from then on.
    @ObservationIgnored private var mediaCipher: SessionCipher?
    @ObservationIgnored private var pairingCode: String?
    /// The code came from a copied invite, not from the user: it may be stale by now (used on another
    /// device, or replaced on the Mac), and a code turns off the host's approval and same-account paths.
    @ObservationIgnored private var invitedCode = false
    @ObservationIgnored private var helloSent = false
    /// True after a stream was established, until the user or host ends it deliberately.
    @ObservationIgnored private var autoReconnect = false
    @ObservationIgnored private var retries = StreamRetries()
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var attemptTimeout: Task<Void, Never>?
    @ObservationIgnored private var requestedSpec: DisplaySpec?
    @ObservationIgnored private var lastSentSpec: DisplaySpec?
    @ObservationIgnored private var viewportMetrics: ViewportMetrics?
    @ObservationIgnored private var deferredViewport: ViewportMetrics?
    @ObservationIgnored private var resizeTask: Task<Void, Never>?
    @ObservationIgnored private var telemetryTask: Task<Void, Never>?
    @ObservationIgnored private var watchdog: StreamWatchdog?
    @ObservationIgnored private var pingNonce: UInt64 = 0

    init(
        target: MacTarget,
        initialRoute: ConnectionRoute = .tailscale,
        candidatesProvider: (@MainActor () -> [MacRouteCandidate])? = nil,
        onResolvedIdentity: (@MainActor (String, String, MacTarget) -> Void)? = nil,
        onUpdatedTailscaleHosts: (@MainActor (String, String, [String]) -> Void)? = nil,
        onUpdatedIroh: (@MainActor (String, String, String, String?) -> Void)? = nil,
        onLearnedMacAddress: (@MainActor (String, String) -> Void)? = nil,
        pairingCode: String? = nil
    ) {
        self.pairingCode = pairingCode
        self.invitedCode = pairingCode != nil
        self.activeTarget = target
        self.activeRoute = initialRoute
        self.candidatesProvider = candidatesProvider ?? { [MacRouteCandidate(route: initialRoute, target: target)] }
        self.onResolvedIdentity = onResolvedIdentity
        self.onUpdatedTailscaleHosts = onUpdatedTailscaleHosts
        self.onUpdatedIroh = onUpdatedIroh
        self.onLearnedMacAddress = onLearnedMacAddress
        decoder.onRequestIDR = { [weak self] in
            Task { @MainActor in self?.requestIDR() }
        }
        decoder.onDecodeFailure = { [weak self] in
            Task { @MainActor in self?.handleDecodeFailure() }
        }
    }

    // MARK: Lifecycle

    func connect() {
        switch connectionState {
        case .idle, .closed, .failed, .pairingRequired, .awaitingApproval, .sessionBusy: break
        case .connecting, .streaming, .reconnecting: return
        }
        reconnectTask?.cancel()
        retries.reset()
        startAttempt(.connecting)
    }

    /// Confirms taking over an occupied Mac session over the already-authenticated control channel.
    func confirmTakeOver() {
        guard case .sessionBusy = connectionState else { return }
        guard control != nil, mediaCipher != nil, let spec = requestedSpec else {
            connect()
            return
        }
        connectionState = .connecting
        helloSent = true
        lastSentSpec = spec
        control?.send(.hello(
            protocolVersion: NeoseiProtocol.version,
            clientName: Self.clientName,
            display: spec,
            mediaUDPPort: NeoseiProtocol.defaultMediaPort,
            forceTakeOver: true
        ))
        startAttemptTimeout()
    }

    /// Reconnects presenting the code shown on the host; the host then remembers this device.
    func submitPairingCode(_ code: String) {
        pairingCode = code
        connect()
    }

    func disconnect() {
        autoReconnect = false
        reconnectTask?.cancel()
        control?.send(.bye(reason: "client disconnect"))
        teardown()
        connectionState = .closed
    }

    func requestIDR() {
        guard helloSent, !retries.isSuspended else { return }
        control?.send(.requestIDR)
    }

    func setRemoteCursorVisible(_ visible: Bool) {
        guard helloSent else { return }
        control?.send(.setCursorVisible(visible))
    }

    func suspendForBackground() {
        retries.suspend()
        reconnectTask?.cancel()
        telemetryTask?.cancel()
        watchdog = nil
        #if os(iOS)
        stopTalking()
        #endif
        switch connectionState {
        case .connecting, .reconnecting:
            // Neither the pending route race nor its deadline survives suspension.
            teardown()
        case .streaming:
            decoder.reset(suspended: true)
            audioPlayer.stop()
        default:
            break
        }
    }

    private func resumeFromBackground() {
        retries.resume()
        switch connectionState {
        case .streaming:
            guard control != nil else { scheduleReconnect(); return }
            audioPlayer.start()
            reopeningMedia = false
            probeStream()
        case .connecting:
            startAttempt(.connecting)
        case .reconnecting, .failed:
            // Only transport exhaustion leaves autoReconnect set. A host bye is final.
            if autoReconnect { scheduleReconnect(immediately: true) }
        default:
            break
        }
    }

    /// Clipboard monitoring only runs while the app is frontmost, so a backgrounded stream costs
    /// nothing; whatever was copied meanwhile is sent on the way back.
    func setAppActive(_ active: Bool) {
        guard active != isAppActive else { return }
        isAppActive = active
        if active {
            if retries.isSuspended { resumeFromBackground() }
            if let deferredViewport {
                self.deferredViewport = nil
                updateViewport(deferredViewport)
            }
            audioPlayer.resumeIfRunning()
            syncLocalClipboardToHost()
            startClipboardMonitoring()
        } else {
            #if os(iOS)
            resizeTask?.cancel()
            deferredViewport = viewportMetrics
            #endif
            stopClipboardMonitoring()
        }
    }

    // MARK: Power

    func sendPowerAction(_ action: PowerAction) {
        guard helloSent else { return }
        if [.lock, .displaySleep, .sleep].contains(action) { lockedFromHere = true }
        control?.send(.powerAction(action))
    }

    func setCurtainMode(_ enabled: Bool) {
        guard helloSent, hostCurtainMode != nil else { return }
        hostCurtainMode = enabled
        control?.send(.setCurtainMode(enabled))
    }

    func sendUnlock(password: String) {
        guard helloSent, !password.isEmpty else { return }
        control?.send(.unlockSession(password: password))
    }

    // MARK: Microphone

    #if os(iOS)
    func startTalking() {
        guard helloSent, let control, hostMicrophoneReady == true, !isTalking else { return }
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            break
        case .undetermined:
            // The prompt takes the finger off the button, so talking starts as if it had been tapped.
            AVAudioApplication.requestRecordPermission { [weak self] granted in
                if granted { Task { @MainActor in self?.startTalking() } }
            }
            return
        default:
            if let settings = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(settings) }
            return
        }
        isTalking = true
        microphone.start(
            prepare: { [audioPlayer] in audioPlayer.setRecording(true) },
            onChunk: { control.send(.microphone($0)) },
            onStopped: { [weak self] in Task { @MainActor in self?.stopTalking() } }
        )
    }

    func installMicrophone() {
        guard helloSent else { return }
        control?.send(.installMicrophone)
    }

    func setVoiceKey(_ key: VoiceKey) {
        guard helloSent, hostVoiceKey != nil else { return }
        hostVoiceKey = key
        control?.send(.setVoiceKey(key))
    }

    func stopTalking() {
        guard isTalking else { return }
        isTalking = false
        microphone.stop { [control, audioPlayer] in
            control?.send(.microphone(Data()))
            audioPlayer.setRecording(false)
        }
    }
    #endif

    // MARK: Viewport

    /// The first metrics are applied immediately; later changes are debounced (rotation, window resize).
    func updateViewport(_ metrics: ViewportMetrics) {
        #if os(iOS)
        // A portrait app above a landscape stream can briefly change the hidden window's
        // geometry. Debounce the last layout after activation, even if UIKit doesn't resend it.
        guard isAppActive else { deferredViewport = metrics; return }
        #endif
        viewportMetrics = metrics
        let highRefresh = metrics.maximumFramesPerSecond >= 120
        if highRefresh != supportsHighRefreshRate { supportsHighRefreshRate = highRefresh }
        let options = DisplayScaleOption.options(for: metrics)
        if options != displayScaleOptions { displayScaleOptions = options }
        let factor = Self.displayScale(for: metrics, among: options)
        if factor != displayScaleFactor { displayScaleFactor = factor }
        let quality = Self.streamQuality(for: metrics)
        if quality != streamQuality { streamQuality = quality }
        let frameRate = Self.frameRatePreference(for: metrics)
        if frameRate != frameRatePreference { frameRatePreference = frameRate }
        let spec = Self.displaySpec(for: metrics, factor: factor, quality: effectiveStreamQuality, frameRate: frameRate)
        resizeTask?.cancel()
        guard requestedSpec != nil else {
            requestedSpec = spec
            sendHelloIfReady()
            return
        }
        resizeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, spec != self.requestedSpec else { return }
            self.requestedSpec = spec
            self.sendResizeIfNeeded()
        }
    }

    /// Don't interrupt a foreground IDR probe with a virtual display rebuild. If it
    /// fails, the new hello will already contain the latest geometry.
    private func sendResizeIfNeeded() {
        guard case .streaming = connectionState, !retries.isSuspended, watchdog?.isProbing != true,
              let requestedSpec, requestedSpec != lastSentSpec else { return }
        lastSentSpec = requestedSpec
        control?.send(.displayResize(requestedSpec))
    }

    /// Remembered per kind of screen, so a fold never carries a phone's choice onto the open screen.
    func setDisplayScale(_ factor: Double) {
        guard let viewportMetrics, factor != displayScaleFactor else { return }
        UserDefaults.standard.set(factor, forKey: Self.displayScaleKey(for: viewportMetrics))
        updateViewport(viewportMetrics)
    }

    /// Switches encoding quality immediately and remembers it per screen class.
    func setStreamQuality(_ quality: StreamQuality) {
        guard let viewportMetrics else { return }
        guard quality != effectiveStreamQuality || quality != streamQuality else { return }
        chroma444Unavailable = false
        streamQuality = quality
        UserDefaults.standard.set(quality.rawValue, forKey: Self.streamQualityKey(for: viewportMetrics))
        applySpecImmediately(for: viewportMetrics)
    }

    /// Switches between native refresh rate (Auto) and 60 Hz power saver immediately, remembered per screen class.
    func setFrameRatePreference(_ preference: FrameRatePreference) {
        guard let viewportMetrics, preference != frameRatePreference else { return }
        frameRatePreference = preference
        UserDefaults.standard.set(preference.rawValue, forKey: Self.frameRateKey(for: viewportMetrics))
        applySpecImmediately(for: viewportMetrics)
    }

    private func applySpecImmediately(for metrics: ViewportMetrics) {
        resizeTask?.cancel()
        let spec = Self.displaySpec(
            for: metrics,
            factor: displayScaleFactor,
            quality: effectiveStreamQuality,
            frameRate: frameRatePreference
        )
        guard spec != requestedSpec else { return }
        requestedSpec = spec
        if helloSent { sendResizeIfNeeded() } else { sendHelloIfReady() }
    }

    private func handleDecodeFailure() {
        guard !retries.isSuspended, watchdog?.isProbing != true, case .streaming = connectionState,
              effectiveStreamQuality == .sharpText, let viewportMetrics else { return }
        chroma444Unavailable = true
        applySpecImmediately(for: viewportMetrics)
    }

    private static func screenClassSuffix(for metrics: ViewportMetrics) -> String {
        metrics.isRoomy ? "roomy" : "compact"
    }

    private static func displayScaleKey(for metrics: ViewportMetrics) -> String {
        "neosei.displayScale." + screenClassSuffix(for: metrics)
    }

    private static func streamQualityKey(for metrics: ViewportMetrics) -> String {
        "neosei.streamQuality." + screenClassSuffix(for: metrics)
    }

    private static func frameRateKey(for metrics: ViewportMetrics) -> String {
        "neosei.frameRate." + screenClassSuffix(for: metrics)
    }

    private static func displayScale(for metrics: ViewportMetrics, among options: [DisplayScaleOption]) -> Double {
        let saved = UserDefaults.standard.double(forKey: displayScaleKey(for: metrics))
        return options.contains { $0.factor == saved } ? saved : DisplayScaleOption.standardFactor(for: metrics)
    }

    private static func streamQuality(for metrics: ViewportMetrics) -> StreamQuality {
        guard let raw = UserDefaults.standard.string(forKey: streamQualityKey(for: metrics)),
              let saved = StreamQuality(rawValue: raw) else {
            return .standard
        }
        return saved
    }

    private static func frameRatePreference(for metrics: ViewportMetrics) -> FrameRatePreference {
        guard let raw = UserDefaults.standard.string(forKey: frameRateKey(for: metrics)),
              let saved = FrameRatePreference(rawValue: raw) else {
            return .auto
        }
        return saved
    }

    static func displaySpec(
        for metrics: ViewportMetrics,
        factor: Double,
        quality: StreamQuality = .standard,
        frameRate: FrameRatePreference = .auto
    ) -> DisplaySpec {
        func even(_ value: CGFloat) -> Int { max(2, Int((value / 2).rounded()) * 2) }
        let pixelsPerPoint = metrics.scale * factor
        let targetRefreshRate: Int = switch frameRate {
        case .auto: metrics.maximumFramesPerSecond >= 120 ? 120 : 60
        case .cap60: 60
        }
        return DisplaySpec(
            pixelWidth: even(metrics.pointSize.width * pixelsPerPoint),
            pixelHeight: even(metrics.pointSize.height * pixelsPerPoint),
            scale: Double(metrics.scale),
            refreshRate: targetRefreshRate,
            codec: .hevc,
            quality: quality == .standard ? nil : quality
        )
    }

    // MARK: Input

    func sendInput(_ event: InputEvent) {
        guard helloSent else { return }
        if case let .key(keyCode, true, modifiers) = event, keyCode == MacKeyCode.v, modifiers.contains(.command) {
            syncLocalClipboardToHost()
        }
        control?.send(.input(event))
    }

    func sendKey(_ keyCode: UInt16, modifiers: KeyModifiers = []) {
        let mods = modifiers.union(latchedModifiers)
        latchedModifiers = []
        if mods.contains(.command), keyCode == MacKeyCode.tab || keyCode == MacKeyCode.space {
            sendShortcut(keyCode, modifiers: mods)
            return
        }
        sendInput(.key(keyCode: keyCode, isDown: true, modifiers: mods))
        sendInput(.key(keyCode: keyCode, isDown: false, modifiers: mods))
    }

    /// Sends a complete modifier-wrapped shortcut (e.g. ⌘Tab or ⌘Space) so macOS Dock /
    /// WindowServer / Spotlight see real modifier-down and modifier-up transitions.
    func sendShortcut(_ keyCode: UInt16, modifiers: KeyModifiers) {
        latchedModifiers = []
        let pairs = MacKeyCode.modifierKeyCodes(for: modifiers)
        var active: KeyModifiers = []
        for (flag, code) in pairs {
            active.insert(flag)
            sendInput(.key(keyCode: code, isDown: true, modifiers: active))
        }
        sendInput(.key(keyCode: keyCode, isDown: true, modifiers: active))
        sendInput(.key(keyCode: keyCode, isDown: false, modifiers: active))
        for (flag, code) in pairs.reversed() {
            active.remove(flag)
            sendInput(.key(keyCode: code, isDown: false, modifiers: active))
        }
    }

    func sendSystemGesture(_ action: SystemGestureAction) {
        sendInput(.systemGesture(action))
    }

    /// Software-keyboard text; with latched modifiers a mappable character becomes a shortcut (⌘C).
    func sendText(_ text: String) {
        if !latchedModifiers.isEmpty, text.count == 1,
           let char = text.lowercased().first, let keyCode = MacKeyCode.forCharacter[char] {
            sendKey(keyCode)
        } else if text == "\n" {
            sendKey(MacKeyCode.returnKey)
        } else {
            if !latchedModifiers.isEmpty { latchedModifiers = [] }
            sendInput(.text(text))
        }
    }

    // MARK: Control channel

    private func startAttempt(_ state: ConnectionState) {
        teardown()
        connectionState = state
        guard !retries.isSuspended else { return }
        startAttemptTimeout()
        openControlChannel()
    }

    private static let lanHeadStart: Duration = .milliseconds(350)
    private static let systemTailscaleHeadStart: Duration = .milliseconds(250)
    private static let tailscaleHeadStart: Duration = .milliseconds(550)

    private func openControlChannel() {
        let candidates = {
            let live = candidatesProvider()
            return live.isEmpty ? [MacRouteCandidate(route: activeRoute, target: activeTarget)] : live
        }()
        let specs = TailnetRoute.planDialSpecs(for: candidates)
        guard !specs.isEmpty else {
            allProbesFailed(reason: "No route available")
            return
        }
        let allTiers: [TailnetRoute.DialSpec.Tier] = [.lan, .directOverlay, .embeddedOverlay, .relayFallback]
        let orderedTiers: [(tier: TailnetRoute.DialSpec.Tier, specs: [TailnetRoute.DialSpec])] = allTiers.compactMap { tier in
            let matching = specs.filter { $0.tier == tier }
            return matching.isEmpty ? nil : (tier, matching)
        }

        let race = RouteRace(totalCandidates: specs.count)
        activeRace = race

        @MainActor
        final class TierState {
            var remaining: [TailnetRoute.DialSpec.Tier: Int] = [:]
            var launched: [TailnetRoute.DialSpec.Tier] = []
            var nextIndex = 0
            var launchNext: (@MainActor () -> Void)?

            var hasRemainingLaunched: Bool {
                launched.contains { (remaining[$0] ?? 0) > 0 }
            }

            func advanceIfExhausted(totalTiers: Int, race: RouteRace, cancelTimer: () -> Void) {
                guard !race.hasWinner, nextIndex < totalTiers, !hasRemainingLaunched else { return }
                cancelTimer()
                launchNext?()
            }
        }
        let tierState = TierState()

        func headStart(from previous: TailnetRoute.DialSpec.Tier, to next: TailnetRoute.DialSpec.Tier) -> Duration {
            if previous == .lan { return Self.lanHeadStart }
            if next == .relayFallback { return Self.tailscaleHeadStart }
            if previous == .directOverlay && next == .embeddedOverlay { return Self.systemTailscaleHeadStart }
            return Self.lanHeadStart
        }

        func launchSpec(_ spec: TailnetRoute.DialSpec) {
            guard activeRace === race, !race.hasWinner else { return }
            let proxy: TailnetRoute?
            let session: ControlSession
            switch spec.candidate.target {
            case let .address(host, controlPort):
                guard let route = spec.transport.flatMap({ TailnetRoute.open(host: host, port: controlPort, using: $0) }) else {
                    tierState.remaining[spec.tier, default: 1] -= 1
                    if race.markClosedWithoutSession() == .allFailed {
                        allProbesFailed(reason: nil)
                    } else {
                        tierState.advanceIfExhausted(totalTiers: orderedTiers.count, race: race) {
                            probeTask?.cancel()
                            probeTask = nil
                        }
                    }
                    return
                }
                proxy = route
                session = ControlClient.connect(host: route.host, port: route.port)
            case let .service(endpoint):
                proxy = nil
                session = ControlClient.connect(endpoint: endpoint)
            }
            let sessionID = ObjectIdentifier(session)
            pendingProbes[sessionID] = (
                session: session,
                proxy: proxy,
                candidate: spec.candidate,
                transport: proxy?.transport ?? spec.transport,
                tier: spec.tier
            )
            let auth = ClientAuth(
                session: session,
                clientName: Self.clientName,
                pairingCode: pairingCode,
                requestApproval: pairingCode == nil
            )
            session.start(
                onMessage: { [weak self] message in
                    guard let claim = race.claimOrMatch(sessionID) else {
                        session.close()
                        return
                    }
                    // Auth runs synchronously on the connection queue so rx cipher is live before the next frame.
                    let step = auth.handle(message)
                    let hostID = auth.resolvedHostID
                    let hostName = auth.resolvedHostName
                    // Preserve the wire order, especially a deliberate bye followed by EOF.
                    DispatchQueue.main.async {
                        guard let self, self.activeRace === race else { return }
                        if claim == .justWon {
                            self.promoteWinningProbe(sessionID)
                        }
                        if let hostID, let hostName {
                            if self.resolvedHostID != hostID { self.resolvedHostID = hostID }
                            self.onResolvedIdentity?(hostID, hostName, spec.candidate.target)
                        }
                        guard let control = self.control, ObjectIdentifier(control) == sessionID else { return }
                        self.handle(step)
                    }
                },
                onClose: { [weak self] error in
                    let reason = error?.localizedDescription
                    let outcome = race.markClosed(sessionID)
                    DispatchQueue.main.async {
                        guard let self, self.activeRace === race else { return }
                        if let entry = self.pendingProbes.removeValue(forKey: sessionID) {
                            entry.proxy?.close()
                            tierState.remaining[entry.tier, default: 1] -= 1
                        }
                        switch outcome {
                        case .winnerClosed:
                            self.controlClosed(sessionID, reason: reason)
                        case .allFailed:
                            self.allProbesFailed(reason: reason)
                        case .loserClosed:
                            tierState.advanceIfExhausted(totalTiers: orderedTiers.count, race: race) {
                                self.probeTask?.cancel()
                                self.probeTask = nil
                            }
                        }
                    }
                }
            )
        }

        tierState.launchNext = { [weak self, weak tierState] in
            guard let self, let tierState, self.activeRace === race, !race.hasWinner, tierState.nextIndex < orderedTiers.count else { return }
            let group = orderedTiers[tierState.nextIndex]
            tierState.nextIndex += 1
            tierState.launched.append(group.tier)
            tierState.remaining[group.tier] = group.specs.count
            for spec in group.specs {
                launchSpec(spec)
            }
            guard self.activeRace === race, !race.hasWinner, tierState.nextIndex < orderedTiers.count else { return }
            let nextTier = orderedTiers[tierState.nextIndex].tier
            let delay = headStart(from: group.tier, to: nextTier)
            self.probeTask?.cancel()
            self.probeTask = Task { [weak self, weak tierState] in
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled, self.activeRace === race, !race.hasWinner else { return }
                tierState?.launchNext?()
            }
        }

        tierState.launchNext?()
    }

    private func promoteWinningProbe(_ winnerID: ObjectIdentifier) {
        probeTask?.cancel()
        probeTask = nil
        if let winner = pendingProbes.removeValue(forKey: winnerID) {
            control = winner.session
            activeTarget = winner.candidate.target
            activeRoute = winner.candidate.route
            activeTransport = winner.transport
            if let proxy = winner.proxy {
                proxies.track(proxy)
            }
        }
        let losers = pendingProbes
        pendingProbes = [:]
        for (_, loser) in losers {
            loser.session.close()
            loser.proxy?.close()
        }
    }

    private func allProbesFailed(reason: String?) {
        switch connectionState {
        case .closed, .failed, .pairingRequired, .sessionBusy:
            return
        case .streaming, .reconnecting, .idle, .connecting, .awaitingApproval:
            if autoReconnect {
                scheduleReconnect()
            } else {
                fail(reason ?? "Disconnected")
            }
        }
    }

    private func sendHelloIfReady() {
        guard !retries.isSuspended, mediaCipher != nil, !helloSent, let control, let spec = requestedSpec else { return }
        helloSent = true
        lastSentSpec = spec
        control.send(.hello(
            protocolVersion: NeoseiProtocol.version,
            clientName: Self.clientName,
            display: spec,
            mediaUDPPort: NeoseiProtocol.defaultMediaPort
        ))
        startAttemptTimeout()
    }

    private func handle(_ step: ClientAuth.Step) {
        switch step {
        case let .passthrough(message):
            handle(message)
        case .consumed:
            break
        case let .accepted(cipher):
            if case .awaitingApproval = connectionState { connectionState = .connecting }
            mediaCipher = cipher
            pairingCode = nil
            invitedCode = false
            sendHelloIfReady()
        case let .awaitingApproval(hostName):
            autoReconnect = false
            reconnectTask?.cancel()
            attemptTimeout?.cancel()
            connectionState = .awaitingApproval(hostName: hostName)
        case let .rejected(hostName, invalidCode):
            if invalidCode, invitedCode {
                // Try once as an uninvited device, which the host may let in on its own or ask about.
                invitedCode = false
                pairingCode = nil
                startAttempt(.connecting)
                return
            }
            autoReconnect = false
            reconnectTask?.cancel()
            teardown()
            connectionState = .pairingRequired(hostName: hostName, invalidCode: invalidCode)
        case .selfHost:
            autoReconnect = false
            reconnectTask?.cancel()
            fail("This Mac")
        }
    }

    private func handle(_ message: ControlMessage) {
        switch message {
        case let .welcome(version, hostName, display, hostMediaPort, tailscaleHosts, macAddress, irohEndpointID, irohRelayURL):
            guard version == NeoseiProtocol.version else {
                fail("Protocol v\(version)")
                return
            }
            if let hostID = resolvedHostID, let tailscaleHosts, !tailscaleHosts.isEmpty {
                onUpdatedTailscaleHosts?(hostID, hostName, tailscaleHosts)
            }
            if let hostID = resolvedHostID, let irohEndpointID, !irohEndpointID.isEmpty {
                onUpdatedIroh?(hostID, hostName, irohEndpointID, irohRelayURL)
            }
            activeDisplay = display
            if display.quality == .high, effectiveStreamQuality == .sharpText {
                chroma444Unavailable = true
            }
            isRecoveringVideo = connectionState == .reconnecting
            connectionState = .streaming(hostName: hostName)
            autoReconnect = true
            reconnectTask?.cancel()
            attemptTimeout?.cancel()
            mediaPort = hostMediaPort
            guard !retries.isSuspended else { return }
            audioPlayer.start()
            decoder.reset()
            openMediaChannel(port: hostMediaPort)
            startTelemetry(resuming: false)
            sendResizeIfNeeded()
            learn(macAddress: macAddress)
            syncLocalClipboardToHost()
            startClipboardMonitoring()
        case let .hostState(isLocked, keepAwake, macAddress, microphoneReady, voiceKey, curtainMode):
            #if os(iOS)
            if hostMicrophoneReady == false, microphoneReady == true { microphoneJustInstalled = true }
            hostMicrophoneReady = microphoneReady
            hostVoiceKey = voiceKey
            #endif
            if hostIsLocked, !isLocked { lockedFromHere = false }
            hostIsLocked = isLocked
            hostKeepAwake = keepAwake
            hostCurtainMode = curtainMode
            learn(macAddress: macAddress)
        case let .displayResize(display):
            activeDisplay = display
            if display.quality == .high, effectiveStreamQuality == .sharpText {
                chroma444Unavailable = true
            }
        case let .pong(nonce, clientSentAtUs, _):
            guard nonce <= pingNonce, watchdog?.receivePong(nonce) == true else { return }
            rttMs = Int((Self.nowUs &- clientSentAtUs) / 1000)
            // The host may close media just before a deliberate bye. Reopen only once,
            // and only after the *same* control session answers a fresh ping.
            if mediaClient == nil, !reopeningMedia, let mediaPort {
                reopeningMedia = true
                openMediaChannel(port: mediaPort)
            }
        case let .clipboard(text):
            lastSyncedClipboard = text
            lastPasteboardChangeCount = Self.writeClipboard(text)
        case let .bye(reason):
            autoReconnect = false
            teardown()
            connectionState = reason.isEmpty ? .closed : .failed(reason)
        case let .sessionBusy(hostName, activeClientName):
            autoReconnect = false
            attemptTimeout?.cancel()
            helloSent = false
            stopClipboardMonitoring()
            telemetryTask?.cancel()
            telemetryTask = nil
            connectionState = .sessionBusy(hostName: hostName, activeClientName: activeClientName)
        case let .ping(nonce, sentAtUs):
            control?.send(.pong(nonce: nonce, clientSentAtUs: sentAtUs, serverReceivedAtUs: Self.nowUs))
        case .hello, .input, .requestIDR, .requestPreview, .previewFrame, .setCursorVisible, .authChallenge, .authResponse, .authResult, .powerAction, .unlockSession, .microphone, .installMicrophone, .setVoiceKey, .setCurtainMode:
            break
        }
    }

    private func learn(macAddress: String?) {
        guard let macAddress, !macAddress.isEmpty else { return }
        if hostMacAddress != macAddress { hostMacAddress = macAddress }
        if let hostID = resolvedHostID { onLearnedMacAddress?(hostID, macAddress) }
    }

    private func controlClosed(_ sessionID: ObjectIdentifier, reason: String?) {
        guard let control, ObjectIdentifier(control) == sessionID else { return }
        if autoReconnect {
            scheduleReconnect()
            return
        }
        teardown()
        connectionState = reason.map { .failed($0) } ?? .closed
    }

    /// Give route selection / authentication and the host's serialized display setup
    /// independent deadlines. A new hello must not inherit the time spent dialling.
    private func startAttemptTimeout() {
        attemptTimeout?.cancel()
        attemptTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, !Task.isCancelled, !self.retries.isSuspended else { return }
            self.allProbesFailed(reason: "Connection timed out")
        }
    }

    private func scheduleReconnect(immediately: Bool = false) {
        reconnectTask?.cancel()
        teardown()
        connectionState = .reconnecting
        guard !retries.isSuspended else { return }
        guard let delay = retries.nextDelay() else {
            connectionState = .failed("Connection lost")
            return
        }
        reconnectTask = Task { [weak self] in
            if !immediately { try? await Task.sleep(for: delay) }
            guard let self, !Task.isCancelled else { return }
            // A LAN stream can fall back to a cached iroh route after changing networks.
            let targets = Set(self.candidatesProvider().map(\.target) + [self.activeTarget])
            for case let .address(host, _) in targets {
                if let endpointID = IrohTunnel.endpointID(fromHost: host) {
                    await IrohTunnel.shared.invalidateConnection(to: endpointID)
                }
            }
            guard !Task.isCancelled, self.connectionState == .reconnecting else { return }
            self.startAttempt(.reconnecting)
        }
    }

    private func fail(_ reason: String) {
        autoReconnect = false
        teardown()
        connectionState = .failed(reason)
    }

    /// Discard everything decoded before suspension / EOF. A surviving control channel
    /// can restore media with the existing session cipher without rebuilding the display.
    private func probeStream() {
        if mediaClient == nil { isRecoveringVideo = true }
        decoder.reset()
        startTelemetry(resuming: true)
        if mediaClient != nil { requestIDR() }
    }

    private func closeMediaChannel() {
        mediaClient?.stop()
        mediaClient = nil
        mediaRoute?.close()
        mediaRoute = nil
    }

    private func openMediaChannel(port: UInt16) {
        closeMediaChannel()
        let host: String? = switch activeTarget {
        case let .address(addr, _): addr
        case .service: control?.remoteHostString
        }
        guard let host, port != 0, let mediaCipher,
              let route = TailnetRoute.open(host: host, port: port, using: activeTransport ?? .direct)
        else { return }
        mediaRoute = route
        let client = MediaStreamClient(host: route.host, port: route.port, cipher: mediaCipher)
        mediaClient = client
        client.start(
            onReady: { [weak self, weak client] in
                Task { @MainActor in
                    guard let self, let client, self.mediaClient === client else { return }
                    self.requestIDR()
                }
            },
            onClose: { [weak self, weak client] in
                Task { @MainActor in
                    guard let self, let client, self.mediaClient === client else { return }
                    self.closeMediaChannel()
                    // A second EOF must not extend the probe deadline or race a host bye.
                    guard !self.retries.isSuspended, !self.reopeningMedia else { return }
                    self.probeStream()
                }
            },
            onFrame: { [decoder, audioPlayer] frame in
                if frame.kind == .audio {
                    audioPlayer.ingest(frame.payload, flags: frame.flags, timestampUs: frame.timestampUs)
                } else {
                    decoder.ingest(frame)
                }
            }
        )
    }

    private func teardown() {
        attemptTimeout?.cancel()
        watchdog = nil
        isRecoveringVideo = false
        stopClipboardMonitoring()
        #if os(iOS)
        stopTalking()
        _ = hardwareKeyboard.releaseAll()
        #endif
        hostIsLocked = false
        hostKeepAwake = false
        hostCurtainMode = nil
        if !latchedModifiers.isEmpty { latchedModifiers = [] }
        resizeTask?.cancel()
        lastSentSpec = nil
        // A resize still waiting out its debounce must not be lost: the next hello carries it.
        if requestedSpec != nil, let viewportMetrics {
            requestedSpec = Self.displaySpec(
                for: viewportMetrics,
                factor: displayScaleFactor,
                quality: effectiveStreamQuality,
                frameRate: frameRatePreference
            )
        }
        telemetryTask?.cancel()
        probeTask?.cancel()
        probeTask = nil
        activeRace = nil
        let probes = pendingProbes
        pendingProbes = [:]
        for (_, probe) in probes {
            probe.session.close()
            probe.proxy?.close()
        }
        let control = self.control
        self.control = nil
        control?.close()
        closeMediaChannel()
        mediaPort = nil
        reopeningMedia = false
        decoder.reset(suspended: true)
        activeTransport = nil
        proxies.closeAll()
        audioPlayer.stop()
        mediaCipher = nil
        helloSent = false
        fps = 0
        rttMs = nil
        irohPath = nil
    }

    private func sendPing() {
        pingNonce &+= 1
        control?.send(.ping(nonce: pingNonce, sentAtUs: Self.nowUs))
    }

    private func startTelemetry(resuming: Bool) {
        telemetryTask?.cancel()
        watchdog = StreamWatchdog(firstPing: pingNonce &+ 1, resuming: resuming)
        sendPing()
        telemetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.fps = self.decoder.drainRenderedFrameCount()
                switch self.watchdog?.check(videoAdvanced: self.mediaClient != nil && self.fps > 0) {
                case .reconnect:
                    // A layer that stayed black despite receiving samples must not be
                    // reused for every retry. Ordinary network drops keep the canvas.
                    if self.fps == 0, self.decoder.rendererStalled {
                        self.videoSurfaceGeneration &+= 1
                    }
                    self.scheduleReconnect()
                    return
                case .requestKeyframe:
                    self.requestIDR()
                default:
                    break
                }
                if self.watchdog?.hasRecovered == true {
                    self.retries.reset()
                    self.reopeningMedia = false
                    self.isRecoveringVideo = false
                    self.sendResizeIfNeeded()
                }
                self.sendPing()
                if self.activeRoute == .iroh, case let .address(host, _) = self.activeTarget,
                   let endpointID = IrohTunnel.endpointID(fromHost: host) {
                    let path = await IrohTunnel.shared.path(to: endpointID)
                    guard !Task.isCancelled else { return }
                    self.irohPath = path.map { $0.relayed ? "Relay" : "Direct" }
                }
            }
        }
    }

    // MARK: Platform

    private static var nowUs: UInt64 { DispatchTime.now().uptimeNanoseconds / 1000 }

    static var clientName: String {
        #if os(iOS)
        UIDevice.current.name
        #else
        Host.current().localizedName ?? "Mac"
        #endif
    }

    /// Sends local clipboard text to the host so ⌘V on the remote Mac pastes it.
    /// Reads only when the pasteboard changed, which keeps iOS paste prompts to a minimum.
    private func syncLocalClipboardToHost() {
        guard helloSent, let control else { return }
        let changeCount = Self.pasteboardChangeCount
        guard changeCount != lastPasteboardChangeCount else { return }
        lastPasteboardChangeCount = changeCount
        guard let text = Self.readClipboard(), !text.isEmpty, text != lastSyncedClipboard else { return }
        lastSyncedClipboard = text
        control.send(.clipboard(text: text))
    }

    /// iOS is notified of pasteboard changes; macOS has no notification, so it polls the change
    /// count (never the contents) twice a second. Both run only while streaming in the foreground.
    private func startClipboardMonitoring() {
        stopClipboardMonitoring()
        guard helloSent, isAppActive else { return }
        #if os(iOS)
        clipboardObserver = NotificationCenter.default.addObserver(
            forName: UIPasteboard.changedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncLocalClipboardToHost() }
        }
        #else
        clipboardTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled else { return }
                self.syncLocalClipboardToHost()
            }
        }
        #endif
    }

    private func stopClipboardMonitoring() {
        #if os(iOS)
        if let clipboardObserver { NotificationCenter.default.removeObserver(clipboardObserver) }
        clipboardObserver = nil
        #else
        clipboardTask?.cancel()
        clipboardTask = nil
        #endif
    }

    /// Returns the pasteboard change count after writing.
    private static func writeClipboard(_ text: String) -> Int {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        return pasteboardChangeCount
    }

    private static func readClipboard() -> String? {
        #if os(iOS)
        UIPasteboard.general.hasStrings ? UIPasteboard.general.string : nil
        #else
        NSPasteboard.general.string(forType: .string)
        #endif
    }

    private static var pasteboardChangeCount: Int {
        #if os(iOS)
        UIPasteboard.general.changeCount
        #else
        NSPasteboard.general.changeCount
        #endif
    }
}

/// User-selected frame rate cap on ProMotion displays.
enum FrameRatePreference: String, CaseIterable, Equatable {
    case auto
    case cap60
}

/// One choice in the display scale menu, named the way macOS names its own.
struct DisplayScaleOption: Identifiable, Equatable {
    let factor: Double
    let title: String

    var id: Double { factor }

    private static let factors = [0.75, 1.0, 1.25]

    /// A phone-density screen with room to work on gets larger text; everything else its native resolution.
    static func standardFactor(for metrics: ViewportMetrics) -> Double {
        metrics.scale >= 3 && metrics.isRoomy ? 0.75 : 1.0
    }

    /// The scales one step either side of this screen's standard, largest text first.
    static func options(for metrics: ViewportMetrics) -> [DisplayScaleOption] {
        let standard = factors.firstIndex(of: standardFactor(for: metrics)) ?? 0
        return factors.indices.filter { abs($0 - standard) <= 1 }.map { index in
            DisplayScaleOption(
                factor: factors[index],
                title: index < standard ? "Larger Text" : index == standard ? "Default" : "More Space"
            )
        }
    }
}

/// Thread-safe Happy Eyeballs coordinator: first probe to receive a Host message wins immediately
/// on the connection queue; losing probes are closed and ignored.
private final class RouteRace: @unchecked Sendable {
    enum Claim { case justWon, existingWinner }
    enum CloseOutcome { case winnerClosed, allFailed, loserClosed }

    private let lock = NSLock()
    private let totalCandidates: Int
    private var winnerID: ObjectIdentifier?
    private var closedBeforeWin = 0

    init(totalCandidates: Int) {
        self.totalCandidates = max(totalCandidates, 1)
    }

    var hasWinner: Bool {
        lock.withLock { winnerID != nil }
    }

    func claimOrMatch(_ id: ObjectIdentifier) -> Claim? {
        lock.withLock {
            if let existing = winnerID {
                return existing == id ? .existingWinner : nil
            }
            winnerID = id
            return .justWon
        }
    }

    func markClosed(_ id: ObjectIdentifier) -> CloseOutcome {
        lock.withLock {
            if let existing = winnerID {
                return existing == id ? .winnerClosed : .loserClosed
            }
            closedBeforeWin += 1
            return closedBeforeWin >= totalCandidates ? .allFailed : .loserClosed
        }
    }

    func markClosedWithoutSession() -> CloseOutcome {
        lock.withLock {
            if winnerID != nil { return .loserClosed }
            closedBeforeWin += 1
            return closedBeforeWin >= totalCandidates ? .allFailed : .loserClosed
        }
    }
}
