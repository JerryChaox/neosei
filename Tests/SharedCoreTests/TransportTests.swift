import Testing
import Foundation
import SharedCore
import TransportKit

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

    if case let .welcome(ver, hostName, activeDisplay, _, tsHosts, _) = welcome {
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

/// A v1.0 host's `.welcome` has no `macAddress` key; a v1.1 client must still decode it.
@Test func welcomeFromV10HostDecodesWithoutMacAddress() throws {
    let spec = DisplaySpec(pixelWidth: 1180, pixelHeight: 2556, scale: 3.0, refreshRate: 60)
    let v11 = ControlMessage.welcome(protocolVersion: 1, hostName: "Mac mini", activeDisplay: spec, mediaUDPPort: 47911, tailscaleHosts: ["100.64.0.1"], macAddress: "aa:bb:cc:dd:ee:ff")
    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(v11)) as? [String: [String: Any]])
    #expect(json["welcome"]?.removeValue(forKey: "macAddress") != nil)

    let decoded = try ControlFraming.decodePayload(JSONSerialization.data(withJSONObject: json))
    #expect(decoded == .welcome(protocolVersion: 1, hostName: "Mac mini", activeDisplay: spec, mediaUDPPort: 47911, tailscaleHosts: ["100.64.0.1"]))
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
}
