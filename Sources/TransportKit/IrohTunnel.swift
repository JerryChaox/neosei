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
    /// Our relay, the one every endpoint uses unless its user names their own, so it is each Mac's home relay
    /// and a dial can name it without first looking the Mac up through n0's DNS, which is slow or unreachable
    /// from mainland China. n0's discovery still finds a Mac whose home relay is another.
    public static let defaultRelayURL = URL(string: "https://relay-hk.neosei.app")!
    private static let relayQUICPort: UInt16 = 7842
    private static let relayURLKey = "neosei.iroh.relayURL"

    /// A relay the user runs themselves, in place of ours; nil for ours.
    public static var customRelayURL: URL? { UserDefaults.standard.url(forKey: relayURLKey) }
    static var relayURL: String { (customRelayURL ?? defaultRelayURL).absoluteString }

    private let lock = NSLock()
    // Guarded by `lock`.
    private var endpointTask: Task<Endpoint, Error>?
    private var servedPorts: Set<UInt16> = []
    private var proxies: [UInt16: DispatchSourceRead] = [:]
    private var streams = 0

    private let peers = Peers()

    /// Binds the endpoint once and returns its id. A Mac keeps one key so it is always dialled at the same id; an
    /// iPhone or iPad only dials out and takes a fresh one each launch.
    @discardableResult
    public func start() async throws -> String {
        let task = lock.withLock {
            if let endpointTask { return endpointTask }
            let task = Task { try await self.bindEndpoint() }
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

    private func bindEndpoint() async throws -> Endpoint {
        #if os(macOS)
        let secretKey: Data? = DeviceIdentity.irohSecretKey()
        #else
        let secretKey: Data? = nil
        #endif
        let relays = RelayMap.empty()
        // Port 7842 is iroh-relay's default for address discovery: a relay without it only loses that.
        try relays.insert(config: RelayConfig(url: Self.relayURL, quicPort: Self.relayQUICPort))
        let endpoint = try await Endpoint.bind(options: EndpointOptions(
            preset: presetN0(),
            secretKey: secretKey,
            alpns: [Self.alpn],
            relayMode: RelayMode.custom(map: relays)
        ))
        Task { await self.acceptLoop(endpoint) }
        irohLog.info("iroh endpoint \(endpoint.id(), privacy: .public) bound")
        Task {
            await endpoint.online()
            irohLog.info("iroh home relay \(endpoint.addr().relayUrl() ?? "none", privacy: .public)")
        }
        return endpoint
    }

    /// Moves to another relay (nil: ours). Connections on the old endpoint end and are dialled again; a Mac
    /// keeps its id, being bound to the same key.
    public func setRelay(_ url: URL?) {
        guard url != Self.customRelayURL else { return }
        UserDefaults.standard.set(url, forKey: Self.relayURLKey)
        // The new endpoint takes the old one's place at once, so quitting mid-way still closes the old one first.
        let rebound = lock.withLock { () -> Bool in
            guard let old = endpointTask else { return false }
            endpointTask = Task {
                await peers.reset()
                try? await old.value.close()
                return try await self.bindEndpoint()
            }
            return true
        }
        if rebound { Task { _ = try? await start() } }
    }

    /// Tells connected peers this end is gone, so they redial at once rather than after the idle timeout (~30 s).
    /// Waits up to a second, for the app quitting.
    public func closeBlocking() {
        guard let task = lock.withLock({ endpointTask }) else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            try? await task.value.close()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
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
        guard let connection = await peers.established(endpointID),
              let selected = connection.paths().first(where: \.isSelected) else { return nil }
        return (selected.isRelay, selected.rttMs)
    }

    private func forward(_ client: Int32, to endpointID: String, port: UInt16) async {
        // A connection to a Mac that has since restarted still looks open until it times out; only the missing
        // answer gives it away, so drop it and dial once more.
        for attempt in 0..<2 {
            var connection: Connection?
            do {
                let dialled = try await peers.connection(to: endpointID, via: endpoint())
                connection = dialled
                let (stream, answer) = try await Self.within(seconds: 3, abandon: { await Self.abandon($0.0) }) {
                    let stream = try await dialled.openBi()
                    do {
                        try await stream.send().writeAll(buf: Data([UInt8(port >> 8), UInt8(port & 0xFF)]))
                        return (stream, try await stream.recv().readExact(size: 1).first)
                    } catch {
                        await Self.abandon(stream)
                        throw error
                    }
                }
                guard answer == Self.reached else { break }
                await Splice.run(fd: client, stream: stream)
                return
            } catch {
                irohLog.error("iroh dial \(endpointID.prefix(10), privacy: .public):\(port) failed: \(error.localizedDescription, privacy: .public)")
                if attempt == 0, let connection { await peers.drop(connection, of: endpointID) }
            }
        }
        close(client)
    }

    private func endpoint() async throws -> Endpoint {
        if let task = lock.withLock({ endpointTask }) { return try await task.value }
        try await start()
        return try await endpoint()
    }

    // MARK: Serving

    /// The Mac's one-byte answer to a stream's port.
    private static let reached: UInt8 = 1
    private static let refused: UInt8 = 0
    /// Anyone who knows this Mac's id can open streams before any authentication, so how many it holds is capped:
    /// one who fills them shuts others out until authentication times out, but can't stall the Mac.
    private static let maxStreams = 32

    private static func abandon(_ stream: BiStream) async {
        try? await stream.send().reset(errorCode: 1)
        try? await stream.recv().stop(errorCode: 1)
    }

    /// Gives up on `operation` after `seconds`, leaving it to finish on its own (an iroh call can't be cancelled);
    /// what it returns that late goes to `abandon`.
    private static func within<T: Sendable>(
        seconds: Double,
        abandon: @escaping @Sendable (T) async -> Void,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            Task {
                do {
                    let value = try await operation()
                    if !once.resume(.success(value)) { await abandon(value) }
                } catch {
                    once.resume(.failure(error))
                }
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                once.resume(.failure(CancellationError()))
            }
        }
    }

    private func acceptLoop(_ endpoint: Endpoint) async {
        while let incoming = await endpoint.acceptNext() {
            Task {
                do {
                    let connection = try await incoming.accept().connect()
                    try connection.setMaxConcurrentBiStreams(count: 8)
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
        let admitted = lock.withLock {
            guard servedPorts.contains(port), streams < Self.maxStreams else { return false }
            streams += 1
            return true
        }
        guard admitted else {
            try? await stream.send().writeAll(buf: Data([Self.refused]))
            try? await stream.send().finish()
            return
        }
        defer { lock.withLock { streams -= 1 } }
        guard let fd = Socket.connectLoopback(port: port) else {
            try? await stream.send().writeAll(buf: Data([Self.refused]))
            try? await stream.send().finish()
            return
        }
        guard (try? await stream.send().writeAll(buf: Data([Self.reached]))) != nil else {
            close(fd)
            return
        }
        await Splice.run(fd: fd, stream: stream)
    }
}

/// One QUIC connection per Mac, shared by every stream to it and redialled once it has closed.
private actor Peers {
    private var dials: [String: Task<Connection, Error>] = [:]
    private var connections: [String: Connection] = [:]

    /// A small receive window keeps a slow path from queueing seconds of video in flight: the Mac's media socket
    /// backs up instead, and it sheds frames as it does on a slow LAN.
    private static let receiveWindow: UInt64 = 512 * 1024

    func connection(to endpointID: String, via endpoint: Endpoint) async throws -> Connection {
        if let connection = established(endpointID) { return connection }
        if let dial = dials[endpointID] { return try await dial.value }
        let dial = Task {
            let id = try EndpointId.fromString(s: endpointID)
            let connection = try await endpoint.connect(
                addr: EndpointAddr(id: id, relayUrl: IrohTunnel.relayURL, addresses: []),
                alpn: Data("neosei/tunnel/1".utf8)
            )
            try? connection.setReceiveWindow(count: Self.receiveWindow)
            return connection
        }
        dials[endpointID] = dial
        defer { if dials[endpointID] == dial { dials[endpointID] = nil } }
        let connection = try await dial.value
        connections[endpointID] = connection
        return connection
    }

    func reset() {
        dials = [:]
        connections = [:]
    }

    func established(_ endpointID: String) -> Connection? {
        guard let connection = connections[endpointID], connection.closeReason() == nil else { return nil }
        return connection
    }

    /// Stops handing out `connection` for new streams, unless a newer one has already replaced it. It isn't
    /// closed: streams still running on it carry on, and a dead one ends at its idle timeout.
    func drop(_ connection: Connection, of endpointID: String) {
        if connections[endpointID]?.stableId() == connection.stableId() { connections[endpointID] = nil }
    }
}

/// Resumes a continuation once, whichever of several tasks gets there first.
private final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    /// False when another task got there first.
    @discardableResult
    func resume(_ result: Result<T, Error>) -> Bool {
        guard let continuation = lock.withLock({
            defer { continuation = nil }
            return continuation
        }) else { return false }
        continuation.resume(with: result)
        return true
    }
}

/// Copies both ways between a loopback socket and a QUIC stream until both directions have ended.
private enum Splice {
    static func run(fd: Int32, stream: BiStream) async {
        let send = stream.send()
        let recv = stream.recv()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                while true {
                    guard let data = await Socket.read(fd) else {
                        try? await send.reset(errorCode: 1)
                        return
                    }
                    if data.isEmpty { break }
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
