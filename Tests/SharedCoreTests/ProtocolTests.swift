import Testing
import Foundation
@testable import SharedCore

@Test func controlMessageRoundTrip() throws {
    let spec = DisplaySpec(pixelWidth: 1179, pixelHeight: 2556, scale: 3.0, refreshRate: 120, codec: .hevc)
    let messages: [ControlMessage] = [
        .hello(protocolVersion: 1, clientName: "iPhone", display: spec, mediaUDPPort: 47911, forceTakeOver: true),
        .sessionBusy(hostName: "Mac mini", activeClientName: "Jiawei's iPhone"),
        .previewFrame(hostName: "Mac mini", width: 960, height: 600, jpegData: Data([1, 2, 3]), activeClientName: "Jiawei's iPhone")
    ]
    for msg in messages {
        let encoded = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: encoded)
        #expect(decoded == msg)
    }
}

@Test func mediaPacketFragmentAndReassemble() throws {
    let payload = Data((0..<4096).map { UInt8($0 & 0xFF) })
    let packets = MediaPacketizer.fragment(
        payload: payload,
        kind: .video,
        flags: [.keyframe],
        frameSeq: 42,
        timestampUs: 123_456_789
    )
    #expect(packets.count == 4)

    let reassembler = MediaReassembler()
    var result: MediaReassembler.AssembledFrame?
    // Deliver out of order to verify reassembly handles UDP reordering
    for packet in packets.reversed() {
        if let frame = reassembler.ingest(packet) {
            result = frame
        }
    }

    let assembled = try #require(result)
    #expect(assembled.frameSeq == 42)
    #expect(assembled.timestampUs == 123_456_789)
    #expect(assembled.flags.contains(.keyframe))
    #expect(assembled.payload == payload)
}
