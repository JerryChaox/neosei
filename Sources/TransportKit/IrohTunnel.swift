import Darwin
import Foundation
import IrohLib
import OSLog
import SharedCore

private let irohLog = Logger(subsystem: "com.jerrychaox.neosei.iroh", category: "tunnel")

/// Carries the existing TCP control and media connections over iroh: QUIC dialled by public key, hole-punched to a
/// direct path where it can be, through a relay where it can't. Each loopback connection becomes one QUIC stream
/// that opens with the 2-byte big-endian port it is for, so the protocol above is the same as on a LAN.
public final class IrohTunnel: @unchecked Sendable {
    public static let shared = IrohTunnel()

    /// Macs reached through iroh are addressed as `<endpoint id>.iroh` wherever a host name goes.
    public static func host(for endpointID: String) -> String { endpointID + hostSuffix }

    public static func endpointID(fromHost host: String) -> String? {
        guard host.hasSuffix(hostSuffix) else { return nil }
        return String(host.dropLast(hostSuffix.count))
    }

    private static let hostSuffix = ".iroh"
    private static let alpn = Data("neosei/tunnel/1".utf8)

    private let lock = NSLock()
    // Guarded by `lock`.
    private var endpointTask: Task<Endpoint, Error>?
    private var servedPorts: Set<UInt16> = []
    private var proxies: [UInt16: DispatchSourceRead] = [:]

    private let peers = Peers()

    /// Binds the endpoint once and returns its id. A Mac keeps one key so it is always dialled at the same id; an
    /// iPhone or iPad only dials out and takes a fresh one each launch.
    @discardableResult
    public func start() async throws -> String {
        let task = lock.withLock {
            if let endpointTask { return endpointTask }
            let task = Task {
                #if os(macOS)
                let secretKey: Data? = DeviceIdentity.irohSecretKey()
                #else
                let secretKey: Data? = nil
                #endif
                let endpoint = try await Endpoint.bind(options: EndpointOptions(
                    preset: presetN0(),
                    secretKey: secretKey,
                    alpns: [Self.alpn]
                ))
                Task { await self.acceptLoop(endpoint) }
                irohLog.info("iroh endpoint \(endpoint.id(), privacy: .public) bound")
                return endpoint
            }
            endpointTask = task
            return task
        }
        do {
            return try await "\(task.value.id())"
        } catch {
            lock.withLock { if endpointTask == task { endpointTask = nil } }
            throw error
        }
    }

    /// Ports on this Mac that peers may reach; none until hosting starts.
    public func serve(ports: Set<UInt16>) {
        lock.withLock { servedPorts = ports }
    }

    // MARK: Dialling

    /// Opens a `127.0.0.1` forwarder to `port` on the Mac at `endpointID`, the way `EmbeddedTailscale.openProxy`
    /// does over Tailscale. The QUIC connection is made on the first loopback connection and shared after that.
    public func openProxy(endpointID: String, port: UInt16) -> UInt16? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in.loopback(port: 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, len) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        guard bound, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd)
            return nil
        }
        let localPort = UInt16(bigEndian: addr.sin_port)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        source.setEventHandler { [weak self] in
            while case let client = accept(fd, nil, nil), client >= 0 {
                Socket.prepare(client)
                Task { await self?.forward(client, to: endpointID, port: port) }
            }
        }
        source.setCancelHandler { close(fd) }
        lock.withLock { proxies[localPort] = source }
        source.resume()
        return localPort
    }

    public func closeProxy(_ localPort: UInt16) {
        lock.withLock { proxies.removeValue(forKey: localPort) }?.cancel()
    }

    /// How the connection to a Mac runs right now: `direct` or `relay`, with its round trip.
    public func path(to endpointID: String) async -> (relayed: Bool, rttMs: UInt64)? {
        guard let connection = await peers.existing(endpointID),
              let selected = connection.paths().first(where: \.isSelected) else { return nil }
        return (selected.isRelay, selected.rttMs)
    }

    private func forward(_ client: Int32, to endpointID: String, port: UInt16) async {
        do {
            let endpoint = try await endpoint()
            let connection = try await peers.connection(to: endpointID, via: endpoint)
            let stream = try await connection.openBi()
            try await stream.send().writeAll(buf: Data([UInt8(port >> 8), UInt8(port & 0xFF)]))
            await Splice.run(fd: client, stream: stream)
        } catch {
            irohLog.error("iroh dial \(endpointID.prefix(10), privacy: .public):\(port) failed: \(error.localizedDescription, privacy: .public)")
            close(client)
        }
    }

    private func endpoint() async throws -> Endpoint {
        if let task = lock.withLock({ endpointTask }) { return try await task.value }
        try await start()
        return try await endpoint()
    }

    // MARK: Serving

    private func acceptLoop(_ endpoint: Endpoint) async {
        while let incoming = await endpoint.acceptNext() {
            Task {
                do {
                    let connection = try await incoming.accept().connect()
                    irohLog.info("iroh peer \(connection.remoteId().fmtShort(), privacy: .public) connected")
                    while true {
                        let stream = try await connection.acceptBi()
                        Task { await self.serve(stream) }
                    }
                } catch {
                    irohLog.info("iroh peer gone: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    private func serve(_ stream: BiStream) async {
        guard let header = try? await stream.recv().readExact(size: 2), header.count == 2 else { return }
        let port = UInt16(header[header.startIndex]) << 8 | UInt16(header[header.startIndex + 1])
        guard lock.withLock({ servedPorts.contains(port) }), let fd = Socket.connectLoopback(port: port) else {
            try? await stream.send().reset(errorCode: 1)
            return
        }
        await Splice.run(fd: fd, stream: stream)
    }
}

/// One QUIC connection per Mac, shared by every stream to it and redialled once it has closed.
private actor Peers {
    private var connections: [String: Task<Connection, Error>] = [:]

    func connection(to endpointID: String, via endpoint: Endpoint) async throws -> Connection {
        if let task = connections[endpointID],
           let connection = try? await task.value, connection.closeReason() == nil {
            return connection
        }
        let task = Task {
            let id = try EndpointId.fromString(s: endpointID)
            return try await endpoint.connect(addr: EndpointAddr(id: id, relayUrl: nil, addresses: []), alpn: Data("neosei/tunnel/1".utf8))
        }
        connections[endpointID] = task
        do {
            return try await task.value
        } catch {
            if connections[endpointID] == task { connections[endpointID] = nil }
            throw error
        }
    }

    func existing(_ endpointID: String) async -> Connection? {
        guard let connection = try? await connections[endpointID]?.value, connection.closeReason() == nil else { return nil }
        return connection
    }
}

/// Copies both ways between a loopback socket and a QUIC stream until both directions have ended.
private enum Splice {
    static func run(fd: Int32, stream: BiStream) async {
        let send = stream.send()
        let recv = stream.recv()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                while let data = await Socket.read(fd), !data.isEmpty {
                    do { try await send.writeAll(buf: data) } catch {
                        shutdown(fd, SHUT_RDWR)
                        return
                    }
                }
                try? await send.finish()
            }
            group.addTask {
                do {
                    while case let data = try await recv.read(sizeLimit: 64 * 1024), !data.isEmpty {
                        guard await Socket.write(fd, data) else {
                            try? await recv.stop(errorCode: 0)
                            shutdown(fd, SHUT_RDWR)
                            return
                        }
                    }
                    shutdown(fd, SHUT_WR)
                } catch {
                    shutdown(fd, SHUT_RDWR)
                }
            }
        }
        close(fd)
    }
}

private enum Socket {
    private static let io = DispatchQueue(label: "com.neosei.iroh.io", qos: .userInitiated, attributes: .concurrent)

    static func prepare(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
    }

    static func connectLoopback(port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        prepare(fd)
        // A small receive buffer lets the media server see a slow tunnel as its own socket backing up.
        var buffer: Int32 = 128 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in.loopback(port: port)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        if !ok { close(fd) }
        return ok ? fd : nil
    }

    /// Nil on error, empty at end of stream.
    static func read(_ fd: Int32) async -> Data? {
        await withCheckedContinuation { continuation in
            io.async {
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                let n = Darwin.read(fd, &buffer, buffer.count)
                continuation.resume(returning: n < 0 ? nil : Data(buffer.prefix(n)))
            }
        }
    }

    static func write(_ fd: Int32, _ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            io.async {
                let ok = data.withUnsafeBytes { raw in
                    var offset = 0
                    while offset < raw.count {
                        let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                        if n <= 0 { return false }
                        offset += n
                    }
                    return true
                }
                continuation.resume(returning: ok)
            }
        }
    }
}

private extension sockaddr_in {
    static func loopback(port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return addr
    }
}
