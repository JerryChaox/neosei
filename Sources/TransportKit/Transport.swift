import Foundation
import Network
import SharedCore

/// Length-prefixed framing (4-byte big-endian length + JSON or ChaChaPoly-sealed JSON payload) for control channels.
public enum ControlFraming {
    public static func encode(_ message: ControlMessage, cipher: SessionCipher? = nil) throws -> Data {
        let json = try JSONEncoder().encode(message)
        let body = try cipher?.seal(json) ?? json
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

public enum ConnectionRoute: String, Codable, Sendable {
    case lan
    case tailscale
    case usb
    case direct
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
    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "com.neosei.netpath")
    private var lastSignature: String?

    public init() {}

    public func start(onChange: @escaping @Sendable () -> Void) {
        stop()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let ifaces = path.availableInterfaces.map { "\($0.name):\($0.type)" }.sorted().joined(separator: ",")
            let sig = "\(path.status)|\(path.isExpensive)|\(ifaces)"
            guard let self else { return }
            let previous = self.lastSignature
            self.lastSignature = sig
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
        lastSignature = nil
    }
}

// MARK: - Bidirectional Length-Prefixed Control Connection

public final class ControlSession: @unchecked Sendable {
    public let connection: NWConnection
    private let queue: DispatchQueue
    private let cipherLock = NSLock()
    private var txCipher: SessionCipher?
    private var rxCipher: SessionCipher?
    private var onMessage: (@Sendable (ControlMessage) -> Void)?
    private var onClose: (@Sendable (Error?) -> Void)?
    private var isStopped = false

    /// Enables end-to-end ChaChaPoly encryption for subsequent outgoing and/or incoming control frames.
    public func enableEncryption(tx: SessionCipher?, rx: SessionCipher?) {
        cipherLock.withLock {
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

    /// Exact "ip:port" of the peer (used to match embedded tsnet WhoIs verified local proxy connections).
    public var remoteEndpointString: String? {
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
        self.onMessage = onMessage
        self.onClose = onClose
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
        let cipher = cipherLock.withLock { txCipher }
        guard !isStopped, let frame = try? ControlFraming.encode(message, cipher: cipher) else { return }
        connection.send(content: frame, completion: .contentProcessed { [weak self] err in
            if let err {
                self?.finish(err)
            }
        })
    }

    public func close() {
        finish(nil)
    }

    private func receiveNextFrame() {
        guard !isStopped else { return }
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.finish(error)
                return
            }
            guard let data, data.count == 4 else {
                if isComplete { self.finish(nil) }
                return
            }
            let length = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
            guard length > 0, length <= 4 * 1024 * 1024 else {
                self.finish(NSError(domain: "TransportKit", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid control frame length \(length)"]))
                return
            }
            self.connection.receive(minimumIncompleteLength: Int(length), maximumLength: Int(length)) { [weak self] payload, _, isComplete, err in
                guard let self else { return }
                if let err {
                    self.finish(err)
                    return
                }
                let cipher = self.cipherLock.withLock { self.rxCipher }
                if let payload, let message = try? ControlFraming.decodePayload(payload, cipher: cipher) {
                    self.onMessage?(message)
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
        guard !isStopped else { return }
        isStopped = true
        let cb = onClose
        onClose = nil
        onMessage = nil
        connection.cancel()
        cb?(error)
    }
}

// MARK: - Control Server (Host) & Client

public final class ControlServer: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.neosei.control.server")

    public init() {}

    public var boundPort: UInt16? {
        listener?.port?.rawValue
    }

    public func start(
        port: UInt16 = NeoseiProtocol.defaultControlPort,
        serviceName: String? = nil,
        hostID: String? = nil,
        lanIPv4: String? = nil,
        tailscaleHosts: [String] = [],
        macAddress: String? = nil,
        onReady: (@Sendable (UInt16) -> Void)? = nil,
        onAccept: @escaping @Sendable (ControlSession) -> Void
    ) throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        let nwPort = port == 0 ? NWEndpoint.Port.any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: params, on: nwPort)
        if let serviceName {
            listener.service = Self.makeService(
                serviceName: serviceName,
                hostID: hostID,
                lanIPv4: lanIPv4,
                tailscaleHosts: tailscaleHosts,
                macAddress: macAddress
            )
        }
        listener.stateUpdateHandler = { [weak listener] state in
            if case .ready = state, let actualPort = listener?.port?.rawValue {
                onReady?(actualPort)
            }
        }
        listener.newConnectionHandler = { conn in
            onAccept(ControlSession(connection: conn))
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    /// Updates the live Bonjour TXT record (e.g. when the Mac's LAN or Tailscale IP changes) without dropping clients.
    public func updateBonjourTXT(
        serviceName: String,
        hostID: String?,
        lanIPv4: String?,
        tailscaleHosts: [String],
        macAddress: String? = nil
    ) {
        let service = Self.makeService(
            serviceName: serviceName,
            hostID: hostID,
            lanIPv4: lanIPv4,
            tailscaleHosts: tailscaleHosts,
            macAddress: macAddress
        )
        queue.async { [weak self] in
            self?.listener?.service = service
        }
    }

    private static func makeService(
        serviceName: String,
        hostID: String?,
        lanIPv4: String?,
        tailscaleHosts: [String],
        macAddress: String? = nil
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
        return NWListener.Service(name: serviceName, type: NeoseiProtocol.bonjourServiceType, txtRecord: txt)
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }
}

public enum ControlClient {
    public static func connect(host: String, port: UInt16 = NeoseiProtocol.defaultControlPort) -> ControlSession {
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        let nwHost = NWEndpoint.Host(host)
        let nwPort = NWEndpoint.Port(rawValue: port)!
        let conn = NWConnection(host: nwHost, port: nwPort, using: params)
        return ControlSession(connection: conn)
    }

    public static func connect(endpoint: NWEndpoint) -> ControlSession {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        return ControlSession(connection: NWConnection(to: endpoint, using: params))
    }
}

// MARK: - Low-Latency Client-Initiated Media Stream (TCP_NODELAY + Drop-Stale Backpressure)

public protocol MediaFrameSink: AnyObject, Sendable {
    func sendFrame(payload: Data, kind: MediaKind, flags: MediaFlags, timestampUs: UInt64)
}

extension MediaUDPSender: MediaFrameSink {}

/// Listens on Host media port (default 47911). Works through Tailscale userspace/proxy, LAN, and NAT
/// because the client initiates the connection outward instead of the host reverse-dialing the client.
public final class MediaStreamServer: MediaFrameSink, @unchecked Sendable {
    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private let queue = DispatchQueue(label: "com.neosei.media.stream.tx", qos: .userInteractive)
    private var frameSeq: UInt32 = 0
    private var inFlightNonKeyframes = 0
    private var onClientConnected: (@Sendable () -> Void)?
    private var onFrameDropped: (@Sendable () -> Void)?
    private var cipher: SessionCipher?

    public init() {}

    public func setCipher(_ cipher: SessionCipher?) {
        queue.async { [weak self] in
            self?.cipher = cipher
        }
    }

    public func start(
        port: UInt16 = NeoseiProtocol.defaultMediaPort,
        onClientConnected: (@Sendable () -> Void)? = nil,
        onFrameDropped: (@Sendable () -> Void)? = nil
    ) throws {
        self.onClientConnected = onClientConnected
        self.onFrameDropped = onFrameDropped
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true
        params.serviceClass = .interactiveVideo
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        let nwPort = port == 0 ? NWEndpoint.Port.any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: params, on: nwPort)
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            self.activeConnection?.cancel()
            self.activeConnection = conn
            self.inFlightNonKeyframes = 0
            conn.stateUpdateHandler = { [weak self, weak conn] state in
                guard let self, let conn else { return }
                switch state {
                case .ready:
                    self.onClientConnected?()
                case .failed, .cancelled:
                    if self.activeConnection === conn {
                        self.activeConnection = nil
                    }
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    public func sendFrame(payload: Data, kind: MediaKind, flags: MediaFlags, timestampUs: UInt64) {
        queue.async { [weak self] in
            guard let self, let conn = self.activeConnection else { return }
            let isCritical = flags.contains(.config) || flags.contains(.keyframe)
            // Drop stale inter-frames if network backs up so latency never accumulates.
            if !isCritical && kind == .video && self.inFlightNonKeyframes >= 2 {
                self.onFrameDropped?()
                return
            }
            self.frameSeq &+= 1
            var pktFlags = flags
            pktFlags.insert(.endOfUnit)
            let wirePayload: Data
            if let cipher = self.cipher {
                guard let sealed = try? cipher.seal(payload) else { return }
                wirePayload = sealed
            } else {
                wirePayload = payload
            }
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
            if !isCritical { self.inFlightNonKeyframes += 1 }
            conn.send(content: frame, completion: .contentProcessed { [weak self] _ in
                if !isCritical {
                    self?.inFlightNonKeyframes = max(0, (self?.inFlightNonKeyframes ?? 1) - 1)
                }
            })
        }
    }

    public func closeClient() {
        queue.async { [weak self] in
            self?.activeConnection?.cancel()
            self?.activeConnection = nil
            self?.inFlightNonKeyframes = 0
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
    private var isStopped = false

    public init(host: String, port: UInt16 = NeoseiProtocol.defaultMediaPort, cipher: SessionCipher? = nil) {
        self.cipher = cipher
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        params.serviceClass = .interactiveVideo
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        self.connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
    }

    public func start(
        onReady: (@Sendable () -> Void)? = nil,
        onFrame: @escaping @Sendable (MediaReassembler.AssembledFrame) -> Void
    ) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                onReady?()
                self.receiveNextFrame(onFrame: onFrame)
            case .failed, .cancelled:
                self.isStopped = true
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    public func stop() {
        isStopped = true
        connection.cancel()
    }

    private func receiveNextFrame(onFrame: @escaping @Sendable (MediaReassembler.AssembledFrame) -> Void) {
        guard !isStopped else { return }
        let hdrSize = MediaPacketHeader.byteSize
        connection.receive(minimumIncompleteLength: hdrSize, maximumLength: hdrSize) { [weak self] data, _, isComplete, error in
            guard let self, !self.isStopped else { return }
            guard error == nil, let data, data.count == hdrSize,
                  let header = MediaPacketHeader.deserialize(data) else {
                if isComplete || error != nil { self.stop() }
                return
            }
            let len = Int(header.payloadLength)
            guard len > 0, len <= 16 * 1024 * 1024 else {
                self.stop()
                return
            }
            self.connection.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] payload, _, isComplete, err in
                guard let self, !self.isStopped else { return }
                if let err {
                    self.stop()
                    _ = err
                    return
                }
                if let payload, payload.count == len {
                    let plain: Data
                    if let cipher = self.cipher {
                        guard let opened = try? cipher.open(payload) else {
                            self.stop()
                            return
                        }
                        plain = opened
                    } else {
                        plain = payload
                    }
                    let frame = MediaReassembler.AssembledFrame(
                        kind: header.kind,
                        flags: header.flags,
                        frameSeq: header.frameSeq,
                        timestampUs: header.timestampUs,
                        payload: plain
                    )
                    onFrame(frame)
                }
                if isComplete {
                    self.stop()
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
