import CryptoKit
import Testing
import Foundation
import Network
import SharedCore
@testable import TransportKit

@Test func controlAndMediaLoopback() async throws {
    // 1. Control TCP loopback
    let server = ControlServer()
    defer { server.stop() }

    let serverPort: UInt16 = try await withCheckedThrowingContinuation { cont in
        do {
            try server.start(port: 0, onReady: { port in
                cont.resume(returning: port)
            }, onAccept: { session in
                session.start(onMessage: { msg in
                    if case .hello(_, let name, let spec, let udpPort, _) = msg {
                        session.send(.welcome(protocolVersion: 1, hostName: "Echo-\(name)", activeDisplay: spec, mediaUDPPort: udpPort, tailscaleHosts: ["100.64.0.1"]))
                    }
                }, onClose: { _ in })
            })
        } catch {
            cont.resume(throwing: error)
        }
    }

    let spec = DisplaySpec(pixelWidth: 1180, pixelHeight: 2556, scale: 3.0, refreshRate: 60)
    let client = ControlClient.connect(host: "127.0.0.1", port: serverPort)
    defer { client.close() }

    let welcome: ControlMessage = try await withCheckedThrowingContinuation { cont in
        client.start(onReady: {
            client.send(.hello(protocolVersion: 1, clientName: "iPhone", display: spec, mediaUDPPort: 47911))
        }, onMessage: { msg in
            cont.resume(returning: msg)
        }, onClose: { _ in })
    }

    if case let .welcome(ver, hostName, activeDisplay, _, tsHosts, _, _, _) = welcome {
        #expect(ver == 1)
        #expect(hostName == "Echo-iPhone")
        #expect(activeDisplay == spec)
        #expect(tsHosts == ["100.64.0.1"])
    } else {
        Issue.record("Unexpected response: \(welcome)")
    }

    // 2. Media UDP fragmented frame loopback
    let receiver = MediaUDPReceiver()
    defer { receiver.stop() }

    let expectedPayload = Data((0..<12_000).map { UInt8($0 & 0xFF) })
    let frameBox = LockedBox<MediaReassembler.AssembledFrame>()

    let udpPort: UInt16 = try await withCheckedThrowingContinuation { cont in
        do {
            try receiver.start(port: 0, onReady: { port in
                cont.resume(returning: port)
            }, onFrame: { frame in
                frameBox.set(frame)
            })
        } catch {
            cont.resume(throwing: error)
        }
    }

    let sender = MediaUDPSender(host: "127.0.0.1", port: udpPort)
    defer { sender.stop() }
    try await Task.sleep(nanoseconds: 50_000_000)
    sender.sendFrame(payload: expectedPayload, kind: .video, flags: [.keyframe], timestampUs: 999_001)

    for _ in 0..<40 {
        if frameBox.get() != nil { break }
        try await Task.sleep(nanoseconds: 25_000_000)
    }

    let received = try #require(frameBox.get())
    #expect(received.payload == expectedPayload)
    #expect(received.flags.contains(.keyframe))
    #expect(received.timestampUs == 999_001)
}

@Test func v11ControlMessagesRoundTrip() throws {
    let spec = DisplaySpec(pixelWidth: 1180, pixelHeight: 2556, scale: 3.0, refreshRate: 60)
    let messages: [ControlMessage] = [
        .input(.systemGesture(.missionControl)),
        .input(.systemGesture(.spaceLeft)),
        .input(.systemGesture(.spaceRight)),
        .input(.systemGesture(.appExpose)),
        .powerAction(.lock),
        .powerAction(.setKeepAwakeOff),
        .unlockSession(password: "hunter2"),
        .hostState(isLocked: true, keepAwake: false, macAddress: "aa:bb:cc:dd:ee:ff"),
        .hostState(isLocked: false, keepAwake: true, macAddress: nil),
        .welcome(protocolVersion: 1, hostName: "Mac mini", activeDisplay: spec, mediaUDPPort: 47911, tailscaleHosts: ["100.64.0.1"], macAddress: "aa:bb:cc:dd:ee:ff"),
        .welcome(protocolVersion: 1, hostName: "Mac mini", activeDisplay: spec, mediaUDPPort: 47911)
    ]
    for msg in messages {
        let decoded = try ControlFraming.decodePayload(try JSONEncoder().encode(msg))
        #expect(decoded == msg)
    }
}

/// A v1.0 host's `.welcome` has no `macAddress` or iroh keys; a newer client must still decode it.
@Test func welcomeFromV10HostDecodesWithoutMacAddress() throws {
    let spec = DisplaySpec(pixelWidth: 1180, pixelHeight: 2556, scale: 3.0, refreshRate: 60)
    let v16 = ControlMessage.welcome(
        protocolVersion: 1,
        hostName: "Mac mini",
        activeDisplay: spec,
        mediaUDPPort: 47911,
        tailscaleHosts: ["100.64.0.1"],
        macAddress: "aa:bb:cc:dd:ee:ff",
        irohEndpointID: "endpoint123",
        irohRelayURL: "https://relay-hk.neosei.app/"
    )
    let roundTrip = try ControlFraming.decodePayload(try JSONEncoder().encode(v16))
    #expect(roundTrip == v16)

    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(v16)) as? [String: [String: Any]])
    #expect(json["welcome"]?.removeValue(forKey: "macAddress") != nil)
    #expect(json["welcome"]?.removeValue(forKey: "irohEndpointID") != nil)
    #expect(json["welcome"]?.removeValue(forKey: "irohRelayURL") != nil)

    let decoded = try ControlFraming.decodePayload(JSONSerialization.data(withJSONObject: json))
    #expect(decoded == .welcome(protocolVersion: 1, hostName: "Mac mini", activeDisplay: spec, mediaUDPPort: 47911, tailscaleHosts: ["100.64.0.1"]))
}

// MARK: - Framing & wire values

/// A receiver closes the connection on a frame over the limit, so the sender must refuse to build one.
@Test func controlFramingRefusesFramesOverTheReceiveLimit() throws {
    let oversized = ControlMessage.clipboard(text: String(repeating: "a", count: ControlFraming.maxFrameBytes))
    #expect(throws: ControlFramingError.self) { try ControlFraming.encode(oversized) }

    let frame = try ControlFraming.encode(.clipboard(text: "ok"))
    let length = frame.prefix(4).reduce(0) { $0 << 8 | Int($1) }
    #expect(length == frame.count - 4)
    #expect(try ControlFraming.decodePayload(frame.dropFirst(4)) == .clipboard(text: "ok"))
}

@Test func displaySpecSanitizedClampsWireValues() {
    let hostile = DisplaySpec(pixelWidth: -4, pixelHeight: 1_000_000, scale: 2, refreshRate: 0).sanitized
    #expect(hostile.pixelWidth == DisplaySpec.pixelRange.lowerBound)
    #expect(hostile.pixelHeight == DisplaySpec.pixelRange.upperBound)
    #expect(hostile.refreshRate == DisplaySpec.refreshRateRange.lowerBound)

    let iPhone = DisplaySpec(pixelWidth: 1180, pixelHeight: 2556, scale: 3.0, refreshRate: 120)
    #expect(iPhone.sanitized == iPhone)
}

/// A datagram claiming a different fragment count than its frame used to index past the frame's chunks.
@Test func reassemblerIgnoresInconsistentFragmentCount() throws {
    let payload = Data((0..<2000).map { UInt8($0 & 0xFF) })
    let packets = MediaPacketizer.fragment(payload: payload, kind: .video, flags: [], frameSeq: 7, timestampUs: 1)
    #expect(packets.count == 2)
    let rogue = MediaPacketHeader(kind: .video, flags: [], frameSeq: 7, fragIndex: 5, fragCount: 9, timestampUs: 1, payloadLength: 1)
        .serialize() + Data([0xFF])

    let reassembler = MediaReassembler()
    #expect(reassembler.ingest(packets[0]) == nil)
    #expect(reassembler.ingest(rogue) == nil)
    #expect(try #require(reassembler.ingest(packets[1])).payload == payload)
}

@Test func bonjourTXTCarriesMacAddressAndIrohHints() {
    let service = ControlServer.makeService(
        serviceName: "Mac mini",
        hostID: "abcd",
        lanIPv4: "192.168.1.9",
        tailscaleHosts: ["100.64.0.1", ""],
        macAddress: "aa:bb:cc:dd:ee:ff",
        irohEndpointID: "ep999",
        irohRelayURL: "https://aps1-1.relay.n0.iroh.link/"
    )
    #expect(service.txtRecordObject?["mac"] == "aa:bb:cc:dd:ee:ff")
    #expect(service.txtRecordObject?["ip4"] == "192.168.1.9")
    #expect(service.txtRecordObject?["ts"] == "100.64.0.1")
    #expect(service.txtRecordObject?["iroh"] == "ep999")
    #expect(service.txtRecordObject?["irohRelay"] == "https://aps1-1.relay.n0.iroh.link/")

    let withoutOptional = ControlServer.makeService(serviceName: "Mac mini", hostID: "abcd", lanIPv4: nil, tailscaleHosts: [], macAddress: nil)
    #expect(withoutOptional.txtRecordObject?["mac"] == nil)
    #expect(withoutOptional.txtRecordObject?["iroh"] == nil)
    #expect(withoutOptional.txtRecordObject?["irohRelay"] == nil)
}

// MARK: - Backpressure

@Test func backpressureGateShedsEverythingUntilAKeyframe() {
    var gate = MediaBackpressureGate()
    #expect(gate.admit(kind: .video, flags: [.config]) == .send)
    #expect(gate.admit(kind: .video, flags: [.keyframe]) == .send)
    #expect(gate.admit(kind: .video, flags: []) == .send)
    #expect(gate.admit(kind: .video, flags: []) == .send)
    // The socket is backed up: this frame is shed, which breaks the reference chain.
    #expect(gate.admit(kind: .video, flags: []) == .shedCongested)

    // One of the two leaves; there is room again, but the next frame references the shed one.
    let drainedAfterFirst = gate.interFrameSent()
    #expect(!drainedAfterFirst)
    #expect(gate.admit(kind: .video, flags: []) == .shedUntilKeyframe)

    // The backlog drains: ask the encoder for a keyframe, once.
    let drainedAfterSecond = gate.interFrameSent()
    let askedAgain = gate.interFrameSent()
    #expect(drainedAfterSecond)
    #expect(!askedAgain)
    #expect(gate.admit(kind: .video, flags: []) == .shedUntilKeyframe)

    #expect(gate.admit(kind: .video, flags: [.config]) == .send)
    #expect(gate.admit(kind: .video, flags: [.keyframe]) == .send)
    #expect(gate.admit(kind: .video, flags: []) == .send)
}

/// Audio used to count as video backlog, so a burst of audio packets could shed a video frame.
@Test func backpressureGateNeverCountsAudioOrShedsIt() {
    var gate = MediaBackpressureGate()
    for _ in 0..<10 {
        #expect(gate.admit(kind: .audio, flags: [.audioAAC]) == .send)
    }
    #expect(gate.admit(kind: .video, flags: []) == .send)
    #expect(gate.admit(kind: .video, flags: []) == .send)
    #expect(gate.admit(kind: .video, flags: []) == .shedCongested)
    #expect(gate.admit(kind: .audio, flags: [.audioAAC]) == .send)
    #expect(gate.admit(kind: .video, flags: [.keyframe]) == .send)
}

// MARK: - Sessions

private func cipherPair() throws -> (host: SessionCipher, client: SessionCipher) {
    let hostKey = Curve25519.KeyAgreement.PrivateKey()
    let clientKey = Curve25519.KeyAgreement.PrivateKey()
    let salt = Data((0..<32).map { UInt8($0) })
    return (
        SessionCipher(sharedSecret: try hostKey.sharedSecretFromKeyAgreement(with: clientKey.publicKey), salt: salt, isHost: true),
        SessionCipher(sharedSecret: try clientKey.sharedSecretFromKeyAgreement(with: hostKey.publicKey), salt: salt, isHost: false)
    )
}

private func startServer(_ server: ControlServer, onAccept: @escaping @Sendable (ControlSession) -> Void) async throws -> UInt16 {
    try await withCheckedThrowingContinuation { cont in
        do {
            try server.start(port: 0, onReady: { cont.resume(returning: $0) }, onAccept: onAccept)
        } catch {
            cont.resume(throwing: error)
        }
    }
}

private func waitUntil(_ condition: @Sendable () -> Bool) async throws {
    for _ in 0..<200 where !condition() {
        try await Task.sleep(nanoseconds: 10_000_000)
    }
}

@Test func sessionCipherRejectsReplayedAndReorderedFrames() throws {
    let (host, client) = try cipherPair()
    let first = try client.seal(Data("first".utf8))
    let second = try client.seal(Data("second".utf8))
    #expect(try host.open(second) == Data("second".utf8))
    #expect(throws: (any Error).self) { try host.open(second) }
    #expect(throws: (any Error).self) { try host.open(first) }
}

/// `close()` cancels the connection along with anything just sent; a goodbye has to go out first.
@Test func closeAfterSendingDeliversTheFinalMessage() async throws {
    let server = ControlServer()
    defer { server.stop() }
    let port = try await startServer(server) { session in
        session.start(
            onReady: { session.close(afterSending: .bye(reason: "Taken over by iPad")) },
            onMessage: { _ in },
            onClose: { _ in }
        )
    }

    let received = LockedBox<ControlMessage>()
    let closed = LockedBox<Bool>()
    let client = ControlClient.connect(host: "127.0.0.1", port: port)
    client.start(onMessage: { received.set($0) }, onClose: { _ in closed.set(true) })
    try await waitUntil { closed.get() == true }

    #expect(received.get() == .bye(reason: "Taken over by iPad"))
    #expect(closed.get() == true)
}

/// `close()` racing the connection's own teardown used to report the close twice.
@Test func concurrentCloseReportsOnce() async throws {
    let server = ControlServer()
    defer { server.stop() }
    let port = try await startServer(server) { session in
        session.start(onMessage: { _ in }, onClose: { _ in })
    }

    let ready = LockedBox<Bool>()
    let closes = Counter()
    let client = ControlClient.connect(host: "127.0.0.1", port: port)
    client.start(onReady: { ready.set(true) }, onMessage: { _ in }, onClose: { _ in closes.increment() })
    try await waitUntil { ready.get() == true }

    DispatchQueue.concurrentPerform(iterations: 16) { _ in client.close() }
    try await Task.sleep(nanoseconds: 100_000_000)
    #expect(closes.value == 1)
    client.send(.requestIDR) // After the close: must be a no-op, not a crash.
}

/// A listener can stop accepting while the kernel still completes handshakes for it, so only a greeting counts.
@Test func selfCheckNeedsAGreetingAndRestartKeepsSessions() async throws {
    let greets = LockedBox<Bool>()
    let accepted = LockedBox<ControlSession>()
    let server = ControlServer()
    defer { server.stop() }
    let port = try await startServer(server) { session in
        guard greets.get() == true else { return }
        accepted.set(session)
        session.start(onReady: { session.send(.requestIDR) }, onMessage: { _ in }, onClose: { _ in })
    }
    #expect(await ControlClient.isHostAnswering(port: port, timeout: .milliseconds(300)) == false)

    greets.set(true)
    #expect(await ControlClient.isHostAnswering(port: port, timeout: .seconds(5)))

    let received = Counter()
    let client = ControlClient.connect(host: "127.0.0.1", port: port)
    defer { client.close() }
    client.start(onMessage: { _ in received.increment() }, onClose: { _ in })
    try await waitUntil { received.value == 1 }
    let surviving = try #require(accepted.get())

    server.restart()
    try await Task.sleep(for: .seconds(3))
    let newPort = try #require(server.boundPort)
    #expect(await ControlClient.isHostAnswering(port: newPort, timeout: .seconds(5)))
    surviving.send(.requestIDR)
    try await waitUntil { received.value == 2 }
    #expect(received.value == 2)
}

/// Sealing and sending were separate steps, so two threads could put frames on the wire out of counter order
/// and the receiver discarded the late one as a replay.
@Test func concurrentEncryptedSendsAllArrive() async throws {
    let (hostCipher, clientCipher) = try cipherPair()
    let nonces = NonceSet()
    let accepted = LockedBox<ControlSession>() // A session lives only as long as its owner holds it.
    let server = ControlServer()
    defer { server.stop() }
    let port = try await startServer(server) { session in
        accepted.set(session)
        session.enableEncryption(tx: hostCipher, rx: hostCipher)
        session.start(onMessage: { message in
            if case let .ping(nonce, _) = message { nonces.insert(nonce) }
        }, onClose: { _ in })
    }

    let ready = LockedBox<Bool>()
    let client = ControlClient.connect(host: "127.0.0.1", port: port)
    defer { client.close() }
    client.enableEncryption(tx: clientCipher, rx: clientCipher)
    client.start(onReady: { ready.set(true) }, onMessage: { _ in }, onClose: { _ in })
    try await waitUntil { ready.get() == true }

    let total = 400
    DispatchQueue.concurrentPerform(iterations: total) { index in
        client.send(.ping(nonce: UInt64(index), sentAtUs: 0))
    }
    try await waitUntil { nonces.count == total }
    #expect(nonces.count == total)
}

@Test func mediaEOFReportsOnceAndReplacementReceivesKeyframe() async throws {
    let (hostCipher, clientCipher) = try cipherPair()
    let server = MediaStreamServer()
    defer { server.stop() }
    server.setCipher(hostCipher)
    let accepts = Counter()
    try server.start(port: 0, onClientConnected: { accepts.increment() })
    try await waitUntil { server.boundPort != nil }
    let port = try #require(server.boundPort)
    let closes = Counter()
    let first = MediaStreamClient(host: "127.0.0.1", port: port, cipher: clientCipher)
    defer { first.stop() }
    let frames = FrameLog()
    first.start(onClose: { closes.increment() }, onFrame: { frames.append($0) })
    try await waitUntil { accepts.value == 1 }
    try #require(accepts.value == 1)
    server.sendFrame(payload: Data([1]), kind: .video, flags: [], timestampUs: 1)
    try await waitUntil { frames.all.count == 1 }
    try #require(frames.all.count == 1)
    server.closeClient()
    try await waitUntil { closes.value == 1 }
    #expect(closes.value == 1)

    let replacement = MediaStreamClient(host: "127.0.0.1", port: port, cipher: clientCipher)
    replacement.start(onClose: { closes.increment() }, onFrame: { frames.append($0) })
    try await waitUntil { accepts.value == 2 }
    server.sendFrame(payload: Data([2]), kind: .video, flags: [.keyframe], timestampUs: 2)
    try await waitUntil { frames.all.count == 2 }
    #expect(frames.all.map(\.payload) == [Data([1]), Data([2])])
    #expect(frames.all.last?.flags.contains(.keyframe) == true)
    replacement.stop()
    server.closeClient()
    #expect(closes.value == 1)
}

@Test func unreadableEncryptedMediaReportsCloseWithoutDeliveringFrames() async throws {
    let server = MediaStreamServer()
    defer { server.stop() }
    let accepts = Counter()
    try server.start(port: 0, onClientConnected: { accepts.increment() })
    try await waitUntil { server.boundPort != nil }
    let port = try #require(server.boundPort)
    let client = MediaStreamClient(host: "127.0.0.1", port: port, cipher: try cipherPair().client)
    defer { client.stop() }
    let closes = Counter()
    client.start(onClose: { closes.increment() }, onFrame: { _ in Issue.record("Invalid media delivered") })
    try await waitUntil { accepts.value == 1 }
    server.sendFrame(payload: Data([1]), kind: .video, flags: [], timestampUs: 1)
    try await waitUntil { closes.value == 1 }
    #expect(closes.value == 1)
}

@Test func encryptedMediaStreamLoopback() async throws {
    let (hostCipher, clientCipher) = try cipherPair()
    let connected = LockedBox<Bool>()
    let server = MediaStreamServer()
    defer { server.stop() }
    server.setCipher(hostCipher)
    try server.start(port: 0, onClientConnected: { connected.set(true) })
    try await waitUntil { server.boundPort != nil }
    let port = try #require(server.boundPort)

    let frames = FrameLog()
    let client = MediaStreamClient(host: "127.0.0.1", port: port, cipher: clientCipher)
    defer { client.stop() }
    client.start(onFrame: { frames.append($0) })
    try await waitUntil { connected.get() == true }

    let key = Data((0..<50_000).map { UInt8($0 & 0xFF) })
    server.sendFrame(payload: Data([1, 2, 3]), kind: .video, flags: [.config], timestampUs: 10)
    server.sendFrame(payload: key, kind: .video, flags: [.keyframe], timestampUs: 10)
    server.sendFrame(payload: Data([4, 5]), kind: .video, flags: [], timestampUs: 20)
    server.sendFrame(payload: Data([6]), kind: .audio, flags: [.audioAAC], timestampUs: 21)
    try await waitUntil { frames.all.count == 4 }

    let received = frames.all
    try #require(received.count == 4)
    #expect(received.map(\.payload) == [Data([1, 2, 3]), key, Data([4, 5]), Data([6])])
    #expect(received.map(\.kind) == [.video, .video, .video, .audio])
    #expect(received.map(\.timestampUs) == [10, 10, 20, 21])
    #expect(received[0].flags.contains(.config) && received[1].flags.contains(.keyframe) && received[3].flags.contains(.audioAAC))
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private final class NonceSet: @unchecked Sendable {
    private let lock = NSLock()
    private var nonces: Set<UInt64> = []
    func insert(_ nonce: UInt64) { lock.withLock { _ = nonces.insert(nonce) } }
    var count: Int { lock.withLock { nonces.count } }
}

private final class FrameLog: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [MediaReassembler.AssembledFrame] = []
    func append(_ frame: MediaReassembler.AssembledFrame) { lock.withLock { frames.append(frame) } }
    var all: [MediaReassembler.AssembledFrame] { lock.withLock { frames } }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
}

@Test func audioJitterTargetFollowsLateArrivals() {
    var jitter = AudioJitterEstimator()
    let packet = 1024.0 / 48_000
    var now = 100.0
    for i in 0..<50 { jitter.record(timestamp: Double(i) * packet, arrival: now + Double(i) * packet) }
    #expect(jitter.target == AudioJitterEstimator.floor)

    now += 0.12 // one packet 120 ms late
    jitter.record(timestamp: 50 * packet, arrival: now + 50 * packet)
    #expect(abs(jitter.target - 0.135) < 0.001)

    now -= 0.12 // steady again; the late one ages out of the window
    for i in 51..<1000 { jitter.record(timestamp: Double(i) * packet, arrival: now + Double(i) * packet) }
    #expect(jitter.target == AudioJitterEstimator.floor)
}

// MARK: - iroh Multi-Relay Routing & Hints

@Test func irohRuntimeProvidesLiveN0ProductionRelays() {
    let configs = IrohRelayPolicy.n0ProductionRelayConfigs()
    #expect(!configs.isEmpty)
    for config in configs {
        let probe = IrohRelayPolicy.probeURL(for: config.url)
        #expect(probe != nil)
        #expect(probe?.path == "/ping")
        #expect(probe?.host()?.hasSuffix(".") == false)
    }
}

@Test func irohRelayPolicySelectsOptimalRelaysWithoutLeakingGlobalTrafficToHK() {
    let hk = IrohRelayPolicy.hkRelayURL
    let custom = URL(string: "https://relay.selfhosted.example")!

    // Custom relay overrides everything.
    #expect(IrohRelayPolicy.select(customRelayURL: custom, n0RTTsMs: [15], hkRTTMs: 10) == .customOnly(custom))
    #expect(IrohRelayPolicy.select(customRelayURL: custom, n0RTTsMs: [], hkRTTMs: nil) == .customOnly(custom))

    // US / EU / Singapore users stay purely on n0.
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [22, 95, 160], hkRTTMs: 210) == .n0Only)
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [12, 170, 220], hkRTTMs: 40) == .n0Only)

    // Fast APAC (e.g. Tokyo / Seoul) stays on n0 when best n0 <= 90ms, protecting HK capacity.
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [68, 130], hkRTTMs: 45) == .n0Only)

    // Mainland China with n0 blocked/unreachable uses HK directly for instant startup.
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [], hkRTTMs: 38) == .hkOnly(hk))

    // Mainland China / APAC edge where n0 is slow (>90ms) and HK is dramatically faster uses n0+HK.
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [180, 250], hkRTTMs: 35) == .n0WithHK(hk))

    // Margin & ratio guards prevent unnecessary HK usage when n0 is only marginally slower.
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [105], hkRTTMs: 75) == .n0Only)
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [150], hkRTTMs: 104) == .n0Only)

    // HK down, n0 up -> n0Only. Both offline -> n0WithHK recovery map.
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [180], hkRTTMs: nil) == .n0Only)
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [], hkRTTMs: nil) == .n0WithHK(hk))
}

@Test func irohCrossRelayDialHintAndDiscoveryFallback() {
    let hk = IrohRelayPolicy.hkRelayURL
    let custom = URL(string: "https://relay.selfhosted.example")!

    // Custom relay always dials custom relay and disables n0 discovery fallback.
    let customHint = IrohRelayPolicy.dialRelayHint(
        customRelayURL: custom,
        peerRelayHint: "https://use1-1.relay.n0.iroh.link/",
        localSelection: .customOnly(custom)
    )
    #expect(customHint == custom.absoluteString)
    #expect(!IrohRelayPolicy.shouldFallbackToDiscovery(customRelayURL: custom, initialRelayHint: customHint))

    // Known peer relay hint is respected across different home relays, with n0 discovery fallback if stale.
    let crossHint = IrohRelayPolicy.dialRelayHint(
        customRelayURL: nil,
        peerRelayHint: "https://use1-1.relay.n0.iroh.link/",
        localSelection: .hkOnly(hk)
    )
    #expect(crossHint == "https://use1-1.relay.n0.iroh.link/")
    #expect(IrohRelayPolicy.shouldFallbackToDiscovery(customRelayURL: nil, initialRelayHint: crossHint))

    // Without peer hint: HK-only (China) hints HK for legacy Macs / DNS-blocked networks; n0 modes use pure discovery.
    let cnDefault = IrohRelayPolicy.dialRelayHint(customRelayURL: nil, peerRelayHint: nil, localSelection: .hkOnly(hk))
    #expect(cnDefault == hk.absoluteString)
    #expect(IrohRelayPolicy.shouldFallbackToDiscovery(customRelayURL: nil, initialRelayHint: cnDefault))

    let globalDefault = IrohRelayPolicy.dialRelayHint(customRelayURL: nil, peerRelayHint: nil, localSelection: .n0Only)
    #expect(globalDefault == nil)
    #expect(!IrohRelayPolicy.shouldFallbackToDiscovery(customRelayURL: nil, initialRelayHint: globalDefault))
}

@Test func irohTunnelHintsAndNonIrohIncomingPath() {
    let tunnel = IrohTunnel.shared
    tunnel.rememberRelayHint("https://use1-1.relay.n0.iroh.link/", for: "test-peer-id")
    #expect(tunnel.relayHint(for: "test-peer-id") == "https://use1-1.relay.n0.iroh.link/")
    // Invalid or empty relay strings do not overwrite a valid hint.
    tunnel.rememberRelayHint("not-a-url", for: "test-peer-id")
    #expect(tunnel.relayHint(for: "test-peer-id") == "https://use1-1.relay.n0.iroh.link/")
    // Non-iroh endpoints report nil (direct non-iroh transport).
    #expect(tunnel.incomingPath(forLocalEndpoint: "192.168.1.50:54321") == nil)
    #expect(tunnel.incomingPath(forLocalEndpoint: nil) == nil)
}

@Test func irohTunnelDisableStopsProxyingAndStart() async {
    let tunnel = IrohTunnel.shared
    let original = IrohTunnel.isEnabled
    defer { tunnel.setEnabled(original) }

    tunnel.setEnabled(false)
    #expect(!IrohTunnel.isEnabled)
    #expect(tunnel.openProxy(endpointID: "test-peer-id", port: 47910) == nil)
    do {
        _ = try await tunnel.start()
        Issue.record("Expected IrohTunnel.start() to throw when disabled")
    } catch {
        // Expected disabled error.
    }

    tunnel.setEnabled(true)
    #expect(IrohTunnel.isEnabled)
}

// MARK: - Clash Fake-IP & System/Embedded Tailscale Route Policy

@Test func irohFakeIPDetectionCoversRFC2544AndMappedV6() {
    #expect(IrohRelayPolicy.isFakeIP("198.18.0.1"))
    #expect(IrohRelayPolicy.isFakeIP("198.18.10.167"))
    #expect(IrohRelayPolicy.isFakeIP("198.19.255.254"))
    #expect(IrohRelayPolicy.isFakeIP("198.18.11.16:443"))
    #expect(IrohRelayPolicy.isFakeIP("::ffff:198.18.0.1"))
    #expect(IrohRelayPolicy.isFakeIP("[::ffff:198.19.1.2]:443"))

    #expect(!IrohRelayPolicy.isFakeIP("198.17.255.255"))
    #expect(!IrohRelayPolicy.isFakeIP("198.20.0.1"))
    #expect(!IrohRelayPolicy.isFakeIP("100.75.204.89"))
    #expect(!IrohRelayPolicy.isFakeIP("192.168.1.22"))
    #expect(!IrohRelayPolicy.isFakeIP("1.1.1.1"))
    #expect(!IrohRelayPolicy.isFakeIP(nil))
    #expect(!IrohRelayPolicy.isFakeIP(""))
}

@Test func irohRelayPolicyPreservesHKUnderFakeIPTUNWithoutAffectingDirectUsers() {
    let hk = IrohRelayPolicy.hkRelayURL
    let custom = URL(string: "https://relay.selfhosted.example")!

    // Under Clash/Surge Fake-IP TUN, proxy-distorted n0 RTTs (even < 90ms or faster than HK) must NOT strip HK.
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [25, 60], hkRTTMs: 120, isFakeIPProxied: true) == .n0WithHK(hk))
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [620, 730], hkRTTMs: 970, isFakeIPProxied: true) == .n0WithHK(hk))
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [], hkRTTMs: 120, isFakeIPProxied: true) == .hkOnly(hk))
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [], hkRTTMs: nil, isFakeIPProxied: true) == .n0WithHK(hk))
    // If HK explicitly failed while n0 succeeded, still fall back to n0Only.
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [120], hkRTTMs: nil, isFakeIPProxied: true) == .n0Only)
    // Custom relay still wins unconditionally.
    #expect(IrohRelayPolicy.select(customRelayURL: custom, n0RTTsMs: [25], hkRTTMs: 120, isFakeIPProxied: true) == .customOnly(custom))

    // Non-Fake-IP global users remain strictly .n0Only with zero HK traffic.
    #expect(IrohRelayPolicy.select(customRelayURL: nil, n0RTTsMs: [25, 60], hkRTTMs: 120, isFakeIPProxied: false) == .n0Only)
}

@Test func routeDialPolicyPreventsEmbeddedTsnetFromShadowingSystemTailscale() {
    // Both System Tailscale and Embedded tsnet running, target NOT in embedded peers (e.g. shared to system node only):
    // must dial System Tailscale directly, never trapped in tsnet.
    #expect(
        RouteDialPolicy.tailscaleTransports(
            hasSystemInterface: true,
            embeddedRunning: true,
            embeddedHasPeer: false,
            embeddedPeersLoaded: true
        ) == [.system]
    )

    // Both running and target IS in embedded peers (or peer list not loaded yet): System Tailscale first, embedded second.
    #expect(
        RouteDialPolicy.tailscaleTransports(
            hasSystemInterface: true,
            embeddedRunning: true,
            embeddedHasPeer: true,
            embeddedPeersLoaded: true
        ) == [.system, .embedded]
    )
    #expect(
        RouteDialPolicy.tailscaleTransports(
            hasSystemInterface: true,
            embeddedRunning: true,
            embeddedHasPeer: false,
            embeddedPeersLoaded: false
        ) == [.system, .embedded]
    )

    // iOS with Clash holding the VPN slot (no system Tailscale interface, embedded running): use embedded tsnet.
    #expect(
        RouteDialPolicy.tailscaleTransports(
            hasSystemInterface: false,
            embeddedRunning: true,
            embeddedHasPeer: false,
            embeddedPeersLoaded: true
        ) == [.embedded]
    )

    // Neither embedded nor system interface detected: fall back to direct OS dial.
    #expect(
        RouteDialPolicy.tailscaleTransports(
            hasSystemInterface: false,
            embeddedRunning: false,
            embeddedHasPeer: false,
            embeddedPeersLoaded: false
        ) == [.system]
    )
}

@Test func routeDialPolicyYieldsRelayedIrohToActiveTailscaleOnlyWhenApplicable() {
    let relayed = IrohPathInfo(isRelayed: true, rttMs: 320)
    let direct = IrohPathInfo(isRelayed: false, rttMs: 28)

    // No local Tailscale stack or no Tailscale candidate -> zero delay for iroh.
    #expect(!RouteDialPolicy.shouldYieldIrohToTailscale(hasTailscaleCandidate: true, hasLocalTailscaleStack: false, cachedIrohPath: relayed))
    #expect(!RouteDialPolicy.shouldYieldIrohToTailscale(hasTailscaleCandidate: false, hasLocalTailscaleStack: true, cachedIrohPath: relayed))

    // Confirmed Direct iroh -> races alongside Tailscale with zero delay.
    #expect(!RouteDialPolicy.shouldYieldIrohToTailscale(hasTailscaleCandidate: true, hasLocalTailscaleStack: true, cachedIrohPath: direct))

    // Relayed or unverified iroh with an active Tailscale stack + candidate -> yields head-start to Tailscale.
    #expect(RouteDialPolicy.shouldYieldIrohToTailscale(hasTailscaleCandidate: true, hasLocalTailscaleStack: true, cachedIrohPath: relayed))
    #expect(RouteDialPolicy.shouldYieldIrohToTailscale(hasTailscaleCandidate: true, hasLocalTailscaleStack: true, cachedIrohPath: nil))
}

// MARK: - Multi-Address Pairing Invite Codec

@Test func pairingInviteCodecRoundTripsMultiAddressWithRelayHintAndStaysLegacyCompatible() {
    let irohHost = "81b905c6b7e0fdc611a8560db2b6282305d50f38e8834bd2fdc561836f1f996a.iroh"
    let encoded = PairingInviteCodec.encode(
        addresses: ["100.75.204.89", "192.168.1.60", irohHost, "100.75.204.89"],
        irohRelayURL: "https://relay-hk.neosei.app/",
        code: "797606"
    )
    #expect(encoded == "100.75.204.89 192.168.1.60 \(irohHost) relay=https://relay-hk.neosei.app/ 797606")

    // Older clients split on whitespace and take the first non-code token + 6-digit code.
    let legacyTokens = encoded.split(whereSeparator: \.isWhitespace).map(String.init)
    #expect(legacyTokens.first == "100.75.204.89")
    #expect(legacyTokens.last == "797606")

    let parsed = PairingInviteCodec.parse(encoded)
    #expect(parsed == PairingInvitePayload(
        addresses: ["100.75.204.89", "192.168.1.60", irohHost],
        irohRelayURL: "https://relay-hk.neosei.app/",
        code: "797606"
    ))
    #expect(parsed.primaryAddress == "100.75.204.89")
}

@Test func pairingInviteCodecOmitsRelayWithoutIrohAndHandlesLegacyAndInlineFormats() {
    // No iroh address -> relay hint is omitted.
    let noIroh = PairingInviteCodec.encode(
        addresses: ["100.75.204.89", "192.168.1.60"],
        irohRelayURL: "https://relay-hk.neosei.app/",
        code: "123456"
    )
    #expect(noIroh == "100.75.204.89 192.168.1.60 123456")

    // Legacy single-address invite.
    #expect(PairingInviteCodec.parse("100.75.204.89 123456") == PairingInvitePayload(
        addresses: ["100.75.204.89"],
        irohRelayURL: nil,
        code: "123456"
    ))

    // Split 6-digit code alone must NOT treat the two halves as addresses.
    #expect(PairingInviteCodec.parse("797 606") == PairingInvitePayload(
        addresses: [],
        irohRelayURL: nil,
        code: "797606"
    ))

    // Inline query relay hint (`<id>.iroh?relay=...`).
    let irohHost = "81b905c6b7e0fdc611a8560db2b6282305d50f38e8834bd2fdc561836f1f996a.iroh"
    #expect(PairingInviteCodec.parse("\(irohHost)?relay=https://relay-hk.neosei.app/ 654321") == PairingInvitePayload(
        addresses: [irohHost],
        irohRelayURL: "https://relay-hk.neosei.app/",
        code: "654321"
    ))
}

@Test func pairingInviteCodecStrictClipboardAcceptsValidHostsAndRejectsProseOrFakeIP() {
    let irohHost = "81b905c6b7e0fdc611a8560db2b6282305d50f38e8834bd2fdc561836f1f996a.iroh"

    // Multi-route invite, single IP, MagicDNS, .local, and bare .iroh are all accepted.
    #expect(PairingInviteCodec.parseClipboard("100.75.204.89 192.168.1.60 \(irohHost) relay=https://relay-hk.neosei.app/ 797606") == PairingInvitePayload(
        addresses: ["100.75.204.89", "192.168.1.60", irohHost],
        irohRelayURL: "https://relay-hk.neosei.app/",
        code: "797606"
    ))
    #expect(PairingInviteCodec.parseClipboard("100.75.204.89")?.addresses == ["100.75.204.89"])
    #expect(PairingInviteCodec.parseClipboard("macmini.tail34a5a3.ts.net")?.addresses == ["macmini.tail34a5a3.ts.net"])
    #expect(PairingInviteCodec.parseClipboard("macmini.local")?.addresses == ["macmini.local"])
    #expect(PairingInviteCodec.parseClipboard(irohHost)?.addresses == [irohHost])

    // Random text, web URLs, code-only, loopback, and Clash Fake-IP must NOT auto-fill.
    #expect(PairingInviteCodec.parseClipboard("hello world") == nil)
    #expect(PairingInviteCodec.parseClipboard("https://github.com/JerryChaox/neosei") == nil)
    #expect(PairingInviteCodec.parseClipboard("797606") == nil)
    #expect(PairingInviteCodec.parseClipboard("127.0.0.1") == nil)
    #expect(PairingInviteCodec.parseClipboard("198.18.0.1") == nil)
    #expect(PairingInviteCodec.parseClipboard("nothex.iroh") == nil)
    #expect(PairingInviteCodec.parseClipboard("check 100.75.204.89 later") == nil)
}

// MARK: - iCloud Relay-Free Discovery & Direct P2P Hints

@Test func cloudMacAndIrohMacDirectAddressesRemainBackwardCompatible() throws {
    let cloud = DeviceIdentity.CloudMac(
        hostID: "host123",
        name: "Mac mini",
        lanIPv4: " 192.168.1.60 ",
        tailscaleHosts: ["100.75.204.89", "", "100.90.72.46"],
        macAddress: "aa:bb:cc:dd:ee:ff"
    )
    let roundTrippedCloud = try JSONDecoder().decode(DeviceIdentity.CloudMac.self, from: JSONEncoder().encode(cloud))
    #expect(roundTrippedCloud == cloud)
    #expect(roundTrippedCloud.lanIPv4 == "192.168.1.60")
    #expect(roundTrippedCloud.tailscaleHosts == ["100.75.204.89", "100.90.72.46"])

    // Legacy IrohMac payload without directAddresses must decode cleanly.
    let legacyJSON = Data(#"{"hostID":"h1","endpointID":"ep1","name":"Mac","relayURL":"https://relay-hk.neosei.app/"}"#.utf8)
    let legacy = try JSONDecoder().decode(DeviceIdentity.IrohMac.self, from: legacyJSON)
    #expect(legacy.hostID == "h1")
    #expect(legacy.directAddresses == nil)

    // New IrohMac with directAddresses round-trips cleanly.
    let withDirect = DeviceIdentity.IrohMac(
        hostID: "h1",
        endpointID: "ep1",
        name: "Mac",
        relayURL: "https://relay-hk.neosei.app/",
        directAddresses: ["[240e:3b4:1::1]:54321", "116.233.106.147:54321"]
    )
    let decoded = try JSONDecoder().decode(DeviceIdentity.IrohMac.self, from: JSONEncoder().encode(withDirect))
    #expect(decoded == withDirect)
}

@Test func irohDirectAddressFilterKeepsOnlyPublicRoutableEndpoints() {
    let filtered = IrohRelayPolicy.filterDirectAddresses([
        "127.0.0.1:47910",
        "10.0.0.5:47910",
        "172.16.0.9:47910",
        "192.168.1.60:47910",
        "169.254.1.2:47910",
        "100.75.204.89:47910",
        "198.18.0.1:47910",
        "[::1]:47910",
        "[fe80::1%en0]:47910",
        "[fd7a:115c:a1e0::1]:47910",
        "116.233.106.147:62842",
        "[240e:3b4:1::1]:54321",
        "116.233.106.147:62842",
        "not-a-socket"
    ])
    #expect(filtered == ["116.233.106.147:62842", "[240e:3b4:1::1]:54321"])
}
