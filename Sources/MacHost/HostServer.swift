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
    /// The client streaming now, and since when.
    private(set) var connectedClientID: String?
    private(set) var connectedSince: Date?
    private(set) var isStreaming = false
    private(set) var currentFPS = 0
    private(set) var currentMbps = 0.0

    let trust = TrustStore()
    let power = PowerManager()
    let curtain = CurtainController()
    let updates = UpdateChecker()

    @ObservationIgnored private let clipboard = ClipboardSync()
    @ObservationIgnored private let microphone = VirtualMicrophone()
    private(set) var microphoneReady = false
    @ObservationIgnored private let hostName = Host.current().localizedName ?? "Mac"
    @ObservationIgnored private var server: ControlServer?
    @ObservationIgnored private var mediaServer: MediaStreamServer?
    @ObservationIgnored private var session: ControlSession?
    @ObservationIgnored private var activeClientID: String?
    /// Connections not yet authenticated, or authenticated but not yet asking to stream (`hello`) or for a preview.
    @ObservationIgnored private var pendingConnections: [ObjectIdentifier: PendingConnection] = [:]
    @ObservationIgnored private lazy var approvalHUD = TrustApprovalHUD()
    @ObservationIgnored private let deviceNotifier = DeviceNotifier()
    @ObservationIgnored private var display: NSVirtualDisplayHandle?
    @ObservationIgnored private var displayMirror: DisplayMirror?
    @ObservationIgnored private var pipeline: StreamPipeline?
    @ObservationIgnored private var input: InputInjector?
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private let pathWatcher = NetworkPathWatcher()
    @ObservationIgnored private var lastPublishedTXTKey = ""
    /// Display/pipeline reconfiguration awaits across suspension points; chaining keeps hello → resize → resize ordered.
    @ObservationIgnored private var reconfiguration: Task<Void, Never>?
    @ObservationIgnored private var resizeGeneration = 0
    /// The client's choice outlives a pipeline, which is rebuilt on every resize.
    @ObservationIgnored private var cursorVisible = true
    @ObservationIgnored private var requestedQuality: StreamQuality = .standard
    @ObservationIgnored private var activeScale = 2.0
    /// Cleared if hardware 4:4:4 fails at runtime so the session stays on 4:2:0 without looping.
    @ObservationIgnored private var allowChroma444 = true
    @ObservationIgnored private var selfCheck: Task<Void, Never>?
    @ObservationIgnored private var captureRestarts: [ContinuousClock.Instant] = []
    @ObservationIgnored private var irohEndpointID: String? = IrohTunnel.isEnabled ? IrohTunnel.localEndpointID : nil
    @ObservationIgnored private var irohRelayURL: String? = IrohTunnel.isEnabled ? IrohTunnel.shared.homeRelayURL : nil
    @ObservationIgnored private var isRelayedSession = false
    @ObservationIgnored private var irohPathWatch: IrohPathWatch?
    @ObservationIgnored private var watchedIrohEndpoint: String?
    @ObservationIgnored private var irohEnabledObserver: NSObjectProtocol?

    init() {
        deviceNotifier.onRemove = { [weak self] clientID in self?.revoke(clientID: clientID) }
        if EmbeddedTailscale.shared.isEnabled { startEmbeddedTailscale() }
        refreshMicrophone()
        power.onStateChanged = { [weak self] in
            guard let self else { return }
            self.session?.send(self.hostState)
        }
        curtain.onStateChanged = { [weak self] in
            guard let self else { return }
            self.session?.send(self.hostState)
        }
        curtain.onLocalEscape = { [weak self] in
            guard let self else { return }
            self.reconfigure { server in
                _ = await server.pipeline?.setExcludedWindowIDs([])
            }
        }
        curtain.onNeedsShieldActivation = { [weak self] in
            self?.engageCurtainIfStreaming()
        }
        curtain.onExcludeWindowIDs = { [weak self] ids in
            await self?.pipeline?.setExcludedWindowIDs(ids) ?? true
        }
        irohEnabledObserver = NotificationCenter.default.addObserver(
            forName: IrohTunnel.enabledDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleIrohEnabledChanged() }
        }
        // The mirror is configured for the login session, so it outlives the app: quitting mid-stream has to
        // undo it here or the Mac's own display keeps the client's resolution.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.curtain.hideAllImmediately()
                self.input?.releaseAll()
                self.microphone.endSession()
                self.displayMirror?.stop()
                self.display?.invalidate()
                IrohTunnel.shared.closeBlocking()
            }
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
                                self?.updateSessionPath()
                                self?.pipeline?.requestKeyframe()
                            }
                        }
                    },
                    onFrameDropped: { [weak self] in
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.pipeline?.notifyCongestion() } }
                    },
                    onKeyframeNeeded: { [weak self] in
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.pipeline?.recoverFromDrop() } }
                    }
                )
                let lanIPv4 = Self.primaryLANIPv4()
                let tsHosts = currentTailscaleHosts()
                let macAddress = power.primaryMACAddress
                lastPublishedTXTKey = txtKey(lanIPv4: lanIPv4, tailscaleHosts: tsHosts, macAddress: macAddress)
                try server.start(
                    port: NeoseiProtocol.defaultControlPort,
                    serviceName: hostName,
                    hostID: trust.identity.deviceID,
                    lanIPv4: lanIPv4,
                    tailscaleHosts: tsHosts,
                    macAddress: macAddress,
                    irohEndpointID: irohEndpointID,
                    irohRelayURL: irohRelayURL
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
            publishCurrentCloudMac(lanIPv4: Self.primaryLANIPv4(), tailscaleHosts: currentTailscaleHosts(), macAddress: power.primaryMACAddress)
            startBonjourTXTMonitor()
            startSelfCheck()
            if IrohTunnel.isEnabled { startIroh() }
        } else {
            stopBonjourTXTMonitor()
            IrohTunnel.shared.onHomeRelayChanged = nil
            IrohTunnel.shared.serve(ports: [])
            selfCheck?.cancel()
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

    /// Lets devices on this Apple ID (and cross-Apple-ID devices that learned our endpoint) dial this Mac over iroh.
    private func startIroh() {
        guard IrohTunnel.isEnabled else { return }
        IrohTunnel.shared.serve(ports: [NeoseiProtocol.defaultControlPort, NeoseiProtocol.defaultMediaPort])
        IrohTunnel.shared.onHomeRelayChanged = { [weak self] relayURL in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.isHosting, IrohTunnel.isEnabled else { return }
                    self.irohRelayURL = relayURL
                    self.publishCurrentIrohMac()
                    self.refreshBonjourTXTIfChanged()
                }
            }
        }
        Task.detached { [weak self] in
            do {
                let endpointID = try await IrohTunnel.shared.start()
                let relayURL = IrohTunnel.shared.homeRelayURL
                await MainActor.run {
                    guard let self, self.isHosting, IrohTunnel.isEnabled else { return }
                    self.irohEndpointID = endpointID
                    self.irohRelayURL = relayURL
                    self.publishCurrentIrohMac()
                    self.refreshBonjourTXTIfChanged()
                }
            } catch {
                hostLog.error("iroh failed to start: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func handleIrohEnabledChanged() {
        if IrohTunnel.isEnabled {
            irohEndpointID = IrohTunnel.localEndpointID
            irohRelayURL = IrohTunnel.shared.homeRelayURL
            if isHosting {
                startIroh()
                refreshBonjourTXTIfChanged()
            }
        } else {
            IrohTunnel.shared.onHomeRelayChanged = nil
            IrohTunnel.shared.serve(ports: [])
            irohEndpointID = nil
            irohRelayURL = nil
            refreshBonjourTXTIfChanged()
        }
    }

    private func publishCurrentIrohMac() {
        guard let endpointID = irohEndpointID, !endpointID.isEmpty else { return }
        let mac = DeviceIdentity.IrohMac(
            hostID: trust.identity.deviceID,
            endpointID: endpointID,
            name: hostName,
            relayURL: irohRelayURL,
            directAddresses: IrohTunnel.shared.localDirectAddresses
        )
        Task.detached {
            DeviceIdentity.publishIrohMac(mac)
        }
    }

    /// Publishes relay-free reachability (LAN IPv4, Tailscale IPs, WoL MAC) to iCloud Keychain so same-Apple-ID
    /// devices auto-discover this Mac over LAN or Tailscale even when Relay (iroh) is turned off.
    private func publishCurrentCloudMac(lanIPv4: String?, tailscaleHosts: [String], macAddress: String?) {
        let mac = DeviceIdentity.CloudMac(
            hostID: trust.identity.deviceID,
            name: hostName,
            lanIPv4: lanIPv4,
            tailscaleHosts: tailscaleHosts,
            macAddress: macAddress
        )
        Task.detached {
            DeviceIdentity.publishCloudMac(mac)
        }
    }

    /// When macOS runs out of memory the listeners can stop accepting without ever failing, leaving this Mac
    /// advertised but unreachable. Only a connection of our own shows it. It goes to the control port alone: one to
    /// the media port would push out a client that is just connecting.
    private func startSelfCheck() {
        selfCheck = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(failures == 0 ? 30 : 10), tolerance: .seconds(3))
                // Waits for a live session to end.
                guard self?.session == nil else {
                    failures = 0
                    continue
                }
                let isAnswering = await ControlClient.isHostAnswering(timeout: .seconds(10))
                guard let self, !Task.isCancelled else { return }
                if isAnswering || session != nil {
                    failures = 0
                    continue
                }
                failures += 1
                hostLog.error("Host isn't answering its own connection (\(failures, privacy: .public) in a row)")
                guard failures.isMultiple(of: 2) else { continue }
                if failures >= 4, relaunchIfUnused() { continue }
                server?.restart()
                mediaServer?.restart()
            }
        }
    }

    /// For when new listeners didn't help. At most hourly, so a cause that outlives the app can't have it
    /// relaunching forever.
    private func relaunchIfUnused() -> Bool {
        let key = "lastSelfRelaunch"
        let last = UserDefaults.standard.object(forKey: key) as? Date ?? .distantPast
        guard isUnused, abs(last.timeIntervalSinceNow) > 3600 else { return false }
        UserDefaults.standard.set(Date.now, forKey: key)
        hostLog.error("New listeners aren't answering either; relaunching")
        NSApplication.shared.relaunch(activates: false) { [weak self] in self?.isUnused ?? true }
        return true
    }

    /// Nobody is on this Mac or waiting to be let in, and it isn't showing another one.
    private var isUnused: Bool {
        session == nil && pendingConnections.isEmpty && !ClientSession.isViewing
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

    private func txtKey(lanIPv4: String?, tailscaleHosts: [String], macAddress: String?) -> String {
        "\(lanIPv4 ?? "")|\(tailscaleHosts.joined(separator: ","))|\(macAddress ?? "")|\(irohEndpointID ?? "")|\(irohRelayURL ?? "")"
    }

    private func refreshBonjourTXTIfChanged() {
        guard let server else { return }
        let lanIPv4 = Self.primaryLANIPv4()
        let tsHosts = currentTailscaleHosts()
        let macAddress = power.primaryMACAddress
        let key = txtKey(lanIPv4: lanIPv4, tailscaleHosts: tsHosts, macAddress: macAddress)
        guard key != lastPublishedTXTKey else { return }
        lastPublishedTXTKey = key
        server.updateBonjourTXT(
            serviceName: hostName,
            hostID: trust.identity.deviceID,
            lanIPv4: lanIPv4,
            tailscaleHosts: tsHosts,
            macAddress: macAddress,
            irohEndpointID: irohEndpointID,
            irohRelayURL: irohRelayURL
        )
        publishCurrentCloudMac(lanIPv4: lanIPv4, tailscaleHosts: tsHosts, macAddress: macAddress)
        hostLog.info("Updated Bonjour TXT ip4=\(lanIPv4 ?? "-", privacy: .public) ts=\(tsHosts.joined(separator: ","), privacy: .public) irohRelay=\(self.irohRelayURL ?? "-", privacy: .public)")
    }

    /// Live Tailscale IPv4 addresses for this Mac (system Tailscale `utun` IP first so OS WireGuard takes
    /// precedence over Clash TUN, followed by the built-in `tsnet` IP for iOS/Clash-only clients).
    private func currentTailscaleHosts() -> [String] {
        var result = EmbeddedTailscale.systemTailscaleIPv4s()
        if let embedded = EmbeddedTailscale.shared.selfIP, !embedded.isEmpty, !result.contains(embedded) {
            result.append(embedded)
        }
        return result
    }

    private static func numericHost(_ addr: UnsafePointer<sockaddr>) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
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
                if name.hasPrefix("en"), let ip = Self.numericHost(addr),
                   !ip.hasPrefix("169.254."), !EmbeddedTailscale.isTailscaleAddress(ip) {
                    candidates.append((name, ip))
                }
            }
            ptr = current.pointee.ifa_next
        }
        return candidates.min { $0.iface.compare($1.iface, options: .numeric) == .orderedAscending }?.ip
    }

    // MARK: - Session

    /// Ends the current session from this Mac. The device stays trusted and may connect again.
    func disconnect() {
        endSession(reason: "Disconnected on the Mac")
    }

    func revoke(clientID: String) {
        trust.revoke(clientID: clientID)
        for (id, pending) in pendingConnections where pending.clientID == clientID {
            pendingConnections[id] = nil
            pending.session.close()
        }
        if activeClientID == clientID { endSession(reason: "Removed on the Mac") }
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
        // Weak, so a connection that closes meanwhile isn't kept alive for the rest of the timeout.
        Task { [weak self, weak pending, weak newSession] in
            try? await Task.sleep(for: Self.authTimeout)
            guard let self, let pending, self.pendingConnections[id] === pending, !pending.authenticated else { return }
            self.pendingConnections[id] = nil
            newSession?.close()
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
        case let .hello(version, clientName, spec, _, _):
            guard version == NeoseiProtocol.version else {
                endSession(reason: "Unsupported protocol")
                return
            }
            connectedClientName = clientName
            if connectedClientID != activeClientID || connectedSince == nil {
                connectedClientID = activeClientID
                connectedSince = Date()
            }
            if let activeClientID { trust.recordConnection(clientID: activeClientID) }
            clipboard.start { [weak self] text in self?.session?.send(.clipboard(text: text)) }
            reconfigure { await $0.beginStreaming(spec: spec.sanitized, for: source) }
        case let .displayResize(spec):
            // Of a burst (rotating back and forth), only the newest is worth rebuilding the display for.
            resizeGeneration &+= 1
            let generation = resizeGeneration
            reconfigure { server in
                guard source === server.session, generation == server.resizeGeneration else { return }
                await server.resize(to: spec.sanitized)
            }
        case let .input(event):
            input?.inject(event)
            if power.isScreenLocked {
                // If macOS dismissed an idle screen saver or unlocked without delivering a notification, sync promptly.
                power.reconcileLockStateAfterInput()
            }
        case let .clipboard(text):
            clipboard.applyRemote(text)
        case let .powerAction(action):
            power.perform(action)
        case let .unlockSession(password):
            power.unlockSession(password: password)
        case let .microphone(pcm):
            microphone.receive(pcm)
        case .installMicrophone:
            installMicrophone()
        case let .setVoiceKey(key):
            setVoiceKey(key)
        case let .setCurtainMode(enabled):
            setCurtainMode(enabled)
        case let .setCursorVisible(visible):
            cursorVisible = visible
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
        .hostState(
            isLocked: power.isScreenLocked,
            keepAwake: power.keepAwakeEnabled,
            macAddress: power.primaryMACAddress,
            microphoneReady: microphoneReady,
            voiceKey: microphone.voiceKey.setting,
            curtainMode: curtain.wireState
        )
    }

    // MARK: - Curtain Mode

    func setCurtainMode(_ enabled: Bool) {
        let transition = curtain.setEnabled(enabled)
        if transition.shouldActivateShield {
            engageCurtainIfStreaming()
        } else if transition.shouldDeactivateShield {
            reconfigure { server in
                _ = await server.pipeline?.setExcludedWindowIDs([])
            }
        }
    }

    /// Handles a remote client's one-shot Curtain toggle from its preview card (even before streaming begins),
    /// blacking out the Mac's real physical display immediately while keeping previews & streams visible.
    func setCurtainModeFromRemoteCard(_ enabled: Bool) {
        let transition = curtain.setRemoteRequested(enabled)
        if transition.shouldActivateShield {
            if session != nil {
                engageCurtainIfStreaming()
            } else {
                _ = curtain.activateBeforeStreamStart()
            }
        } else if transition.shouldDeactivateShield {
            reconfigure { server in
                _ = await server.pipeline?.setExcludedWindowIDs([])
            }
        }
    }

    /// Zero-flicker mid-stream activation: create invisible panels, exclude them in ScreenCaptureKit first,
    /// and only then reveal the black shield on the physical display(s).
    private func engageCurtainIfStreaming() {
        reconfigure { server in
            guard server.session != nil, server.curtain.isShieldActive else { return }
            let ids = server.curtain.prepareHiddenPanelsForExclusion()
            guard !ids.isEmpty else { return }
            let excluded = await server.pipeline?.setExcludedWindowIDs(ids) ?? true
            guard server.session != nil, server.curtain.isShieldActive else {
                server.curtain.hideAllImmediately()
                return
            }
            if excluded {
                server.curtain.revealPreparedPanels(animated: true)
            } else {
                hostLog.error("Skipping curtain reveal because ScreenCaptureKit could not exclude curtain window(s)")
                server.curtain.setEnabled(false)
            }
        }
    }

    // MARK: - Microphone

    func refreshMicrophone() {
        microphoneReady = microphone.isReady
    }

    /// The key this Mac presses for its own voice app while a client's microphone is on.
    var voiceKey: VoiceKey { microphone.voiceKey.setting }

    func setVoiceKey(_ key: VoiceKey) {
        microphone.voiceKey.set(key)
        session?.send(hostState)
    }

    func installMicrophone() {
        Task {
            await microphone.install()
            refreshMicrophone()
            session?.send(hostState)
        }
    }

    /// Answers a one-shot power request (no stream) with the host's state, then closes once that has flushed.
    private func finishPowerRequest(from source: ControlSession) {
        pendingConnections[ObjectIdentifier(source)] = nil
        power.refreshLockState()
        source.close(afterSending: hostState)
    }

    private func handleFirst(_ message: ControlMessage, from source: ControlSession) {
        let id = ObjectIdentifier(source)
        guard let pending = pendingConnections[id] else { return }
        guard pending.authenticated else {
            guard case let .authResponse(clientID, clientName, publicKey, clientEphemeral, signature, proof, code, requestApproval, platform) = message else {
                pendingConnections[id] = nil
                hostLog.warning("Closing unauthenticated connection on unexpected message")
                source.close()
                return
            }
            pending.platform = platform.flatMap(ClientPlatform.init(rawValue:))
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
            if session != nil {
                let displaced = activeClientID != pending.clientID
                // A bare EOF makes the old window reconnect and take the stream straight back.
                // An empty v1 bye closes a replaced session without showing an error.
                endSession(reason: displaced ? "Taken over by \(clientName)" : "")
            } else {
                mediaServer?.closeClient()
            }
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
        case let .setCurtainMode(enabled):
            setCurtainModeFromRemoteCard(enabled)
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

        let client = TrustedClient(id: clientID, name: clientName, publicKeyData: publicKey, platform: pending.platform)
        if trust.isTrusted(clientID: clientID, publicKey: publicKey) {
            hostLog.info("Trusted client \(clientName, privacy: .public) authenticated")
            completeAuthentication(pending, clientID: clientID, sharedSecret: sharedSecret)
        } else if !trust.wasRemoved(clientID: clientID), let proof, DeviceIdentity.verifyAutoTrustProof(proof, token: trust.autoTrustToken, nonce: pending.nonce) {
            trust.trust(client, via: .appleID)
            deviceNotifier.announce(client)
            hostLog.info("Auto-trusted iCloud client \(clientName, privacy: .public)")
            completeAuthentication(pending, clientID: clientID, sharedSecret: sharedSecret)
        } else if let code = code?.filter(\.isNumber), !code.isEmpty {
            guard trust.redeemPairingCode(code) else {
                // Stay open so the user can retype the code against the same challenge.
                source.send(.authResult(accepted: false, reason: "invalid_code"))
                return
            }
            trust.trust(client, via: .pairingCode)
            deviceNotifier.announce(client)
            hostLog.info("Paired client \(clientName, privacy: .public) with code")
            completeAuthentication(pending, clientID: clientID, sharedSecret: sharedSecret)
        } else if trust.trustSameTailscaleAccount, !trust.wasRemoved(clientID: clientID), let remoteHost = source.remoteHostString {
            let endpoint = source.remoteEndpointString
            let connID = ObjectIdentifier(source)
            Task { [weak self] in
                let sameAccount = await Self.isSameTailscaleAccount(remoteHost: remoteHost, endpoint: endpoint)
                guard let self, self.pendingConnections[connID] === pending, !pending.authenticated else { return }
                if sameAccount, !self.trust.wasRemoved(clientID: clientID) {
                    self.trust.trust(client, via: .tailscale)
                    self.deviceNotifier.announce(client)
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
                self.trust.trust(client, via: .approvedOnMac)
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
        trust.notePlatform(pending.platform, of: clientID)
        pending.mediaCipher = mediaCipher
    }

    private func reject(_ pending: PendingConnection, reason: String) {
        pendingConnections[ObjectIdentifier(pending.session)] = nil
        pending.session.close(afterSending: .authResult(accepted: false, reason: reason))
    }

    /// - Parameter reason: told to the client in a `bye` before its connection closes; nil just closes it.
    private func endSession(reason: String? = nil) {
        curtain.setStreaming(false)
        irohPathWatch?.cancel()
        irohPathWatch = nil
        watchedIrohEndpoint = nil
        isRelayedSession = false
        clipboard.stop()
        microphone.endSession()
        power.setStreamingActive(false)
        input?.releaseAll()
        input = nil
        cursorVisible = true
        requestedQuality = .standard
        activeScale = 2.0
        allowChroma444 = true
        captureRestarts = []
        let stopping = stopPipeline()
        let oldDisplay = display
        let oldMirror = displayMirror
        display = nil
        displayMirror = nil
        if stopping != nil || oldDisplay != nil || oldMirror != nil {
            // Chained, so it runs after any display work still in flight and before the next session builds its
            // display. Run loose, it raced a reconnect or takeover: the new session saved the still-mirrored
            // modes as the ones to restore, then had its own mirror undone by this teardown.
            reconfigure { _ in
                // Invalidating the display under a live SCStream makes it fail with "no displays to capture".
                await stopping?.value
                oldMirror?.stop()
                oldDisplay?.invalidate()
            }
        }
        mediaServer?.closeClient()
        let oldSession = session
        session = nil
        activeClientID = nil
        connectedClientName = nil
        connectedClientID = nil
        connectedSince = nil
        if let reason {
            oldSession?.close(afterSending: .bye(reason: reason))
        } else {
            oldSession?.close()
        }
    }

    // MARK: - Preview

    private static let previewDefaultWidth = 640
    /// Wider JPEGs approach the control channel's frame limit.
    private static let previewMaxWidth = 1920

    private func servePreview(maxWidth: Int, requesterClientID: String?, to source: ControlSession, closeAfter: Bool) {
        let maxWidth = min(max(maxWidth, 64), Self.previewMaxWidth)
        curtain.refreshPhysicalDisplays()
        let cached = pipeline?.latestPixelBuffer
        let excludedWindowIDs = curtain.excludedWindowIDs
        let curtainState = curtain.wireState
        let activeName: String? = (session != nil && activeClientID != requesterClientID) ? connectedClientName : nil
        Task { [hostName] in
            let thumbnail: PreviewCapture.Thumbnail?
            if let cached {
                thumbnail = PreviewCapture.thumbnail(of: cached, maxWidth: maxWidth)
            } else {
                do {
                    thumbnail = try await PreviewCapture.captureScreen(maxWidth: maxWidth, excludingWindowIDs: excludedWindowIDs)
                } catch {
                    hostLog.error("Preview capture failed: \(error.localizedDescription, privacy: .public)")
                    thumbnail = nil
                }
            }
            guard let thumbnail else {
                if closeAfter { source.close() }
                return
            }
            let frame = ControlMessage.previewFrame(
                hostName: hostName,
                width: thumbnail.width,
                height: thumbnail.height,
                jpegData: thumbnail.jpeg,
                activeClientName: activeName,
                curtainMode: curtainState
            )
            if closeAfter {
                source.close(afterSending: frame)
            } else {
                source.send(frame)
            }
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

    private func beginStreaming(spec: DisplaySpec, for source: ControlSession) async {
        guard source === session else { return }
        await power.wakeDisplayAndWait()
        guard source === session else { return }

        curtain.setStreaming(true)
        if curtain.isShieldActive {
            _ = curtain.activateBeforeStreamStart()
        }

        guard let handle = await replaceDisplay(with: spec, for: source) else { return }
        curtain.syncPanelFrames()

        // End any password-free idle screen saver before reporting initial lock state.
        _ = await power.wakeAndRefreshLockState()
        guard source === session, display === handle else { return }

        requestedQuality = spec.effectiveQuality
        activeScale = spec.scale
        allowChroma444 = true

        let active = DisplaySpec(
            pixelWidth: Int(handle.pixelWidth),
            pixelHeight: Int(handle.pixelHeight),
            scale: spec.scale,
            refreshRate: spec.refreshRate,
            codec: .hevc,
            quality: requestedQuality == .standard ? nil : requestedQuality
        )
        let tsHosts = currentTailscaleHosts()
        let currentRelay = irohRelayURL ?? IrohTunnel.shared.homeRelayURL
        source.send(.welcome(
            protocolVersion: NeoseiProtocol.version,
            hostName: hostName,
            activeDisplay: active,
            mediaUDPPort: NeoseiProtocol.defaultMediaPort,
            tailscaleHosts: tsHosts.isEmpty ? nil : tsHosts,
            macAddress: power.primaryMACAddress,
            irohEndpointID: irohEndpointID,
            irohRelayURL: currentRelay
        ))
        refreshMicrophone()
        source.send(hostState)
        updateSessionPath()
        hostLog.info("Streaming \(active.pixelWidth)x\(active.pixelHeight)@\(active.refreshRate)Hz \(self.requestedQuality.rawValue, privacy: .public) (media port \(NeoseiProtocol.defaultMediaPort))")
        await startPipeline(notifyOnFallbackOnly: true)
    }

    /// Replaces the virtual display with one built for `spec`, mirroring the physical displays onto it. Nil when
    /// the session ended meanwhile, or when no display could be created, which ends the session.
    private func replaceDisplay(with spec: DisplaySpec, for source: ControlSession) async -> NSVirtualDisplayHandle? {
        await stopPipeline()?.value
        input?.releaseAll()
        input = nil
        displayMirror?.stop()
        displayMirror = nil
        display?.invalidate()
        display = nil
        guard source === session else { return nil }

        let physicalDisplays = DisplayMirror.onlinePhysicalDisplays()

        let handle: NSVirtualDisplayHandle
        do {
            let size = Self.usablePixelSize(for: spec)
            handle = try NSVirtualDisplayHandle.create(
                withName: "Neosei",
                pixelWidth: UInt(size.width),
                pixelHeight: UInt(size.height),
                refreshRate: Double(spec.refreshRate),
                hiDPI: spec.scale >= 2.0
            )
        } catch {
            hostLog.error("Virtual display creation failed: \(error.localizedDescription, privacy: .public)")
            endSession(reason: "Display unavailable")
            return nil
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
            return nil
        }
        input = InputInjector(displayID: handle.displayID)
        return handle
    }

    /// macOS has no use for a desktop under 800×600 points: it lists the mode, refuses it, and falls back to the
    /// largest one at 1x. A phone held upright asks for less, so grow the request, in proportion, to the minimum.
    private static func usablePixelSize(for spec: DisplaySpec) -> (width: Int, height: Int) {
        let pixelsPerPoint = spec.scale >= 2.0 ? 2.0 : 1.0
        let grow = max(800 * pixelsPerPoint / Double(spec.pixelWidth), 600 * pixelsPerPoint / Double(spec.pixelHeight), 1)
        func even(_ value: Double) -> Int { Int((value / 2).rounded(.up)) * 2 }
        let size = (width: even(Double(spec.pixelWidth) * grow), height: even(Double(spec.pixelHeight) * grow))
        // A sliver of a window would grow past what the encoder takes: leave that one as it was asked for.
        guard DisplaySpec.pixelRange.contains(size.width), DisplaySpec.pixelRange.contains(size.height) else {
            return (spec.pixelWidth, spec.pixelHeight)
        }
        return size
    }

    private func resize(to spec: DisplaySpec) async {
        guard let handle = display, let source = session else { return }
        let hiDPI = spec.scale >= 2.0
        let size = Self.usablePixelSize(for: spec)
        let displayChanged = size.width != Int(handle.pixelWidth) || size.height != Int(handle.pixelHeight)
            || Double(spec.refreshRate) != handle.refreshRate || hiDPI != handle.hiDPI
        let qualityChanged = spec.effectiveQuality != requestedQuality
        // A client that was given a larger desktop than it asked for asks again: there is nothing to change.
        guard displayChanged || qualityChanged else { return }
        requestedQuality = spec.effectiveQuality
        activeScale = spec.scale
        await stopPipeline()?.value
        guard display === handle else { return }
        if displayChanged {
            if handle.applyPixelWidth(UInt(size.width), pixelHeight: UInt(size.height),
                                      refreshRate: Double(spec.refreshRate), hiDPI: hiDPI) {
                await displayMirror?.ensureMirrored(
                    pixelWidth: Int(handle.pixelWidth),
                    pixelHeight: Int(handle.pixelHeight),
                    hiDPI: hiDPI
                )
                guard display === handle else { return }
                curtain.syncPanelFrames()
                input?.updateDisplay()
            } else {
                // A display can't grow past the headroom it was created with; a new one can.
                hostLog.info("Virtual display can't resize in place to \(spec.pixelWidth)x\(spec.pixelHeight); rebuilding it")
                guard await replaceDisplay(with: spec, for: source) != nil else { return }
                curtain.syncPanelFrames()
            }
        }
        await startPipeline(notifyClient: true)
    }

    private func startPipeline(notifyClient: Bool = false, notifyOnFallbackOnly: Bool = false) async {
        guard let handle = display, let mediaServer else { return }
        let targetQuality = allowChroma444 ? requestedQuality : requestedQuality.fallbackWithoutChroma444
        let pipeline: StreamPipeline
        do {
            pipeline = try StreamPipeline(
                displayID: handle.displayID,
                width: Int(handle.pixelWidth),
                height: Int(handle.pixelHeight),
                refreshRate: Int(handle.refreshRate),
                quality: targetQuality,
                showsCursor: cursorVisible,
                isRelayed: isRelayedSession,
                excludedWindowIDs: curtain.excludedWindowIDs,
                sender: mediaServer
            )
        } catch {
            hostLog.error("Encoder setup failed: \(error.localizedDescription, privacy: .public)")
            endSession(reason: "Capture failed")
            return
        }
        pipeline.setInterruptionHandler { [weak self, weak pipeline] in
            guard let self, let pipeline else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.restartPipeline(after: pipeline) } }
        }
        pipeline.setChromaFallbackHandler { [weak self, weak pipeline] in
            guard let self, let pipeline else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.fallbackPipelineTo420(after: pipeline) } }
        }
        self.pipeline = pipeline
        let capturedDisplayID: CGDirectDisplayID
        do {
            capturedDisplayID = try await pipeline.start()
        } catch {
            hostLog.error("Capture start failed: \(error.localizedDescription, privacy: .public)")
            if self.pipeline === pipeline {
                endSession(reason: CGPreflightScreenCaptureAccess() ? "Capture failed" : "Screen Recording required")
            }
            return
        }
        guard self.pipeline === pipeline else { return }
        input?.updateDisplay(capturedDisplayID)
        isStreaming = true
        power.setStreamingActive(true)
        let actualQuality = pipeline.actualQuality
        let fellBack = actualQuality != requestedQuality
        if notifyClient || (notifyOnFallbackOnly && fellBack) {
            let active = DisplaySpec(
                pixelWidth: Int(handle.pixelWidth),
                pixelHeight: Int(handle.pixelHeight),
                scale: activeScale,
                refreshRate: Int(handle.refreshRate),
                codec: .hevc,
                quality: actualQuality == .standard ? nil : actualQuality
            )
            session?.send(.displayResize(active))
        }
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let stats = self.pipeline?.drainStats() else { return }
                self.currentFPS = stats.frames
                self.currentMbps = Double(stats.bytes) * 8 / 1_000_000
                self.updateSessionPath()
            }
        }
    }

    private func fallbackPipelineTo420(after failed: StreamPipeline) {
        reconfigure { server in
            guard server.pipeline === failed else { return }
            server.allowChroma444 = false
            await server.stopPipeline()?.value
            guard server.display != nil else { return }
            await server.startPipeline(notifyClient: true)
        }
    }

    /// Checks whether the active session runs through an iroh tunnel (media socket first, then control) and
    /// synchronizes `StreamPipeline`'s bitrate cap with Relay <-> Direct transitions in real time.
    private func updateSessionPath() {
        let endpoints = [mediaServer?.activeRemoteEndpointString, session?.remoteEndpointString].compactMap(\.self)
        for endpoint in endpoints {
            if let path = IrohTunnel.shared.incomingPath(forLocalEndpoint: endpoint) {
                applySessionRelayed(path.isRelayed)
                if watchedIrohEndpoint != endpoint {
                    irohPathWatch?.cancel()
                    watchedIrohEndpoint = endpoint
                    irohPathWatch = IrohTunnel.shared.watchIncomingPath(forLocalEndpoint: endpoint) { [weak self] updated in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                guard let self, self.watchedIrohEndpoint == endpoint else { return }
                                self.applySessionRelayed(updated.isRelayed)
                            }
                        }
                    }
                }
                return
            }
        }
        if watchedIrohEndpoint != nil {
            irohPathWatch?.cancel()
            irohPathWatch = nil
            watchedIrohEndpoint = nil
        }
        applySessionRelayed(false)
    }

    private func applySessionRelayed(_ relayed: Bool) {
        guard relayed != isRelayedSession else { return }
        isRelayedSession = relayed
        pipeline?.setRelayed(relayed)
    }

    /// Capture stopped underneath the session (a display was plugged in or removed, the lid closed, the mirror set
    /// changed). Without a restart the session stays up on a frozen frame.
    private func restartPipeline(after interrupted: StreamPipeline) {
        reconfigure { server in
            guard server.pipeline === interrupted else { return }
            let now = ContinuousClock.now
            server.captureRestarts = server.captureRestarts.filter { now - $0 < .seconds(30) } + [now]
            guard server.captureRestarts.count <= 3 else {
                hostLog.error("Capture keeps stopping; ending the session")
                server.endSession(reason: "Capture failed")
                return
            }
            hostLog.info("Capture stopped unexpectedly; restarting it")
            await server.stopPipeline()?.value
            // Let the display change that stopped it settle.
            try? await Task.sleep(for: .milliseconds(300))
            guard server.display != nil else { return }
            server.input?.updateDisplay()
            await server.startPipeline()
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
    var platform: ClientPlatform?
    var mediaCipher: SessionCipher?

    init(session: ControlSession) {
        self.session = session
    }
}
