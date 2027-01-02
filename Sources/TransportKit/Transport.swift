import Foundation
import Network
import OSLog
import SharedCore

private let transportLog = Logger(subsystem: "com.jerrychaox.neosei.transport", category: "transport")

public enum ControlFramingError: Error {
    case frameTooLarge(Int)
}

/// Length-prefixed framing (4-byte big-endian length + JSON or ChaChaPoly-sealed JSON payload) for control channels.
public enum ControlFraming {
    /// A receiver closes the connection on a longer frame, so the sender refuses to produce one.
    public static let maxFrameBytes = 4 * 1024 * 1024

    public static func encode(_ message: ControlMessage, cipher: SessionCipher? = nil) throws -> Data {
        let json = try JSONEncoder().encode(message)
        let body = try cipher?.seal(json) ?? json
        guard body.count <= maxFrameBytes else { throw ControlFramingError.frameTooLarge(body.count) }
        var length = UInt32(body.count).bigEndian
        var frame = Data(capacity: 4 + body.count)
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(body)
        return frame
    }

    public static func decodePayload(_ data: Data, cipher: SessionCipher? = nil) throws -> ControlMessage {
        let plaintext = try cipher?.open(data) ?? data
        return try JSONDecoder().decode(ControlMessage.self, from: plaintext)
    }
}

/// Low-latency TCP that notices a peer that vanished without closing (network drop, device asleep) in about
/// 15 s; by default an idle connection to a dead peer stays "ready" indefinitely.
private func streamParameters(peerToPeer: Bool) -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 5
    tcp.keepaliveInterval = 2
    tcp.keepaliveCount = 4
    tcp.connectionDropTime = 15
    let params = NWParameters(tls: nil, tcp: tcp)
    params.includePeerToPeer = peerToPeer
    return params
}

public enum ConnectionRoute: String, Codable, Sendable {
    case lan
    case tailscale
    case iroh
    case usb
    case direct

    /// Dialled only after a head start for the LAN when the Mac is also on it.
    public var yieldsToLAN: Bool { self == .tailscale || self == .iroh }
}

/// Pure, unit-testable transport selection policy coordinating System Tailscale, Embedded `tsnet`, and `iroh`
/// so Clash/Surge/Shadowrocket TUN proxies never trap System Tailscale behind `tsnet` or let relayed `iroh`
/// overshadow a working Tailscale path.
public enum RouteDialPolicy {
    public enum TailscaleTransport: Hashable, Sendable {
        /// Direct OS socket routed through the system Tailscale `utun` (bypasses Clash TUN via kernel route + `IP_BOUND_IF`).
        case system
        /// Userspace WireGuard forwarder inside Neosei (`tsnet`), used when system Tailscale is absent or on a separate tailnet.
        case embedded
    }

    /// Ordered Tailscale transports to try for a Tailscale host (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`, or `.ts.net`).
    /// Never lets `EmbeddedTailscale` shadow an active system Tailscale interface.
    public static func tailscaleTransports(
        hasSystemInterface: Bool,
        embeddedRunning: Bool,
        embeddedHasPeer: Bool,
        embeddedPeersLoaded: Bool
    ) -> [TailscaleTransport] {
        if hasSystemInterface {
            // System Tailscale always goes first; also race embedded tsnet only when it is running and either
            // explicitly knows this peer (e.g. separate tailnet) or hasn't finished its first peer list poll yet.
            if embeddedRunning && (embeddedHasPeer || !embeddedPeersLoaded) {
                return [.system, .embedded]
            }
            return [.system]
        }
        if embeddedRunning {
            return [.embedded]
        }
        return [.system]
    }

    /// Whether an `iroh` candidate should yield a brief head-start to `.tailscale` candidates during Happy Eyeballs.
    /// - Zero delay when no Tailscale stack is active locally or no Tailscale candidate exists.
    /// - Zero delay when `iroh` is already confirmed Direct (non-relayed) to this Mac.
    /// - Yields when `iroh` is unknown or Relayed while a local Tailscale stack can reach a Tailscale candidate.
    public static func shouldYieldIrohToTailscale(
        hasTailscaleCandidate: Bool,
        hasLocalTailscaleStack: Bool,
        cachedIrohPath: IrohPathInfo?
    ) -> Bool {
        guard hasTailscaleCandidate, hasLocalTailscaleStack else { return false }
        if let cachedIrohPath, !cachedIrohPath.isRelayed { return false }
        return true
    }
}

public struct DiscoveredHost: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: UInt16
    public let route: ConnectionRoute
    public let macAddress: String?

    public init(id: String, name: String, host: String, port: UInt16 = NeoseiProtocol.defaultControlPort, route: ConnectionRoute, macAddress: String? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.route = route
        self.macAddress = macAddress
    }
}

/// Discovers Neosei hosts on the local network via Bonjour (`_neosei._tcp`).
public final class BonjourHostBrowser: @unchecked Sendable {
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "com.neosei.bonjour")

    public init() {}

    public func start(onUpdate: @escaping @Sendable ([NWBrowser.Result]) -> Void) {
        let descriptor = NWBrowser.Descriptor.bonjour(type: NeoseiProtocol.bonjourServiceType, domain: nil)
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: descriptor, using: params)
        browser.browseResultsChangedHandler = { results, _ in
            onUpdate(Array(results))
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }
}

/// Watches OS network path / VPN / Wi-Fi transitions so clients can re-browse Bonjour & re-probe LAN/Tailscale.
public final class NetworkPathWatcher: @unchecked Sendable {
    /// Only the monitor's queue touches it, and each monitor gets its own.
    private final class Signature: @unchecked Sendable {
        var value: String?
    }

    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "com.neosei.netpath")

    public init() {}

    public func start(onChange: @escaping @Sendable () -> Void) {
        stop()
        let monitor = NWPathMonitor()
        let last = Signature()
        monitor.pathUpdateHandler = { path in
            let ifaces = path.availableInterfaces.map { "\($0.name):\($0.type)" }.sorted().joined(separator: ",")
            let sig = "\(path.status)|\(path.isExpensive)|\(ifaces)"
            let previous = last.value
            last.value = sig
            if previous != nil && previous != sig {
                onChange()
            }
        }
        monitor.start(queue: queue)
        self.monitor = monitor
    }

    public func stop() {
        monitor?.cancel()
        monitor = nil
    }
}

// MARK: - Bidirectional Length-Prefixed Control Connection

public final class ControlSession: @unchecked Sendable {
    public let connection: NWConnection
    private let queue: DispatchQueue
    /// Guards the ciphers, the callbacks and `isStopped`: sends and `close` arrive from any thread, receives on `queue`.
    private let lock = NSLock()
    /// Keeps sealed frames on the wire in counter order when two threads send at once; the receiver drops
    /// anything that arrives below its highest counter.
    private let sendLock = NSLock()
    private var txCipher: SessionCipher?
    private var rxCipher: SessionCipher?
    private var onMessage: (@Sendable (ControlMessage) -> Void)?
    private var onClose: (@Sendable (Error?) -> Void)?
    private var isStopped = false

    /// Enables end-to-end ChaChaPoly encryption for subsequent outgoing and/or incoming control frames.
    public func enableEncryption(tx: SessionCipher?, rx: SessionCipher?) {
        lock.withLock {
            if let tx { self.txCipher = tx }
            if let rx { self.rxCipher = rx }
        }
    }

    public var remoteHostString: String? {
        if case let .hostPort(host, _) = connection.currentPath?.remoteEndpoint ?? connection.endpoint {
            switch host {
            case .ipv4(let addr):
                return "\(addr)"
            case .ipv6(let addr):
                if let v4 = addr.asIPv4 {
                    return "\(v4)"
                }
                return "\(addr)"
            case .name(let name, _):
                return name
            @unknown default:
                return nil
            }
        }
        return nil
    }

    /// Exact "ip:port" of the peer (used to match embedded tsnet WhoIs and iroh loopback proxy connections).
    public var remoteEndpointString: String? {
        Self.remoteEndpointString(of: connection)
    }

    static func remoteEndpointString(of connection: NWConnection) -> String? {
        if case let .hostPort(host, port) = connection.currentPath?.remoteEndpoint ?? connection.endpoint {
            let ip: String? = switch host {
            case .ipv4(let addr): "\(addr)"
            case .ipv6(let addr): addr.asIPv4.map { "\($0)" } ?? "\(addr)"
            case .name(let name, _): name
            @unknown default: nil
            }
            guard let ip else { return nil }
            let cleanIP = ip.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ip
            return cleanIP.contains(":") ? "[\(cleanIP)]:\(port.rawValue)" : "\(cleanIP):\(port.rawValue)"
        }
        return nil
    }

    public init(connection: NWConnection, queue: DispatchQueue = DispatchQueue(label: "com.neosei.control.session")) {
        self.connection = connection
        self.queue = queue
    }

    public func start(
        onReady: (@Sendable () -> Void)? = nil,
        onMessage: @escaping @Sendable (ControlMessage) -> Void,
        onClose: @escaping @Sendable (Error?) -> Void
    ) {
        let alreadyClosed = lock.withLock {
            if !isStopped {
                self.onMessage = onMessage
                self.onClose = onClose
            }
            return isStopped
        }
        guard !alreadyClosed else { return }
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                onReady?()
                self.receiveNextFrame()
            case .failed(let err):
                self.finish(err)
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    public func send(_ message: ControlMessage) {
        transmit(message, thenClose: false)
    }

    public func close() {
        finish(nil)
    }

    /// Sends a final message and closes once the network has taken it. A plain `close()` cancels the connection
    /// outright, along with anything sent just before it.
    public func close(afterSending message: ControlMessage) {
        guard transmit(message, thenClose: true) else {
            finish(nil)
            return
        }
        // A peer that has stopped reading never lets the send complete.
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.finish(nil) }
    }

    @discardableResult
    private func transmit(_ message: ControlMessage, thenClose: Bool) -> Bool {
        sendLock.withLock {
            let (cipher, stopped) = lock.withLock { (txCipher, isStopped) }
            guard !stopped else { return false }
            let frame: Data
            do {
                frame = try ControlFraming.encode(message, cipher: cipher)
            } catch {
                transportLog.error("Dropping unsendable control message: \(String(describing: error), privacy: .public)")
                return false
            }
            connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                if thenClose || error != nil { self?.finish(error) }
            })
            return true
        }
    }

    private func receiveNextFrame() {
        guard !lock.withLock({ isStopped }) else { return }
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
            guard let self else { return }
            // Anything short of a whole length prefix is the end of the stream.
            guard error == nil, let data, data.count == 4 else {
                self.finish(error)
                return
            }
            let length = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            guard length > 0, length <= ControlFraming.maxFrameBytes else {
                self.finish(NSError(domain: "TransportKit", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid control frame length \(length)"]))
                return
            }
            self.connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] payload, _, isComplete, err in
                guard let self else { return }
                if let err {
                    self.finish(err)
                    return
                }
                let (cipher, handler) = self.lock.withLock { (self.rxCipher, self.onMessage) }
                if let payload, payload.count == length,
                   let message = try? ControlFraming.decodePayload(payload, cipher: cipher) {
                    handler?(message)
                }
                if isComplete {
                    self.finish(nil)
                } else {
                    self.receiveNextFrame()
                }
            }
        }
    }

    private func finish(_ error: Error?) {
        let callback: (@Sendable (Error?) -> Void)?? = lock.withLock {
            guard !isStopped else { return nil }
            isStopped = true
            defer {
                onClose = nil
                onMessage = nil
            }
            return .some(onClose)
        }
        guard let callback else { return }
        connection.cancel()
        // The handler holds `onReady`, which usually captures this session.
        connection.stateUpdateHandler = nil
        callback?(error)
    }
}

// MARK: - Control Server (Host) & Client

public final class ControlServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.neosei.control.server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var service: NWListener.Service?
    private var relisten: (@Sendable () throws -> Void)?

    public init() {}

    public var boundPort: UInt16? {
        lock.withLock { listener }?.port?.rawValue
    }

    public func start(
        port: UInt16 = NeoseiProtocol.defaultControlPort,
        serviceName: String? = nil,
        hostID: String? = nil,
        lanIPv4: String? = nil,
        tailscaleHosts: [String] = [],
        macAddress: String? = nil,
        irohEndpointID: String? = nil,
        irohRelayURL: String? = nil,
        onReady: (@Sendable (UInt16) -> Void)? = nil,
        onAccept: @escaping @Sendable (ControlSession) -> Void
    ) throws {
        let service = serviceName.map {
            Self.makeService(
                serviceName: $0,
                hostID: hostID,
                lanIPv4: lanIPv4,
                tailscaleHosts: tailscaleHosts,
                macAddress: macAddress,
                irohEndpointID: irohEndpointID,
                irohRelayURL: irohRelayURL
            )
        }
        lock.withLock {
            self.service = service
            relisten = { [weak self] in try self?.listen(port: port, onReady: nil, onAccept: onAccept) }
        }
        try listen(port: port, onReady: onReady, onAccept: onAccept)
    }

    /// Listens afresh on the same port. Connections already accepted carry on.
    public func restart() {
        let (listener, relisten) = lock.withLock { (self.listener, self.relisten) }
        guard let listener, let relisten else { return }
        listener.cancel()
        queue.asyncAfter(deadline: .now() + 2) { [self, listener] in
            guard lock.withLock({ self.listener === listener }) else { return }
            do {
                try relisten()
            } catch {
                transportLog.error("Control listener restart failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func listen(
        port: UInt16,
        onReady: (@Sendable (UInt16) -> Void)?,
        onAccept: @escaping @Sendable (ControlSession) -> Void
    ) throws {
        let params = streamParameters(peerToPeer: true)
        params.allowLocalEndpointReuse = true
        let nwPort = port == 0 ? NWEndpoint.Port.any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: params, on: nwPort)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready:
                if let actualPort = listener?.port?.rawValue { onReady?(actualPort) }
            case .failed(let error):
                // A failed listener (mDNSResponder restart, sleep/wake, port briefly taken) never recovers by
                // itself; without a new one the host stays unreachable until it is relaunched.
                transportLog.error("Control listener failed: \(error.localizedDescription, privacy: .public); restarting")
                guard let self, self.lock.withLock({ self.listener === listener }) else { return }
                self.restart()
            default:
                break
            }
        }
        listener.newConnectionHandler = { conn in
            onAccept(ControlSession(connection: conn))
        }
        listener.service = lock.withLock {
            self.listener = listener
            return service
        }
        listener.start(queue: queue)
    }

    /// Updates the live Bonjour TXT record (e.g. when the Mac's LAN or Tailscale IP changes) without dropping clients.
    public func updateBonjourTXT(
        serviceName: String,
        hostID: String?,
        lanIPv4: String?,
        tailscaleHosts: [String],
        macAddress: String? = nil,
        irohEndpointID: String? = nil,
        irohRelayURL: String? = nil
    ) {
        let service = Self.makeService(
            serviceName: serviceName,
            hostID: hostID,
            lanIPv4: lanIPv4,
            tailscaleHosts: tailscaleHosts,
            macAddress: macAddress,
            irohEndpointID: irohEndpointID,
            irohRelayURL: irohRelayURL
        )
        let listener = lock.withLock {
            self.service = service
            return self.listener
        }
        queue.async {
            listener?.service = service
        }
    }

    static func makeService(
        serviceName: String,
        hostID: String?,
        lanIPv4: String?,
        tailscaleHosts: [String],
        macAddress: String? = nil,
        irohEndpointID: String? = nil,
        irohRelayURL: String? = nil
    ) -> NWListener.Service {
        var txt = NWTXTRecord()
        if let hostID, !hostID.isEmpty {
            txt["id"] = hostID
        }
        if let lanIPv4, !lanIPv4.isEmpty {
            txt["ip4"] = lanIPv4
        }
        let cleanTS = tailscaleHosts.filter { !$0.isEmpty }
        if !cleanTS.isEmpty {
            txt["ts"] = cleanTS.joined(separator: ",")
        }
        if let macAddress, !macAddress.isEmpty {
            txt["mac"] = macAddress
        }
        if let irohEndpointID, !irohEndpointID.isEmpty {
            txt["iroh"] = irohEndpointID
        }
        if let irohRelayURL, !irohRelayURL.isEmpty {
            txt["irohRelay"] = irohRelayURL
        }
        return NWListener.Service(name: serviceName, type: NeoseiProtocol.bonjourServiceType, txtRecord: txt)
    }

    public func stop() {
        let listener = lock.withLock {
            defer { self.listener = nil }
            return self.listener
        }
        listener?.cancel()
    }
}

public enum ControlClient {
    public static func connect(host: String, port: UInt16 = NeoseiProtocol.defaultControlPort) -> ControlSession {
        let nwHost = NWEndpoint.Host(host)
        let nwPort = NWEndpoint.Port(rawValue: port)!
        let conn = NWConnection(host: nwHost, port: nwPort, using: streamParameters(peerToPeer: false))
        return ControlSession(connection: conn)
    }

    public static func connect(endpoint: NWEndpoint) -> ControlSession {
        ControlSession(connection: NWConnection(to: endpoint, using: streamParameters(peerToPeer: true)))
    }

    /// Whether the host on this Mac greets a new connection. Connecting alone proves nothing: the kernel completes
    /// the handshake even for a listener that has silently stopped accepting.
    public static func isHostAnswering(port: UInt16 = NeoseiProtocol.defaultControlPort, timeout: Duration) async -> Bool {
        let (outcomes, outcome) = AsyncStream.makeStream(of: Bool.self)
        let session = connect(host: "127.0.0.1", port: port)
        defer { session.close() }
        session.start(onMessage: { _ in outcome.yield(true) }, onClose: { _ in outcome.yield(false) })
        let deadline = Task {
            try? await Task.sleep(for: timeout)
            outcome.yield(false)
        }
        defer { deadline.cancel() }
        return await outcomes.first { _ in true } ?? false
    }
}

// MARK: - Low-Latency Client-Initiated Media Stream (TCP_NODELAY + Drop-Stale Backpressure)

public protocol MediaFrameSink: AnyObject, Sendable {
    func sendFrame(payload: Data, kind: MediaKind, flags: MediaFlags, timestampUs: UInt64)
}

extension MediaUDPSender: MediaFrameSink {}

/// Sheds stale video when the socket backs up, so latency never accumulates. A dropped inter-frame breaks the
/// reference chain, so every inter-frame after it is shed as well until a keyframe restarts the stream: sending
/// them would only decode into garbage. Audio and parameter sets always pass and never count as video backlog.
struct MediaBackpressureGate {
    enum Verdict: Equatable {
        case send
        /// The socket is backed up.
        case shedCongested
        /// The backlog may have cleared, but the frame's reference was shed.
        case shedUntilKeyframe
    }

    static let maxInFlightInterFrames = 2

    private var inFlightInterFrames = 0
    private var isAwaitingKeyframe = false
    private var keyframeRequested = false

    static func isInterFrame(kind: MediaKind, flags: MediaFlags) -> Bool {
        kind == .video && !flags.contains(.config) && !flags.contains(.keyframe)
    }

    mutating func admit(kind: MediaKind, flags: MediaFlags) -> Verdict {
        guard kind == .video, !flags.contains(.config) else { return .send }
        if flags.contains(.keyframe) {
            isAwaitingKeyframe = false
            keyframeRequested = false
            return .send
        }
        if inFlightInterFrames >= Self.maxInFlightInterFrames {
            isAwaitingKeyframe = true
            return .shedCongested
        }
        guard !isAwaitingKeyframe else { return .shedUntilKeyframe }
        inFlightInterFrames += 1
        return .send
    }

    /// An admitted inter-frame left for the network. True once per stall, when the backlog has drained with the
    /// stream still broken: the moment to ask the encoder for a keyframe, rather than queue one behind the backlog.
    mutating func interFrameSent() -> Bool {
        inFlightInterFrames = max(0, inFlightInterFrames - 1)
        guard isAwaitingKeyframe, inFlightInterFrames == 0, !keyframeRequested else { return false }
        keyframeRequested = true
        return true
    }
}

/// Listens on Host media port (default 47911). Works through Tailscale userspace/proxy, LAN, and NAT
/// because the client initiates the connection outward instead of the host reverse-dialing the client.
public final class MediaStreamServer: MediaFrameSink, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.neosei.media.stream.tx", qos: .userInteractive)
    // Everything below is confined to `queue`.
    private var listener: NWListener?
    private var port = NeoseiProtocol.defaultMediaPort
    private var activeConnection: NWConnection?
    private var frameSeq: UInt32 = 0
    private var gate = MediaBackpressureGate()
    private var onClientConnected: (@Sendable () -> Void)?
    private var onFrameDropped: (@Sendable () -> Void)?
    private var onKeyframeNeeded: (@Sendable () -> Void)?
    private var cipher: SessionCipher?

    public init() {}

    /// Nil until the listener is ready.
    var boundPort: UInt16? {
        queue.sync { listener?.port?.rawValue }.flatMap { $0 == 0 ? nil : $0 }
    }

    /// Exact "ip:port" of the currently connected media client, if any.
    public var activeRemoteEndpointString: String? {
        queue.sync { activeConnection.flatMap(ControlSession.remoteEndpointString(of:)) }
    }

    public func setCipher(_ cipher: SessionCipher?) {
        queue.async { [weak self] in
            self?.cipher = cipher
        }
    }

    /// - Parameters:
    ///   - onFrameDropped: a video frame was shed because the socket is backed up.
    ///   - onKeyframeNeeded: the backlog has drained after shedding; only a keyframe makes the stream decodable again.
    public func start(
        port: UInt16 = NeoseiProtocol.defaultMediaPort,
        onClientConnected: (@Sendable () -> Void)? = nil,
        onFrameDropped: (@Sendable () -> Void)? = nil,
        onKeyframeNeeded: (@Sendable () -> Void)? = nil
    ) throws {
        let listener = try makeListener(port: port)
        queue.async { [self] in
            self.onClientConnected = onClientConnected
            self.onFrameDropped = onFrameDropped
            self.onKeyframeNeeded = onKeyframeNeeded
            self.port = port
            self.listener = listener
            listener.start(queue: queue)
        }
    }

    private func makeListener(port: UInt16) throws -> NWListener {
        let params = streamParameters(peerToPeer: true)
        params.allowLocalEndpointReuse = true
        params.serviceClass = .interactiveVideo
        let nwPort = port == 0 ? NWEndpoint.Port.any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: params, on: nwPort)
        listener.newConnectionHandler = { [weak self] conn in
            self?.adopt(conn)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard case let .failed(error) = state else { return }
            // As for the control listener: only a new listener listens again.
            transportLog.error("Media listener failed: \(error.localizedDescription, privacy: .public); restarting")
            guard let self, let listener else { return }
            self.replace(listener)
        }
        return listener
    }

    /// Listens afresh on the same port. A client already connected carries on.
    public func restart() {
        queue.async { [self] in
            if let listener { replace(listener) }
        }
    }

    private func replace(_ listener: NWListener) {
        listener.cancel()
        queue.asyncAfter(deadline: .now() + 2) { [self, listener] in
            guard self.listener === listener else { return }
            do {
                let replacement = try makeListener(port: port)
                self.listener = replacement
                replacement.start(queue: queue)
            } catch {
                transportLog.error("Media listener restart failed: \(error.localizedDescription, privacy: .public); retrying")
                replace(listener)
            }
        }
    }

    private func adopt(_ conn: NWConnection) {
        activeConnection?.cancel()
        activeConnection = conn
        gate = MediaBackpressureGate()
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .ready:
                if self.activeConnection === conn { self.onClientConnected?() }
            case .failed:
                conn.cancel()
                if self.activeConnection === conn { self.activeConnection = nil }
            case .cancelled:
                if self.activeConnection === conn { self.activeConnection = nil }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    public func sendFrame(payload: Data, kind: MediaKind, flags: MediaFlags, timestampUs: UInt64) {
        queue.async { [weak self] in
            guard let self, let conn = self.activeConnection else { return }
            switch self.gate.admit(kind: kind, flags: flags) {
            case .send:
                break
            case .shedCongested:
                self.onFrameDropped?()
                return
            case .shedUntilKeyframe:
                return
            }
            let isInterFrame = MediaBackpressureGate.isInterFrame(kind: kind, flags: flags)
            let wirePayload: Data
            if let cipher = self.cipher {
                guard let sealed = try? cipher.seal(payload) else {
                    if isInterFrame { _ = self.gate.interFrameSent() }
                    return
                }
                wirePayload = sealed
            } else {
                wirePayload = payload
            }
            self.frameSeq &+= 1
            var pktFlags = flags
            pktFlags.insert(.endOfUnit)
            let header = MediaPacketHeader(
                kind: kind,
                flags: pktFlags,
                frameSeq: self.frameSeq,
                fragIndex: 0,
                fragCount: 1,
                timestampUs: timestampUs,
                payloadLength: UInt32(wirePayload.count)
            )
            var frame = header.serialize()
            frame.append(wirePayload)
            conn.send(content: frame, completion: .contentProcessed { [weak self, weak conn] _ in
                // A completion from a replaced connection says nothing about the current one's backlog.
                guard isInterFrame, let self, let conn, self.activeConnection === conn else { return }
                if self.gate.interFrameSent() { self.onKeyframeNeeded?() }
            })
        }
    }

    public func closeClient() {
        queue.async { [weak self] in
            self?.activeConnection?.cancel()
            self?.activeConnection = nil
            self?.gate = MediaBackpressureGate()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.activeConnection?.cancel()
            self?.activeConnection = nil
            self?.listener?.cancel()
            self?.listener = nil
        }
    }
}

/// Client-initiated media receiver connecting to Host's `MediaStreamServer`.
public final class MediaStreamClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.neosei.media.stream.rx", qos: .userInteractive)
    private let cipher: SessionCipher?
    private let lock = NSLock()
    private var stopped = false
    private var onClose: (@Sendable () -> Void)?
    private var isStopped: Bool { lock.withLock { stopped } }

    public init(host: String, port: UInt16 = NeoseiProtocol.defaultMediaPort, cipher: SessionCipher? = nil) {
        self.cipher = cipher
        let params = streamParameters(peerToPeer: true)
        params.serviceClass = .interactiveVideo
        self.connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
    }

    /// Reports an unexpected end (including EOF and invalid encrypted frames) once. A local stop is silent.
    public func start(
        onReady: (@Sendable () -> Void)? = nil,
        onClose: (@Sendable () -> Void)? = nil,
        onFrame: @escaping @Sendable (MediaReassembler.AssembledFrame) -> Void
    ) {
        let shouldStart = lock.withLock {
            guard !stopped else { return false }
            self.onClose = onClose
            return true
        }
        guard shouldStart else { return }
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isStopped else { return }
            switch state {
            case .ready:
                onReady?()
                self.receiveNextFrame(onFrame: onFrame)
            case .failed, .cancelled:
                self.finish()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    public func stop() {
        finish(notify: false)
    }

    private func finish(notify: Bool = true) {
        let callback = lock.withLock {
            stopped = true
            defer { onClose = nil }
            return onClose
        }
        connection.cancel()
        if notify { callback?() }
    }

    private func receiveNextFrame(onFrame: @escaping @Sendable (MediaReassembler.AssembledFrame) -> Void) {
        guard !isStopped else { return }
        let hdrSize = MediaPacketHeader.byteSize
        connection.receive(minimumIncompleteLength: hdrSize, maximumLength: hdrSize) { [weak self] data, _, _, error in
            guard let self, !self.isStopped else { return }
            // End of stream, an error, or a header that isn't one: a byte stream can't be resynchronized.
            guard error == nil, let data, data.count == hdrSize,
                  let header = MediaPacketHeader.deserialize(data) else {
                self.finish()
                return
            }
            let len = Int(header.payloadLength)
            guard len > 0, len <= 16 * 1024 * 1024 else {
                self.finish()
                return
            }
            self.connection.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] payload, _, isComplete, err in
                guard let self, !self.isStopped else { return }
                guard err == nil, let payload, payload.count == len else {
                    self.finish()
                    return
                }
                let plain: Data
                if let cipher = self.cipher {
                    guard let opened = try? cipher.open(payload) else {
                        self.finish()
                        return
                    }
                    plain = opened
                } else {
                    plain = payload
                }
                guard !self.isStopped else { return }
                onFrame(MediaReassembler.AssembledFrame(
                    kind: header.kind,
                    flags: header.flags,
                    frameSeq: header.frameSeq,
                    timestampUs: header.timestampUs,
                    payload: plain
                ))
                if isComplete {
                    self.finish()
                } else {
                    self.receiveNextFrame(onFrame: onFrame)
                }
            }
        }
    }
}

// MARK: - Low-Latency UDP Media Sender & Receiver

public final class MediaUDPSender: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.neosei.media.udp.tx", qos: .userInteractive)
    private var frameSeq: UInt32 = 0

    public init(host: String, port: UInt16) {
        let params = NWParameters.udp
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
        self.connection = conn
        conn.start(queue: queue)
    }

    public func sendFrame(payload: Data, kind: MediaKind, flags: MediaFlags, timestampUs: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            self.frameSeq &+= 1
            let packets = MediaPacketizer.fragment(
                payload: payload,
                kind: kind,
                flags: flags,
                frameSeq: self.frameSeq,
                timestampUs: timestampUs
            )
            for pkt in packets {
                self.connection.send(content: pkt, completion: .idempotent)
            }
        }
    }

    public func stop() {
        connection.cancel()
    }
}

public final class MediaUDPReceiver: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.neosei.media.udp.rx", qos: .userInteractive)
    private let reassembler = MediaReassembler()
    private var connections: [NWConnection] = []

    public init() {}

    public var boundPort: UInt16? {
        listener?.port?.rawValue
    }

    public func start(
        port: UInt16 = 0,
        onReady: (@Sendable (UInt16) -> Void)? = nil,
        onFrame: @escaping @Sendable (MediaReassembler.AssembledFrame) -> Void
    ) throws {
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        let nwPort = port == 0 ? NWEndpoint.Port.any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: params, on: nwPort)
        listener.stateUpdateHandler = { [weak listener] state in
            if case .ready = state, let actualPort = listener?.port?.rawValue {
                onReady?(actualPort)
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            self.connections.append(conn)
            conn.start(queue: self.queue)
            self.receiveLoop(conn: conn, onFrame: onFrame)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func receiveLoop(conn: NWConnection, onFrame: @escaping @Sendable (MediaReassembler.AssembledFrame) -> Void) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, let frame = self.reassembler.ingest(data) {
                onFrame(frame)
            }
            if error == nil {
                self.receiveLoop(conn: conn, onFrame: onFrame)
            }
        }
    }

    public func stop() {
        for c in connections { c.cancel() }
        connections.removeAll()
        listener?.cancel()
        listener = nil
    }
}
