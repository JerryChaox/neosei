import Foundation
import Network
import SharedCore

/// Length-prefixed framing (4-byte big-endian length + JSON payload) for TCP/QUIC control channels.
public enum ControlFraming {
    public static func encode(_ message: ControlMessage) throws -> Data {
        let json = try JSONEncoder().encode(message)
        var length = UInt32(json.count).bigEndian
        var frame = Data(capacity: 4 + json.count)
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(json)
        return frame
    }

    public static func decodePayload(_ data: Data) throws -> ControlMessage {
        try JSONDecoder().decode(ControlMessage.self, from: data)
    }
}

public enum ConnectionRoute: String, Codable, Sendable {
    case lan
    case tailscale
    case usb
}

public struct DiscoveredHost: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: UInt16
    public let route: ConnectionRoute

    public init(id: String, name: String, host: String, port: UInt16 = NeoseiProtocol.defaultControlPort, route: ConnectionRoute) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.route = route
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

// MARK: - Bidirectional Length-Prefixed Control Connection

public final class ControlSession: @unchecked Sendable {
    public let connection: NWConnection
    private let queue: DispatchQueue
    private var onMessage: (@Sendable (ControlMessage) -> Void)?
    private var onClose: (@Sendable (Error?) -> Void)?
    private var isStopped = false

    public var remoteHostString: String? {
        if case let .hostPort(host, _) = connection.currentPath?.remoteEndpoint ?? connection.endpoint {
            switch host {
            case .ipv4(let addr): return "\(addr)"
            case .ipv6(let addr): return "\(addr)"
            case .name(let name, _): return name
            @unknown default: return nil
            }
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
        guard !isStopped, let frame = try? ControlFraming.encode(message) else { return }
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
                if let payload, let message = try? ControlFraming.decodePayload(payload) {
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
        onReady: (@Sendable (UInt16) -> Void)? = nil,
        onAccept: @escaping @Sendable (ControlSession) -> Void
    ) throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        let nwPort = port == 0 ? NWEndpoint.Port.any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: params, on: nwPort)
        if let serviceName {
            listener.service = NWListener.Service(name: serviceName, type: NeoseiProtocol.bonjourServiceType)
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
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        return ControlSession(connection: NWConnection(to: endpoint, using: params))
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
