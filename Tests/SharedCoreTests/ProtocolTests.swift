import Testing
import Foundation
@testable import SharedCore
#if os(macOS)
import CoreMedia
import CoreVideo
import VideoToolbox
#endif

@Test func controlMessageRoundTrip() throws {
    let spec = DisplaySpec(pixelWidth: 1179, pixelHeight: 2556, scale: 3.0, refreshRate: 120, codec: .hevc, quality: .sharpText)
    let messages: [ControlMessage] = [
        .hello(protocolVersion: 1, clientName: "iPhone", display: spec, mediaUDPPort: 47911, forceTakeOver: true),
        .welcome(protocolVersion: 1, hostName: "Mac mini", activeDisplay: spec, mediaUDPPort: 47911),
        .displayResize(DisplaySpec(pixelWidth: 2560, pixelHeight: 1600, scale: 2.0, refreshRate: 60, codec: .hevc, quality: .high)),
        .sessionBusy(hostName: "Mac mini", activeClientName: "Jiawei's iPhone"),
        .previewFrame(hostName: "Mac mini", width: 960, height: 600, jpegData: Data([1, 2, 3]), activeClientName: "Jiawei's iPhone")
    ]
    for msg in messages {
        let encoded = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: encoded)
        #expect(decoded == msg)
    }
}

@Test func displaySpecBackwardAndForwardCompatibility() throws {
    // Legacy client/host payload without the optional `quality` field.
    let legacyJSON = Data("""
    {"pixelWidth":1920,"pixelHeight":1080,"scale":2.0,"refreshRate":60,"codec":"hevc"}
    """.utf8)
    let legacyDecoded = try JSONDecoder().decode(DisplaySpec.self, from: legacyJSON)
    #expect(legacyDecoded.pixelWidth == 1920)
    #expect(legacyDecoded.pixelHeight == 1080)
    #expect(legacyDecoded.refreshRate == 60)
    #expect(legacyDecoded.quality == nil)
    #expect(legacyDecoded.effectiveQuality == .standard)

    // Future peer payload with an unknown quality preset must not fail decoding.
    let futureJSON = Data("""
    {"pixelWidth":2560,"pixelHeight":1440,"scale":2.0,"refreshRate":120,"codec":"hevc","quality":"hdr10_lossless"}
    """.utf8)
    let futureDecoded = try JSONDecoder().decode(DisplaySpec.self, from: futureJSON)
    #expect(futureDecoded.pixelWidth == 2560)
    #expect(futureDecoded.refreshRate == 120)
    #expect(futureDecoded.quality == nil)
    #expect(futureDecoded.effectiveQuality == .standard)

    // Default (nil quality) omits the `quality` key on the wire, staying byte-compatible with legacy peers.
    let defaultSpec = DisplaySpec(pixelWidth: 1920, pixelHeight: 1080, scale: 2.0, refreshRate: 60)
    let defaultWire = try JSONEncoder().encode(defaultSpec)
    let wireDict = try #require(try JSONSerialization.jsonObject(with: defaultWire) as? [String: Any])
    #expect(wireDict["quality"] == nil)

    // Sanitization clamps dimensions & refresh rate while preserving quality.
    let outOfRange = DisplaySpec(pixelWidth: 10, pixelHeight: 99999, scale: 2.0, refreshRate: 240, codec: .hevc, quality: .sharpText)
    let clean = outOfRange.sanitized
    #expect(clean.pixelWidth == DisplaySpec.pixelRange.lowerBound)
    #expect(clean.pixelHeight == DisplaySpec.pixelRange.upperBound)
    #expect(clean.refreshRate == DisplaySpec.refreshRateRange.upperBound)
    #expect(clean.quality == .sharpText)
}

@Test func streamEncodingProfileSelectionAndABR() {
    let std60 = StreamEncodingProfile.resolve(quality: .standard, refreshRate: 60)
    #expect(!std60.prefersChroma444)
    #expect(std60.maxBitrate == 12_000_000)
    #expect(std60.bitrateLadder == [8_000_000, 5_000_000, 3_000_000])

    let std120 = StreamEncodingProfile.resolve(quality: .standard, refreshRate: 120)
    #expect(!std120.prefersChroma444)
    #expect(std120.maxBitrate == 18_000_000)

    let high60 = StreamEncodingProfile.resolve(quality: .high, refreshRate: 60)
    #expect(!high60.prefersChroma444)
    #expect(high60.maxBitrate == 35_000_000)

    let high120 = StreamEncodingProfile.resolve(quality: .high, refreshRate: 120)
    #expect(!high120.prefersChroma444)
    #expect(high120.maxBitrate == 45_000_000)

    let sharp60 = StreamEncodingProfile.resolve(quality: .sharpText, refreshRate: 60)
    #expect(sharp60.prefersChroma444)
    #expect(sharp60.maxBitrate == 40_000_000)
    #expect(StreamQuality.sharpText.fallbackWithoutChroma444 == .high)
    #expect(StreamQuality.high.fallbackWithoutChroma444 == .high)
    #expect(StreamQuality.standard.fallbackWithoutChroma444 == .standard)

    let sharp120 = StreamEncodingProfile.resolve(quality: .sharpText, refreshRate: 120)
    #expect(sharp120.prefersChroma444)
    #expect(sharp120.maxBitrate == 50_000_000)

    // Verify ABR backoff steps strictly downward to the floor and recovery never exceeds maxBitrate.
    for quality in StreamQuality.allCases {
        for hz in [60, 120] {
            let profile = StreamEncodingProfile.resolve(quality: quality, refreshRate: hz)
            var current = profile.maxBitrate
            var steps = 0
            while let lower = profile.nextLowerBitrate(from: current) {
                #expect(lower < current)
                current = lower
                steps += 1
            }
            #expect(steps == profile.bitrateLadder.count)
            #expect(current == profile.bitrateLadder.last)
            #expect(profile.nextRecoveredBitrate(from: profile.maxBitrate) == profile.maxBitrate)
            #expect(profile.nextRecoveredBitrate(from: current) > current)
        }
    }
}

#if os(macOS)
@Test func videoToolboxHEVC444HardwareEncodeDecodeRoundTrip() throws {
    let width = 1280
    let height = 720
    let encoderSpec: [CFString: Any] = [
        kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
    ]
    let sourceAttrs: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
    ]
    var encoderSession: VTCompressionSession?
    let createStatus = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        width: Int32(width),
        height: Int32(height),
        codecType: kCMVideoCodecType_HEVC,
        encoderSpecification: encoderSpec as CFDictionary,
        imageBufferAttributes: sourceAttrs as CFDictionary,
        compressedDataAllocator: nil,
        outputCallback: nil,
        refcon: nil,
        compressionSessionOut: &encoderSession
    )
    #expect(createStatus == noErr)
    let encoder = try #require(encoderSession)
    defer { VTCompressionSessionInvalidate(encoder) }

    VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    let profileStatus = VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_ProfileLevel, value: "HEVC_Main444_AutoLevel" as CFString)
    #expect(profileStatus == noErr)
    VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: 40_000_000))
    #expect(VTCompressionSessionPrepareToEncodeFrames(encoder) == noErr)

    var pixelBuffer: CVPixelBuffer?
    let pbStatus = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
        [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]] as CFDictionary,
        &pixelBuffer
    )
    #expect(pbStatus == noErr)
    let frame = try #require(pixelBuffer)

    let encodedSemaphore = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var encodedBuffer: CMSampleBuffer?
    nonisolated(unsafe) var encodeStatus: OSStatus = -1

    let submitStatus = VTCompressionSessionEncodeFrame(
        encoder,
        imageBuffer: frame,
        presentationTimeStamp: .zero,
        duration: CMTime(value: 1, timescale: 60),
        frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
        infoFlagsOut: nil
    ) { status, _, sampleBuffer in
        encodeStatus = status
        encodedBuffer = sampleBuffer
        encodedSemaphore.signal()
    }
    #expect(submitStatus == noErr)
    #expect(encodedSemaphore.wait(timeout: .now() + 5) == .success)
    #expect(encodeStatus == noErr)

    let sample = try #require(encodedBuffer)
    let formatDesc = try #require(CMSampleBufferGetFormatDescription(sample))

    // Round-trip the 4:4:4 VPS/SPS/PPS through Neosei's wire codec and rebuild CMVideoFormatDescription.
    var psCount = 0
    #expect(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
        formatDesc, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
        parameterSetCountOut: &psCount, nalUnitHeaderLengthOut: nil
    ) == noErr)
    #expect(psCount >= 3)

    var rawSets: [Data] = []
    for index in 0..<psCount {
        var ptr: UnsafePointer<UInt8>?
        var size = 0
        #expect(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            formatDesc, parameterSetIndex: index, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
        ) == noErr)
        if let ptr { rawSets.append(Data(bytes: ptr, count: size)) }
    }
    let wireConfig = HEVCParameterSetCodec.encode(rawSets)
    let decodedSets = try #require(HEVCParameterSetCodec.decode(wireConfig))
    #expect(decodedSets == rawSets)

    let allocatedPointers = decodedSets.map { set -> UnsafeMutablePointer<UInt8> in
        let ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
        set.copyBytes(to: ptr, count: set.count)
        return ptr
    }
    defer { allocatedPointers.forEach { $0.deallocate() } }

    var wireFormat: CMFormatDescription?
    #expect(CMVideoFormatDescriptionCreateFromHEVCParameterSets(
        allocator: kCFAllocatorDefault,
        parameterSetCount: decodedSets.count,
        parameterSetPointers: allocatedPointers.map { UnsafePointer($0) },
        parameterSetSizes: decodedSets.map(\.count),
        nalUnitHeaderLength: 4,
        extensions: nil,
        formatDescriptionOut: &wireFormat
    ) == noErr)
    let reconstructedFormat = try #require(wireFormat)

    // Verify hardware decode of the 4:4:4 bitstream produces 4:4:4 pixel output.
    var decoderSession: VTDecompressionSession?
    let decSpec: [CFString: Any] = [
        kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true
    ]
    #expect(VTDecompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        formatDescription: reconstructedFormat,
        decoderSpecification: decSpec as CFDictionary,
        imageBufferAttributes: nil,
        outputCallback: nil,
        decompressionSessionOut: &decoderSession
    ) == noErr)
    let decoder = try #require(decoderSession)
    defer { VTDecompressionSessionInvalidate(decoder) }

    let decodeSemaphore = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var decodeStatus: OSStatus = -1
    nonisolated(unsafe) var decodedPixelFormat: OSType = 0

    let decSubmit = VTDecompressionSessionDecodeFrame(
        decoder,
        sampleBuffer: sample,
        flags: [],
        infoFlagsOut: nil
    ) { status, _, imageBuffer, _, _ in
        decodeStatus = status
        if let imageBuffer {
            decodedPixelFormat = CVPixelBufferGetPixelFormatType(imageBuffer)
        }
        decodeSemaphore.signal()
    }
    #expect(decSubmit == noErr)
    #expect(decodeSemaphore.wait(timeout: .now() + 5) == .success)
    #expect(decodeStatus == noErr)
    #expect(decodedPixelFormat == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)
}
#endif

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

@Test func irohMacAndLearnedEndpointBackwardCompatibility() throws {
    // Legacy iCloud Keychain entry without `relayURL` decodes cleanly.
    let legacyJSON = Data(#"{"hostID":"abc123","endpointID":"ep01","name":"Mac mini"}"#.utf8)
    let legacy = try JSONDecoder().decode(DeviceIdentity.IrohMac.self, from: legacyJSON)
    #expect(legacy == DeviceIdentity.IrohMac(hostID: "abc123", endpointID: "ep01", name: "Mac mini", relayURL: nil))

    // Modern entry with `relayURL` round-trips cleanly.
    let modern = DeviceIdentity.IrohMac(hostID: "abc123", endpointID: "ep01", name: "Mac mini", relayURL: "https://use1-1.relay.n0.iroh.link/")
    let roundTripped = try JSONDecoder().decode(DeviceIdentity.IrohMac.self, from: JSONEncoder().encode(modern))
    #expect(roundTripped == modern)

    // LearnedIrohEndpoint preserves existing relay hint when same endpoint is reported without relay yet,
    // updates when a new relay arrives, and clears stale relay when endpointID rotates.
    let initial = DeviceIdentity.LearnedIrohEndpoint(endpointID: "ep01", relayURL: "https://relay-hk.neosei.app/")
    let preserved = initial.merged(endpointID: "ep01", relayURL: nil)
    #expect(preserved.relayURL == "https://relay-hk.neosei.app/")
    let updated = preserved.merged(endpointID: "ep01", relayURL: "https://aps1-1.relay.n0.iroh.link/")
    #expect(updated.relayURL == "https://aps1-1.relay.n0.iroh.link/")
    let rotated = updated.merged(endpointID: "ep02", relayURL: nil)
    #expect(rotated.endpointID == "ep02")
    #expect(rotated.relayURL == nil)
}

@Test func streamBitrateControllerGatesHighBitrateOnDirect() {
    let sec: UInt64 = 1_000_000_000

    // Direct 60Hz = 12 Mbps, 120Hz = 18 Mbps; Relay = 4 Mbps regardless of refresh rate.
    var abr60 = StreamBitrateController(refreshRate: 60, isRelayed: false)
    #expect(abr60.maxBitrate == 12_000_000)
    #expect(abr60.targetBitrate == 12_000_000)

    var abr120Relayed = StreamBitrateController(refreshRate: 120, isRelayed: true)
    #expect(abr120Relayed.maxBitrate == 4_000_000)
    #expect(abr120Relayed.targetBitrate == 4_000_000)

    // Hole-punch upgrade Relay -> Direct restores full 120Hz ceiling immediately when drop-free.
    #expect(abr120Relayed.setRelayed(false, at: 2 * sec) == 18_000_000)
    #expect(abr120Relayed.maxBitrate == 18_000_000)
    #expect(abr120Relayed.targetBitrate == 18_000_000)

    // Downgrade Direct -> Relay tightens immediately to 4 Mbps.
    #expect(abr120Relayed.setRelayed(true, at: 3 * sec) == 4_000_000)
    #expect(abr120Relayed.maxBitrate == 4_000_000)
    #expect(abr120Relayed.targetBitrate == 4_000_000)

    // Congestion while on Relay steps down 4 -> 3 -> 2 Mbps and never recovers above 4 Mbps.
    #expect(abr120Relayed.noteCongestion(at: 4 * sec) == 3_000_000)
    #expect(abr120Relayed.noteCongestion(at: 5 * sec) == nil) // cooldown (< 1.5s)
    #expect(abr120Relayed.noteCongestion(at: 6 * sec) == 2_000_000)
    #expect(abr120Relayed.recoverIfIdle(at: 10 * sec) == nil) // < 5s since drop
    #expect(abr120Relayed.recoverIfIdle(at: 11 * sec) == 3_000_000)
    #expect(abr120Relayed.recoverIfIdle(at: 16 * sec) == 4_000_000)
    #expect(abr120Relayed.recoverIfIdle(at: 25 * sec) == nil) // capped at relay ceiling

    // Recent congestion before Relay -> Direct unlocks cap without spiking immediately; idle recovery ramps up.
    #expect(abr60.setRelayed(true, at: 1 * sec) == 4_000_000)
    #expect(abr60.noteCongestion(at: 2 * sec) == 3_000_000)
    #expect(abr60.setRelayed(false, at: 3 * sec) == nil) // recent drop within 1.5s
    #expect(abr60.maxBitrate == 12_000_000)
    #expect(abr60.targetBitrate == 3_000_000)
    #expect(abr60.recoverIfIdle(at: 8 * sec) == 5_000_000)

    // High & SharpText profiles still obey the 4 Mbps Relay cap and unlock full 45/50 Mbps on Direct.
    let sharp120 = StreamEncodingProfile.resolve(quality: .sharpText, refreshRate: 120)
    var abrSharp = StreamBitrateController(profile: sharp120, isRelayed: true)
    #expect(abrSharp.maxBitrate == 4_000_000)
    #expect(abrSharp.targetBitrate == 4_000_000)
    #expect(abrSharp.setRelayed(false, at: 2 * sec) == 50_000_000)
    #expect(abrSharp.noteCongestion(at: 4 * sec) == 28_000_000)
    #expect(abrSharp.recoverIfIdle(at: 10 * sec) == 32_000_000)
    #expect(abrSharp.setRelayed(true, at: 12 * sec) == 4_000_000)
}
