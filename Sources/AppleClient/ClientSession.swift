import Foundation
import Network
import Observation
import SharedCore
import TransportKit
#if os(iOS)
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
        /// The host doesn't trust this device yet and wants its 6-digit code.
        case pairingRequired(hostName: String, invalidCode: Bool)
        /// A live stream dropped; retrying with backoff.
        case reconnecting
        case failed(String)
        case closed
    }

    private(set) var connectionState: ConnectionState = .idle
    private(set) var fps = 0
    private(set) var rttMs: Int?
    private(set) var activeDisplay: DisplaySpec?
    /// Sticky modifiers from the on-screen modifier row, applied to the next key or character.
    var latchedModifiers: KeyModifiers = []
    /// Remote resolution relative to the viewport: below 1 enlarges macOS UI, above 1 fits more on screen.
    private(set) var displayScaleFactor = 1.0
    var isMuted = false {
        didSet { audioPlayer.isMuted = isMuted }
    }

    @ObservationIgnored let decoder = VideoStreamDecoder()
    @ObservationIgnored private let audioPlayer = AudioStreamPlayer()
    /// Last text exchanged with the host, so a synced value is never echoed back.
    @ObservationIgnored private var lastSyncedClipboard: String?
    @ObservationIgnored private var lastPasteboardChangeCount: Int?
    @ObservationIgnored private let target: MacTarget
    @ObservationIgnored private var mediaClient: MediaStreamClient?
    @ObservationIgnored private let proxies = TailnetProxies()
    @ObservationIgnored private var control: ControlSession?
    /// Set once the host accepts our identity; the control channel is encrypted from then on.
    @ObservationIgnored private var mediaCipher: SessionCipher?
    @ObservationIgnored private var pairingCode: String?
    @ObservationIgnored private var helloSent = false
    /// True after a stream was established, until the user or host ends it deliberately.
    @ObservationIgnored private var autoReconnect = false
    @ObservationIgnored private var reconnectAttempt = 0
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var requestedSpec: DisplaySpec?
    @ObservationIgnored private var viewportMetrics: ViewportMetrics?
    @ObservationIgnored private var resizeTask: Task<Void, Never>?
    @ObservationIgnored private var telemetryTask: Task<Void, Never>?
    @ObservationIgnored private var pingNonce: UInt64 = 0

    init(target: MacTarget) {
        self.target = target
        decoder.onRequestIDR = { [weak self] in
            Task { @MainActor in self?.requestIDR() }
        }
    }

    // MARK: Lifecycle

    func connect() {
        switch connectionState {
        case .idle, .closed, .failed, .pairingRequired: break
        case .connecting, .streaming, .reconnecting: return
        }
        reconnectTask?.cancel()
        startAttempt(.connecting)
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
        guard helloSent else { return }
        control?.send(.requestIDR)
    }

    func setRemoteCursorVisible(_ visible: Bool) {
        guard helloSent else { return }
        control?.send(.setCursorVisible(visible))
    }

    func resumeFromBackground() {
        decoder.resync()
        syncLocalClipboardToHost()
    }

    // MARK: Viewport

    /// The first metrics are applied immediately; later changes are debounced (rotation, window resize).
    func updateViewport(_ metrics: ViewportMetrics) {
        viewportMetrics = metrics
        let spec = Self.displaySpec(for: metrics, factor: displayScaleFactor)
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
            if self.helloSent { self.control?.send(.displayResize(spec)) }
        }
    }

    static let displayScaleFactors = [1.0, 0.75, 1.25]

    func cycleDisplayScale() {
        let factors = Self.displayScaleFactors
        displayScaleFactor = factors[((factors.firstIndex(of: displayScaleFactor) ?? 0) + 1) % factors.count]
        if let viewportMetrics { updateViewport(viewportMetrics) }
    }

    static func displaySpec(for metrics: ViewportMetrics, factor: Double) -> DisplaySpec {
        func even(_ value: CGFloat) -> Int { max(2, Int((value / 2).rounded()) * 2) }
        let pixelsPerPoint = metrics.scale * factor
        return DisplaySpec(
            pixelWidth: even(metrics.pointSize.width * pixelsPerPoint),
            pixelHeight: even(metrics.pointSize.height * pixelsPerPoint),
            scale: Double(metrics.scale),
            refreshRate: metrics.maximumFramesPerSecond >= 120 ? 120 : 60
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
        sendInput(.key(keyCode: keyCode, isDown: true, modifiers: mods))
        sendInput(.key(keyCode: keyCode, isDown: false, modifiers: mods))
    }

    /// Software-keyboard text; with latched modifiers a mappable character becomes a shortcut (⌘C).
    func sendText(_ text: String) {
        if !latchedModifiers.isEmpty, text.count == 1,
           let char = text.lowercased().first, let keyCode = MacKeyCode.forCharacter[char] {
            sendKey(keyCode)
        } else if text == "\n" {
            sendKey(MacKeyCode.returnKey)
        } else {
            sendInput(.text(text))
        }
    }

    // MARK: Control channel

    private func startAttempt(_ state: ConnectionState) {
        teardown()
        decoder.resync()
        connectionState = state
        openControlChannel()
    }

    private func openControlChannel() {
        let session: ControlSession
        switch target {
        case let .address(host, controlPort):
            let route = TailnetRoute.resolve(host: host, port: controlPort)
            proxies.track(route)
            session = ControlClient.connect(host: route.host, port: route.port)
        case let .service(endpoint):
            session = ControlClient.connect(endpoint: endpoint)
        }
        control = session
        let sessionID = ObjectIdentifier(session)
        let auth = ClientAuth(session: session, clientName: Self.clientName, pairingCode: pairingCode)
        session.start(
            onMessage: { [weak self] message in
                // Auth runs on the connection queue so the rx cipher is live before the next frame.
                let step = auth.handle(message)
                Task { @MainActor in
                    guard let self, let control = self.control, ObjectIdentifier(control) == sessionID else { return }
                    self.handle(step)
                }
            },
            onClose: { [weak self] error in
                let reason = error?.localizedDescription
                Task { @MainActor in self?.controlClosed(sessionID, reason: reason) }
            }
        )
    }

    private func sendHelloIfReady() {
        guard mediaCipher != nil, !helloSent, let control, let spec = requestedSpec else { return }
        helloSent = true
        control.send(.hello(
            protocolVersion: NeoseiProtocol.version,
            clientName: Self.clientName,
            display: spec,
            mediaUDPPort: NeoseiProtocol.defaultMediaPort
        ))
        startTelemetry()
    }

    private func handle(_ step: ClientAuth.Step) {
        switch step {
        case let .passthrough(message):
            handle(message)
        case .consumed:
            break
        case let .accepted(cipher):
            mediaCipher = cipher
            pairingCode = nil
            sendHelloIfReady()
        case let .rejected(hostName, invalidCode):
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
        case let .welcome(version, hostName, display, hostMediaPort):
            guard version == NeoseiProtocol.version else {
                fail("Protocol v\(version)")
                return
            }
            activeDisplay = display
            connectionState = .streaming(hostName: hostName)
            autoReconnect = true
            reconnectAttempt = 0
            reconnectTask?.cancel()
            audioPlayer.start()
            openMediaChannel(port: hostMediaPort)
            if let requestedSpec, requestedSpec != display {
                control?.send(.displayResize(requestedSpec))
            }
        case let .displayResize(display):
            activeDisplay = display
        case let .pong(_, clientSentAtUs, _):
            rttMs = Int((Self.nowUs &- clientSentAtUs) / 1000)
        case let .clipboard(text):
            lastSyncedClipboard = text
            lastPasteboardChangeCount = Self.writeClipboard(text)
        case let .bye(reason):
            autoReconnect = false
            teardown()
            connectionState = reason.isEmpty ? .closed : .failed(reason)
        case let .ping(nonce, sentAtUs):
            control?.send(.pong(nonce: nonce, clientSentAtUs: sentAtUs, serverReceivedAtUs: Self.nowUs))
        case .hello, .input, .requestIDR, .requestPreview, .previewFrame, .setCursorVisible, .authChallenge, .authResponse, .authResult:
            break
        }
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

    private static let maxReconnectAttempts = 6
    private static let reconnectAttemptTimeout: Duration = .seconds(5)

    /// Backoff 0.5s → 1s → 2s → 4s (capped), up to six attempts; an attempt that doesn't
    /// reach `welcome` in time counts as failed (e.g. a socket stuck waiting for a network).
    private func scheduleReconnect() {
        reconnectTask?.cancel()
        teardown()
        guard reconnectAttempt < Self.maxReconnectAttempts else {
            autoReconnect = false
            connectionState = .failed("Connection lost")
            return
        }
        connectionState = .reconnecting
        let delay = min(0.5 * Double(1 << reconnectAttempt), 4)
        reconnectAttempt += 1
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.connectionState == .reconnecting else { return }
            self.startAttempt(.reconnecting)
            try? await Task.sleep(for: Self.reconnectAttemptTimeout)
            guard !Task.isCancelled, self.connectionState == .reconnecting else { return }
            self.scheduleReconnect()
        }
    }

    private func fail(_ reason: String) {
        teardown()
        connectionState = .failed(reason)
    }

    private func openMediaChannel(port: UInt16) {
        mediaClient?.stop()
        let host: String? = switch target {
        case let .address(addr, _): addr
        case .service: control?.remoteHostString
        }
        guard let host else { return }
        let route = TailnetRoute.resolve(host: host, port: port)
        proxies.track(route)
        let client = MediaStreamClient(host: route.host, port: route.port, cipher: mediaCipher)
        mediaClient = client
        client.start(
            onReady: { [weak self] in
                Task { @MainActor in self?.requestIDR() }
            },
            onFrame: { [decoder, audioPlayer] frame in
                if frame.kind == .audio {
                    audioPlayer.ingest(frame.payload, flags: frame.flags)
                } else {
                    decoder.ingest(frame)
                }
            }
        )
    }

    private func teardown() {
        resizeTask?.cancel()
        telemetryTask?.cancel()
        let control = self.control
        self.control = nil
        control?.close()
        mediaClient?.stop()
        mediaClient = nil
        proxies.closeAll()
        audioPlayer.stop()
        mediaCipher = nil
        helloSent = false
        fps = 0
        rttMs = nil
    }

    private func startTelemetry() {
        telemetryTask?.cancel()
        telemetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.fps = self.decoder.drainRenderedFrameCount()
                self.pingNonce &+= 1
                self.control?.send(.ping(nonce: self.pingNonce, sentAtUs: Self.nowUs))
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
