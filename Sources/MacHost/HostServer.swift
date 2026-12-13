import AppKit
import CryptoKit
import CVirtualDisplayBridge
import Observation
import OSLog
import SharedCore
import TransportKit

let hostLog = Logger(subsystem: "com.jerrychaox.neosei.host", category: "host")

/// Streams to one client at a time: a virtual display sized to the client, streamed while the session lives.
/// Every connection must authenticate (and is then encrypted) before it may stream or ask for a one-shot preview;
/// previews never disturb the active stream.
@MainActor @Observable
final class HostServer {
    private(set) var isHosting = false
    private(set) var connectedClientName: String?
    private(set) var isStreaming = false
    private(set) var currentFPS = 0
    private(set) var currentMbps = 0.0

    let trust = TrustStore()
    let power = PowerManager()
    let updates = UpdateChecker()

    @ObservationIgnored private let clipboard = ClipboardSync()
    @ObservationIgnored private let hostName = Host.current().localizedName ?? "Mac"
    @ObservationIgnored private var server: ControlServer?
    @ObservationIgnored private var mediaServer: MediaStreamServer?
    @ObservationIgnored private var session: ControlSession?
    @ObservationIgnored private var activeClientID: String?
    /// Connections not yet authenticated, or authenticated but not yet asking to stream (`hello`) or for a preview.
    @ObservationIgnored private var pendingConnections: [ObjectIdentifier: PendingConnection] = [:]
    @ObservationIgnored private lazy var approvalHUD = TrustApprovalHUD()
    @ObservationIgnored private var display: NSVirtualDisplayHandle?
    @ObservationIgnored private var displayMirror: DisplayMirror?
    @ObservationIgnored private var pipeline: StreamPipeline?
    @ObservationIgnored private var input: InputInjector?
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private let pathWatcher = NetworkPathWatcher()
    @ObservationIgnored private var lastPublishedTXTKey = ""
    /// Display/pipeline reconfiguration awaits across suspension points; chaining keeps hello → resize → resize ordered.
    @ObservationIgnored private var reconfiguration: Task<Void, Never>?

    init() {
        if EmbeddedTailscale.shared.isEnabled { startEmbeddedTailscale() }
        power.onStateChanged = { [weak self] in
            guard let self else { return }
            self.session?.send(self.hostState)
        }
    }

    /// Runs the built-in tsnet node in host mode, which forwards tailnet traffic to the control and media ports.
    func startEmbeddedTailscale() {
        EmbeddedTailscale.shared.start(hostname: hostName, hostMode: true)
    }

    func setHosting(_ on: Bool) {
        guard on != isHosting else { return }
        if on {
            let server = ControlServer()
            let mediaServer = MediaStreamServer()
            do {
                try mediaServer.start(
                    port: NeoseiProtocol.defaultMediaPort,
                    onClientConnected: { [weak self] in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                hostLog.info("Media stream client connected; requesting keyframe")
                                self?.pipeline?.requestKeyframe()
                            }
                        }
                    },
                    onFrameDropped: { [weak self] in
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.pipeline?.notifyCongestion() } }
                    }
                )
                let lanIPv4 = Self.primaryLANIPv4()
                let tsHosts = currentTailscaleHosts()
                let macAddress = power.primaryMACAddress
                lastPublishedTXTKey = "\(lanIPv4 ?? "")|\(tsHosts.joined(separator: ","))|\(macAddress ?? "")"
                try server.start(
                    port: NeoseiProtocol.defaultControlPort,
                    serviceName: hostName,
                    hostID: trust.identity.deviceID,
                    lanIPv4: lanIPv4,
                    tailscaleHosts: tsHosts,
                    macAddress: macAddress
                ) { [weak self] session in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.accept(session) } }
                }
            } catch {
                mediaServer.stop()
                server.stop()
                hostLog.error("Host server failed to start: \(error.localizedDescription, privacy: .public)")
                return
            }
            self.mediaServer = mediaServer
            self.server = server
            startBonjourTXTMonitor()
        } else {
            stopBonjourTXTMonitor()
            endSession()
            pendingConnections.values.forEach { $0.session.close() }
            pendingConnections = [:]
            mediaServer?.stop()
            mediaServer = nil
            server?.stop()
            server = nil
        }
        isHosting = on
    }

    private func startBonjourTXTMonitor() {
        // Pure event-driven: refreshes Bonjour TXT only on OS network/VPN path changes or Tailscale IP updates (0 idle timers).
        pathWatcher.start { [weak self] in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                self?.refreshBonjourTXTIfChanged()
            }
        }
        EmbeddedTailscale.shared.onSelfIPChanged = { [weak self] _ in
            self?.refreshBonjourTXTIfChanged()
        }
    }

    private func stopBonjourTXTMonitor() {
        pathWatcher.stop()
        EmbeddedTailscale.shared.onSelfIPChanged = nil
    }

    private func refreshBonjourTXTIfChanged() {
        guard let server else { return }
        let lanIPv4 = Self.primaryLANIPv4()
        let tsHosts = currentTailscaleHosts()
        let macAddress = power.primaryMACAddress
        let key = "\(lanIPv4 ?? "")|\(tsHosts.joined(separator: ","))|\(macAddress ?? "")"
        guard key != lastPublishedTXTKey else { return }
        lastPublishedTXTKey = key
        server.updateBonjourTXT(
            serviceName: hostName,
            hostID: trust.identity.deviceID,
            lanIPv4: lanIPv4,
            tailscaleHosts: tsHosts,
            macAddress: macAddress
        )
        hostLog.info("Updated Bonjour TXT ip4=\(lanIPv4 ?? "-", privacy: .public) ts=\(tsHosts.joined(separator: ","), privacy: .public)")
    }

    /// Live Tailscale IPv4 addresses for this Mac (built-in `tsnet` IP first if running, then system Tailscale `utun` IP).
    private func currentTailscaleHosts() -> [String] {
        var result: [String] = []
        if let embedded = EmbeddedTailscale.shared.selfIP, !embedded.isEmpty {
            result.append(embedded)
        }
        for ip in Self.systemTailscaleIPv4s() where !result.contains(ip) {
            result.append(ip)
        }
        return result
    }

    private static func systemTailscaleIPv4s() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var ips: [String] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0
            if isUp, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if EmbeddedTailscale.isTailscaleAddress(ip), !ips.contains(ip) {
                        ips.append(ip)
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return ips
    }

    /// Returns this Mac's primary physical Wi-Fi/Ethernet IPv4 (e.g. `en0` = `192.168.5.19`),
    /// explicitly skipping VPN `utun*`, VM `bridge*`, loopback, and Tailscale CGNAT interfaces.
    private static func primaryLANIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var candidates: [(iface: String, ip: String)] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0
            if isUp, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                if name.hasPrefix("en") {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: host)
                        if !ip.hasPrefix("169.254.") && !EmbeddedTailscale.isTailscaleAddress(ip) {
                            candidates.append((name, ip))
                        }
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return candidates.sorted { $0.iface < $1.iface }.first?.ip
    }

    // MARK: - Session

    func revoke(clientID: String) {
        trust.revoke(clientID: clientID)
        for (id, pending) in pendingConnections where pending.clientID == clientID {
            pendingConnections[id] = nil
            pending.session.close()
        }
        if activeClientID == clientID { endSession() }
    }

    private static let authTimeout = Duration.seconds(120)

    private func accept(_ newSession: ControlSession) {
        let id = ObjectIdentifier(newSession)
        let pending = PendingConnection(session: newSession)
        pendingConnections[id] = pending
        let challenge = ControlMessage.authChallenge(
            hostID: trust.identity.deviceID,
            hostName: hostName,
            nonce: pending.nonce,
            ephemeralPublicKey: pending.hostEphemeral.publicKey.rawRepresentation
        )
        Task { [weak self] in
            try? await Task.sleep(for: Self.authTimeout)
            guard let self, self.pendingConnections[id] === pending, !pending.authenticated else { return }
            self.pendingConnections[id] = nil
            newSession.close()
        }
        // Main-queue hops (not Tasks) keep control messages strictly FIFO, which input down/up pairs rely on.
        newSession.start(
            onReady: { newSession.send(challenge) },
            onMessage: { [weak self] message in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(message, from: newSession) } }
            },
            onClose: { [weak self] _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.pendingConnections[id] = nil
                        self?.approvalHUD.dismiss(ifMatching: id)
                        if self?.session === newSession { self?.endSession() }
                    }
                }
            }
        )
    }

    private func handle(_ message: ControlMessage, from source: ControlSession) {
        guard source === session else {
            handleFirst(message, from: source)
            return
        }
        switch message {
        case let .hello(version, clientName, spec, mediaPort, _):
            guard version == NeoseiProtocol.version, let clientHost = source.remoteHostString else {
                source.send(.bye(reason: "Unsupported protocol"))
                endSession()
                return
            }
            connectedClientName = clientName
            clipboard.start { [weak self] text in self?.session?.send(.clipboard(text: text)) }
            reconfigure { await $0.beginStreaming(spec: spec, clientHost: clientHost, mediaPort: mediaPort, for: source) }
        case let .displayResize(spec):
            reconfigure { await $0.resize(to: spec) }
        case let .input(event):
            input?.inject(event)
            if power.isScreenLocked {
                // If macOS dismissed an idle screen saver or unlocked without delivering a notification, sync promptly.
                power.refreshLockState()
            }
        case let .clipboard(text):
            clipboard.applyRemote(text)
        case let .powerAction(action):
            power.perform(action)
        case let .unlockSession(password):
            power.unlockSession(password: password)
        case let .setCursorVisible(visible):
            pipeline?.setCursorVisible(visible)
        case .requestIDR:
            pipeline?.requestKeyframe()
        case let .ping(nonce, sentAtUs):
            let nowUs = UInt64(Date().timeIntervalSince1970 * 1_000_000)
            source.send(.pong(nonce: nonce, clientSentAtUs: sentAtUs, serverReceivedAtUs: nowUs))
        case .bye:
            endSession()
        case .requestPreview:
            servePreview(maxWidth: Self.previewDefaultWidth, requesterClientID: activeClientID, to: source, closeAfter: false)
        case .welcome, .pong, .previewFrame, .sessionBusy, .authChallenge, .authResponse, .authResult, .hostState:
            break
        }
    }

    private var hostState: ControlMessage {
        .hostState(isLocked: power.isScreenLocked, keepAwake: power.keepAwakeEnabled, macAddress: power.primaryMACAddress)
    }

    /// Answers a one-shot power request (no stream) with the host's state, then closes once that has flushed.
    private func finishPowerRequest(from source: ControlSession) {
        pendingConnections[ObjectIdentifier(source)] = nil
        power.refreshLockState()
        source.send(hostState)
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            source.close()
        }
    }

    private func handleFirst(_ message: ControlMessage, from source: ControlSession) {
        let id = ObjectIdentifier(source)
        guard let pending = pendingConnections[id] else { return }
        guard pending.authenticated else {
            guard case let .authResponse(clientID, clientName, publicKey, clientEphemeral, signature, proof, code, requestApproval) = message else {
                pendingConnections[id] = nil
                hostLog.warning("Closing unauthenticated connection on unexpected message")
                source.close()
                return
            }
            authenticate(pending, clientID: clientID, clientName: clientName, publicKey: publicKey,
                         clientEphemeral: clientEphemeral, signature: signature, proof: proof, code: code,
                         requestApproval: requestApproval == true)
            return
        }
        switch message {
        case let .hello(_, clientName, _, _, forceTakeOver):
            if session != nil, let currentID = activeClientID, currentID != pending.clientID, forceTakeOver != true {
                hostLog.info("Session busy with \(self.connectedClientName ?? "another device", privacy: .public); asking \(clientName, privacy: .public) before takeover")
                source.send(.sessionBusy(hostName: hostName, activeClientName: connectedClientName ?? "Another device"))
                return
            }
            pendingConnections[id] = nil
            let displacedBy = (session != nil && activeClientID != pending.clientID) ? clientName : nil
            endSession(displacedBy: displacedBy)
            // Set before the pipeline exists so no media frame ever leaves unencrypted.
            mediaServer?.setCipher(pending.mediaCipher)
            session = source
            activeClientID = pending.clientID
            handle(message, from: source)
        case let .requestPreview(maxWidth):
            pendingConnections[id] = nil
            servePreview(maxWidth: maxWidth, requesterClientID: pending.clientID, to: source, closeAfter: true)
        case let .powerAction(action):
            power.perform(action)
            finishPowerRequest(from: source)
        case let .unlockSession(password):
            power.unlockSession(password: password)
            finishPowerRequest(from: source)
        case .requestIDR, .ping:
            break
        default:
            pendingConnections[id] = nil
            hostLog.warning("Closing pending session on unexpected first message")
            source.close()
        }
    }

    // MARK: - Authentication

    private func authenticate(_ pending: PendingConnection, clientID: String, clientName: String, publicKey: Data,
                              clientEphemeral: Data, signature: Data, proof: Data?, code: String?, requestApproval: Bool) {
        let source = pending.session
        let transcript = DeviceIdentity.authTranscript(
            nonce: pending.nonce,
            hostEphemeral: pending.hostEphemeral.publicKey.rawRepresentation,
            clientEphemeral: clientEphemeral
        )
        guard DeviceIdentity.deriveDeviceID(from: publicKey) == clientID,
              DeviceIdentity.verify(signature: signature, for: transcript, publicKeyData: publicKey),
              let clientKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: clientEphemeral),
              let sharedSecret = try? pending.hostEphemeral.sharedSecretFromKeyAgreement(with: clientKey)
        else {
            hostLog.warning("Rejecting client with invalid identity proof")
            reject(pending, reason: "pairing_required")
            return
        }

        let client = TrustedClient(id: clientID, name: clientName, publicKeyData: publicKey)
        if trust.isTrusted(clientID: clientID, publicKey: publicKey) {
            hostLog.info("Trusted client \(clientName, privacy: .public) authenticated")
            completeAuthentication(pending, clientID: clientID, sharedSecret: sharedSecret)
        } else if let proof, DeviceIdentity.verifyAutoTrustProof(proof, token: trust.autoTrustToken, nonce: pending.nonce) {
            trust.trust(client)
            hostLog.info("Auto-trusted iCloud client \(clientName, privacy: .public)")
            completeAuthentication(pending, clientID: clientID, sharedSecret: sharedSecret)
        } else if let code = code?.filter(\.isNumber), !code.isEmpty {
            guard trust.redeemPairingCode(code) else {
                // Stay open so the user can retype the code against the same challenge.
                source.send(.authResult(accepted: false, reason: "invalid_code"))
                return
            }
            trust.trust(client)
            hostLog.info("Paired client \(clientName, privacy: .public) with code")
            completeAuthentication(pending, clientID: clientID, sharedSecret: sharedSecret)
        } else if trust.trustSameTailscaleAccount, let remoteHost = source.remoteHostString {
            let endpoint = source.remoteEndpointString
            let connID = ObjectIdentifier(source)
            Task { [weak self] in
                let sameAccount = await Self.isSameTailscaleAccount(remoteHost: remoteHost, endpoint: endpoint)
                guard let self, self.pendingConnections[connID] === pending, !pending.authenticated else { return }
                if sameAccount {
                    self.trust.trust(client)
                    hostLog.info("Auto-trusted same-account Tailscale client \(clientName, privacy: .public) (\(endpoint ?? remoteHost, privacy: .public))")
                    self.completeAuthentication(pending, clientID: clientID, sharedSecret: sharedSecret)
                } else if requestApproval {
                    self.requestHostApproval(pending, client: client, sharedSecret: sharedSecret)
                } else {
                    self.reject(pending, reason: "pairing_required")
                }
            }
        } else if requestApproval {
            requestHostApproval(pending, client: client, sharedSecret: sharedSecret)
        } else {
            reject(pending, reason: "pairing_required")
        }
    }

    /// Shows the bottom floating Liquid Glass HUD pill on this Mac so the user can tap Trust in 1 click.
    private func requestHostApproval(_ pending: PendingConnection, client: TrustedClient, sharedSecret: SharedSecret) {
        let connID = ObjectIdentifier(pending.session)
        pending.session.send(.authResult(accepted: false, reason: "approval_pending"))
        hostLog.info("Awaiting one-tap host approval for \(client.name, privacy: .public)")
        approvalHUD.show(
            id: connID,
            clientName: client.name,
            onTrust: { [weak self] in
                guard let self, self.pendingConnections[connID] === pending, !pending.authenticated else { return }
                self.trust.trust(client)
                hostLog.info("User approved client \(client.name, privacy: .public) via HUD")
                self.completeAuthentication(pending, clientID: client.id, sharedSecret: sharedSecret)
            },
            onDeny: { [weak self] in
                guard let self, self.pendingConnections[connID] === pending, !pending.authenticated else { return }
                hostLog.info("User denied client \(client.name, privacy: .public) via HUD")
                self.reject(pending, reason: "denied")
            }
        )
    }

    /// Same Tailscale user, seen either through the system Tailscale (a tailnet source IP) or through the embedded
    /// tsnet node, whose forwarded connections arrive from loopback and are vouched for by the node itself.
    private nonisolated static func isSameTailscaleAccount(remoteHost: String, endpoint: String?) async -> Bool {
        if let endpoint, await Task.detached(operation: { EmbeddedTailscale.isTrustedLocalEndpoint(endpoint) }).value {
            return true
        }
        return await TailscaleTrust.isSameAccountPeer(remoteHost)
    }

    private func completeAuthentication(_ pending: PendingConnection, clientID: String, sharedSecret: SharedSecret) {
        let source = pending.session
        let (controlCipher, mediaCipher) = SessionCipher.derivePair(sharedSecret: sharedSecret, nonce: pending.nonce, isHost: true)
        // Decrypt from here on before the client can possibly answer; only the result itself goes out in plaintext.
        source.enableEncryption(tx: nil, rx: controlCipher)
        source.send(.authResult(accepted: true, reason: nil))
        source.enableEncryption(tx: controlCipher, rx: nil)
        pending.authenticated = true
        pending.clientID = clientID
        pending.mediaCipher = mediaCipher
    }

    private func reject(_ pending: PendingConnection, reason: String) {
        pendingConnections[ObjectIdentifier(pending.session)] = nil
        pending.session.send(.authResult(accepted: false, reason: reason))
        Task {
            // close() cancels outright; let the result flush first.
            try? await Task.sleep(for: .seconds(1))
            pending.session.close()
        }
    }

    private func endSession(displacedBy: String? = nil) {
        clipboard.stop()
        power.setStreamingActive(false)
        // Invalidating the display under a live SCStream makes it fail with "no displays to capture".
        let stopping = stopPipeline()
        let oldDisplay = display
        let oldMirror = displayMirror
        let oldSession = session
        display = nil
        displayMirror = nil
        Task {
            await stopping?.value
            oldMirror?.stop()
            oldDisplay?.invalidate()
        }
        mediaServer?.closeClient()
        input = nil
        session = nil
        activeClientID = nil
        connectedClientName = nil
        if let oldSession {
            if let displacedBy {
                oldSession.send(.bye(reason: "Taken over by \(displacedBy)"))
                Task {
                    try? await Task.sleep(for: .milliseconds(250))
                    oldSession.close()
                }
            } else {
                oldSession.close()
            }
        }
    }

    // MARK: - Preview

    private static let previewDefaultWidth = 640

    private func servePreview(maxWidth: Int, requesterClientID: String?, to source: ControlSession, closeAfter: Bool) {
        let maxWidth = min(max(maxWidth, 64), 3840)
        let cached = pipeline?.latestPixelBuffer
        let activeName: String? = (session != nil && activeClientID != requesterClientID) ? connectedClientName : nil
        Task { [hostName] in
            let thumbnail: PreviewCapture.Thumbnail?
            if let cached {
                thumbnail = PreviewCapture.thumbnail(of: cached, maxWidth: maxWidth)
            } else {
                do {
                    thumbnail = try await PreviewCapture.captureScreen(maxWidth: maxWidth)
                } catch {
                    hostLog.error("Preview capture failed: \(error.localizedDescription, privacy: .public)")
                    thumbnail = nil
                }
            }
            if let thumbnail {
                source.send(.previewFrame(
                    hostName: hostName,
                    width: thumbnail.width,
                    height: thumbnail.height,
                    jpegData: thumbnail.jpeg,
                    activeClientName: activeName
                ))
            }
            guard closeAfter else { return }
            // close() cancels the connection outright; give the frame time to flush unless the client hangs up first.
            try? await Task.sleep(for: .seconds(2))
            source.close()
        }
    }

    // MARK: - Display & Stream

    private func reconfigure(_ step: @escaping @MainActor (HostServer) async -> Void) {
        let previous = reconfiguration
        reconfiguration = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await step(self)
        }
    }

    private func beginStreaming(spec: DisplaySpec, clientHost: String, mediaPort: UInt16, for source: ControlSession) async {
        guard source === session else { return }
        await stopPipeline()?.value
        displayMirror?.stop()
        displayMirror = nil
        display?.invalidate()
        display = nil
        guard source === session else { return }

        let physicalDisplays = DisplayMirror.onlinePhysicalDisplays()

        let handle: NSVirtualDisplayHandle
        do {
            handle = try NSVirtualDisplayHandle.create(
                withName: "Neosei",
                pixelWidth: UInt(spec.pixelWidth),
                pixelHeight: UInt(spec.pixelHeight),
                refreshRate: Double(spec.refreshRate),
                hiDPI: spec.scale >= 2.0
            )
        } catch {
            hostLog.error("Virtual display creation failed: \(error.localizedDescription, privacy: .public)")
            source.send(.bye(reason: "Display unavailable"))
            endSession()
            return
        }
        display = handle

        let mirror = DisplayMirror()
        displayMirror = mirror
        await mirror.activate(
            masterDisplayID: handle.displayID,
            physicalDisplayIDs: physicalDisplays,
            pixelWidth: Int(handle.pixelWidth),
            pixelHeight: Int(handle.pixelHeight),
            hiDPI: spec.scale >= 2.0
        )
        guard source === session, display === handle else {
            mirror.stop()
            return
        }
        input = InputInjector(displayID: handle.displayID)

        // Wake the display / dismiss any password-free idle screen saver before reporting initial lock state.
        _ = await power.wakeAndRefreshLockState()
        guard source === session, display === handle else { return }

        let active = DisplaySpec(
            pixelWidth: Int(handle.pixelWidth),
            pixelHeight: Int(handle.pixelHeight),
            scale: spec.scale,
            refreshRate: spec.refreshRate,
            codec: .hevc
        )
        let tsHosts = currentTailscaleHosts()
        source.send(.welcome(
            protocolVersion: NeoseiProtocol.version,
            hostName: hostName,
            activeDisplay: active,
            mediaUDPPort: NeoseiProtocol.defaultMediaPort,
            tailscaleHosts: tsHosts.isEmpty ? nil : tsHosts,
            macAddress: power.primaryMACAddress
        ))
        source.send(hostState)
        hostLog.info("Streaming \(active.pixelWidth)x\(active.pixelHeight)@\(active.refreshRate)Hz (media port \(NeoseiProtocol.defaultMediaPort))")
        await startPipeline()
    }

    private func resize(to spec: DisplaySpec) async {
        guard let handle = display else { return }
        await stopPipeline()?.value
        guard display === handle else { return }
        guard handle.applyPixelWidth(UInt(spec.pixelWidth), pixelHeight: UInt(spec.pixelHeight),
                                     refreshRate: Double(spec.refreshRate), hiDPI: spec.scale >= 2.0) else {
            hostLog.error("Virtual display resize to \(spec.pixelWidth)x\(spec.pixelHeight) failed")
            session?.send(.bye(reason: "Resize failed"))
            endSession()
            return
        }
        await displayMirror?.ensureMirrored(
            pixelWidth: Int(handle.pixelWidth),
            pixelHeight: Int(handle.pixelHeight),
            hiDPI: spec.scale >= 2.0
        )
        guard display === handle else { return }
        input?.updateDisplay()
        await startPipeline()
    }

    private func startPipeline() async {
        guard let handle = display, let mediaServer else { return }
        let pipeline: StreamPipeline
        do {
            pipeline = try StreamPipeline(
                displayID: handle.displayID,
                width: Int(handle.pixelWidth),
                height: Int(handle.pixelHeight),
                refreshRate: Int(handle.refreshRate),
                sender: mediaServer
            )
        } catch {
            hostLog.error("Encoder setup failed: \(error.localizedDescription, privacy: .public)")
            endSession()
            return
        }
        self.pipeline = pipeline
        let capturedDisplayID: CGDirectDisplayID
        do {
            capturedDisplayID = try await pipeline.start()
        } catch {
            hostLog.error("Capture start failed: \(error.localizedDescription, privacy: .public)")
            if self.pipeline === pipeline {
                let reason = CGPreflightScreenCaptureAccess() ? "Capture failed" : "Screen Recording required"
                session?.send(.bye(reason: reason))
                try? await Task.sleep(for: .milliseconds(100))
                endSession()
            }
            return
        }
        guard self.pipeline === pipeline else { return }
        input?.updateDisplay(capturedDisplayID)
        isStreaming = true
        power.setStreamingActive(true)
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let stats = self.pipeline?.drainStats() else { return }
                self.currentFPS = stats.frames
                self.currentMbps = Double(stats.bytes) * 8 / 1_000_000
            }
        }
    }

    @discardableResult
    private func stopPipeline() -> Task<Void, Never>? {
        statsTask?.cancel()
        statsTask = nil
        let stopping = pipeline.map { pipeline in Task { await pipeline.stop() } }
        pipeline = nil
        isStreaming = false
        currentFPS = 0
        currentMbps = 0
        return stopping
    }
}

/// Per-connection handshake state, from the challenge until the client streams or gets its preview.
@MainActor
private final class PendingConnection {
    let session: ControlSession
    let nonce = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
    let hostEphemeral = Curve25519.KeyAgreement.PrivateKey()
    var authenticated = false
    var clientID: String?
    var mediaCipher: SessionCipher?

    init(session: ControlSession) {
        self.session = session
    }
}
