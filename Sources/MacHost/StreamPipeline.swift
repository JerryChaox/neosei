import CoreMedia
import CoreVideo
import Foundation
import OSLog
import ScreenCaptureKit
import SharedCore
import TransportKit
import VideoToolbox

/// Captures one virtual display with ScreenCaptureKit and streams it as HEVC plus system audio, using the locked
/// wire formats: a `.config` packet before every keyframe, then raw HVCC frames; audio as 48 kHz stereo AAC-LC.
final class StreamPipeline: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Stats { var frames = 0; var bytes = 0 }

    private let displayID: CGDirectDisplayID
    private let width: Int
    private let height: Int
    private let refreshRate: Int
    private let sender: any MediaFrameSink
    private let encoder: VTCompressionSession
    private let captureQueue = DispatchQueue(label: "com.neosei.host.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.neosei.host.audio", qos: .userInteractive)
    /// Consecutive near-silent audio frames, confined to `audioQueue`.
    private var silentFrames = 0
    /// Confined to `audioQueue`; nil falls back to the legacy raw PCM wire format.
    private let aacEncoder = AACEncoder()
    private static let silencePeak = 12
    private static let silenceHoldFrames = 12_000 // 250 ms at 48 kHz

    private let lock = NSLock()
    private var stream: SCStream?
    private var streamConfig: SCStreamConfiguration?
    private var stopped = false
    private var forceKeyframe = true
    private var stats = Stats()
    private var emittedFrames = 0
    /// Last captured frame: re-encoded as a keyframe on demand because SCK delivers nothing while the screen is static.
    private var latestFrame: CVPixelBuffer?
    private var lastPTS = CMTime.invalid

    // ABR state, confined to `captureQueue` (the same queue that submits frames to the encoder).
    private static let bitrateLadder = [8_000_000, 5_000_000, 3_000_000]
    private let maxBitrate: Int
    private var targetBitrate: Int
    private var lastDropAt: UInt64 = 0
    private var lastStepDownAt: UInt64 = 0
    private var lastBitrateChangeAt: UInt64 = 0

    init(displayID: CGDirectDisplayID, width: Int, height: Int, refreshRate: Int, sender: any MediaFrameSink) throws {
        self.displayID = displayID
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.sender = sender
        self.maxBitrate = refreshRate >= 120 ? 18_000_000 : 12_000_000
        self.targetBitrate = maxBitrate
        self.encoder = try Self.makeEncoder(width: width, height: height, refreshRate: refreshRate, bitrate: maxBitrate)
        super.init()
    }

    deinit {
        VTCompressionSessionInvalidate(encoder)
    }

    func start() async throws {
        let display = try await locateDisplay()
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(refreshRate))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = true
        config.queueDepth = 3
        config.colorSpaceName = CGColorSpace.displayP3
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true

        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)

        let alreadyStopped = lock.withLock {
            if !stopped {
                self.stream = stream
                self.streamConfig = config
            }
            return stopped
        }
        guard !alreadyStopped else { return }
        try await stream.startCapture()
        if lock.withLock({ stopped }) {
            try? await stream.stopCapture()
            return
        }
        // A static desktop yields a single frame; if its packets drop the client would stay black.
        captureQueue.asyncAfter(deadline: .now() + .milliseconds(400)) { [weak self] in
            guard let self, self.lock.withLock({ self.emittedFrames <= 1 }) else { return }
            self.resendLatestAsKeyframe()
        }
    }

    func stop() async {
        let stream = lock.withLock {
            stopped = true
            defer { self.stream = nil }
            return self.stream
        }
        try? await stream?.stopCapture()
        VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
        audioQueue.async { [aacEncoder] in aacEncoder?.reset() }
    }

    func requestKeyframe() {
        lock.withLock { forceKeyframe = true }
        captureQueue.async { [weak self] in self?.resendLatestAsKeyframe() }
    }

    /// Dynamically toggles remote cursor capture without restarting SCStream so macOS clients
    /// never show double cursors when hovering over local window edges, traffic lights, or floating chrome.
    func setCursorVisible(_ visible: Bool) {
        let pair: (SCStream, SCStreamConfiguration)? = lock.withLock {
            guard !stopped, let stream, let config = streamConfig, config.showsCursor != visible else { return nil }
            config.showsCursor = visible
            return (stream, config)
        }
        guard let (stream, config) = pair else { return }
        Task {
            try? await stream.updateConfiguration(config)
        }
    }

    /// The transport dropped a stale frame: step the bitrate down the ladder, at most once per 1.5s.
    func notifyCongestion() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            self.lastDropAt = now
            guard now - self.lastStepDownAt >= 1_500_000_000,
                  let lower = Self.bitrateLadder.first(where: { $0 < self.targetBitrate })
            else { return }
            self.lastStepDownAt = now
            self.applyBitrate(lower, at: now)
        }
    }

    /// Called per encoded frame on `captureQueue`: +2 Mbps after every 5s without drops, up to `maxBitrate`.
    private func recoverBitrateIfIdle() {
        guard targetBitrate < maxBitrate else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now - lastDropAt >= 5_000_000_000, now - lastBitrateChangeAt >= 5_000_000_000 else { return }
        applyBitrate(min(maxBitrate, targetBitrate + 2_000_000), at: now)
    }

    private func applyBitrate(_ bitrate: Int, at now: UInt64) {
        targetBitrate = bitrate
        lastBitrateChangeAt = now
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        hostLog.info("ABR target \(bitrate / 1_000_000, privacy: .public) Mbps")
    }

    var latestPixelBuffer: CVPixelBuffer? {
        lock.withLock { latestFrame }
    }

    /// Runs on `captureQueue` so submissions stay serialized with live capture.
    private func resendLatestAsKeyframe() {
        let frame: CVPixelBuffer? = lock.withLock {
            guard !stopped, let latestFrame else { return nil }
            forceKeyframe = false
            return latestFrame
        }
        guard let frame else { return }
        encode(frame, at: CMClockGetTime(CMClockGetHostTimeClock()), forceKeyframe: true)
    }

    func drainStats() -> Stats {
        lock.withLock {
            defer { stats = Stats() }
            return stats
        }
    }

    // MARK: - Capture

    /// WindowServer registers a fresh virtual display asynchronously, so SCK may not list it yet.
    private func locateDisplay() async throws -> SCDisplay {
        for attempt in 0..<10 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(150)) }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if let display = content.displays.first(where: { $0.displayID == displayID }) {
                return display
            }
        }
        throw NSError(domain: "StreamPipeline", code: 1, userInfo: [NSLocalizedDescriptionKey: "Virtual display \(displayID) not visible to ScreenCaptureKit"])
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen: handleScreen(sampleBuffer)
        case .audio: handleAudio(sampleBuffer)
        default: break
        }
    }

    private func handleScreen(_ sampleBuffer: CMSampleBuffer) {
        guard let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = info.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        let forceKey: Bool? = lock.withLock {
            guard !stopped else { return nil }
            latestFrame = pixelBuffer
            defer { forceKeyframe = false }
            return forceKeyframe
        }
        guard let forceKey else { return }
        encode(pixelBuffer, at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer), forceKeyframe: forceKey)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        hostLog.error("SCStream stopped: \(error.localizedDescription, privacy: .public)")
    }

    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        guard !lock.withLock({ stopped }), let (pcm, frames, peak) = Self.interleavedStereoInt16(sampleBuffer) else { return }
        // Skip sustained silence entirely; the first audible buffer goes out whole, so resumption clips nothing.
        silentFrames = peak < Self.silencePeak ? silentFrames + frames : 0
        guard silentFrames <= Self.silenceHoldFrames else {
            aacEncoder?.discardPending()
            return
        }
        let timestampUs = UInt64(max(0, CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))) * 1_000_000)
        guard let aacEncoder else {
            sender.sendFrame(payload: pcm, kind: .audio, flags: [], timestampUs: timestampUs)
            return
        }
        for packet in aacEncoder.encode(interleavedPCM: pcm, timestampUs: timestampUs) {
            sender.sendFrame(payload: packet.data, kind: .audio, flags: [.audioAAC], timestampUs: packet.timestampUs)
        }
    }

    /// Converts SCK's 48 kHz PCM (Float32 or Int16, interleaved or planar) to the wire's interleaved stereo Int16 LE,
    /// also reporting the frame count and peak absolute sample.
    private static func interleavedStereoInt16(_ sampleBuffer: CMSampleBuffer) -> (pcm: Data, frames: Int, peak: Int)? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate == 48_000
        else { return nil }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isPlanar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let channels = Int(asbd.mChannelsPerFrame)
        let sampleBytes = isFloat ? 4 : 2
        guard channels > 0, Int(asbd.mBitsPerChannel) == sampleBytes * 8 else { return nil }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return nil }

        var listSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &listSize, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil
        )
        let listMemory = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { listMemory.deallocate() }
        let list = listMemory.bindMemory(to: AudioBufferList.self, capacity: 1)
        var retainedBlock: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: listSize,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &retainedBlock
        ) == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(list)
        let samplesPerBuffer = isPlanar ? frames : frames * channels
        guard buffers.count >= (isPlanar ? channels : 1),
              buffers.prefix(isPlanar ? channels : 1).allSatisfy({ $0.mData != nil && Int($0.mDataByteSize) >= samplesPerBuffer * sampleBytes })
        else { return nil }

        var pcm = Data(count: frames * 4)
        var peak = 0
        pcm.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for frame in 0..<frames {
                for outChannel in 0..<2 {
                    let channel = min(outChannel, channels - 1)
                    let data = buffers[isPlanar ? channel : 0].mData!
                    let index = isPlanar ? frame : frame * channels + channel
                    let sample: Int16
                    if isFloat {
                        let value = data.assumingMemoryBound(to: Float.self)[index]
                        sample = value.isNaN ? 0 : Int16((min(max(value, -1), 1) * 32767).rounded())
                    } else {
                        sample = data.assumingMemoryBound(to: Int16.self)[index]
                    }
                    peak = max(peak, abs(Int(sample)))
                    out[frame * 2 + outChannel] = sample.littleEndian
                }
            }
        }
        return (pcm, frames, peak)
    }

    // MARK: - Encode & Send

    private func encode(_ pixelBuffer: CVPixelBuffer, at requestedPTS: CMTime, forceKeyframe: Bool) {
        // VideoToolbox rejects non-increasing timestamps; a resent frame may race a fresh capture.
        let pts = lock.withLock {
            let pts = lastPTS.isValid && requestedPTS <= lastPTS ? lastPTS + CMTime(value: 1, timescale: 1_000_000) : requestedPTS
            lastPTS = pts
            return pts
        }
        recoverBitrateIfIdle()
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(refreshRate, 1)))
        let frameProperties = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            encoder,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: frameDuration,
            frameProperties: frameProperties,
            infoFlagsOut: nil
        ) { [weak self] status, infoFlags, encoded in
            if infoFlags.contains(.frameDropped) {
                hostLog.warning("HEVC frame dropped by rate control (status=\(status, privacy: .public))")
                return
            }
            guard status == noErr, let encoded else {
                hostLog.error("HEVC encode failed: status=\(status, privacy: .public) flags=\(infoFlags.rawValue, privacy: .public)")
                return
            }
            self?.send(encoded)
        }
        if status != noErr {
            hostLog.error("HEVC encode submit failed: \(status, privacy: .public)")
        }
    }

    private func send(_ sample: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKey = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let timestampUs = UInt64(max(0, CMTimeGetSeconds(pts)) * 1_000_000)

        if isKey, let format = CMSampleBufferGetFormatDescription(sample) {
            let config = HEVCParameterSetCodec.encode(Self.parameterSets(of: format))
            sender.sendFrame(payload: config, kind: .video, flags: [.config], timestampUs: timestampUs)
        }

        let length = CMBlockBufferGetDataLength(block)
        var payload = Data(count: length)
        let copied = payload.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        guard copied == kCMBlockBufferNoErr else { return }
        sender.sendFrame(payload: payload, kind: .video, flags: isKey ? [.keyframe] : [], timestampUs: timestampUs)

        lock.withLock {
            emittedFrames += 1
            stats.frames += 1
            stats.bytes += length
        }
    }

    /// VPS, SPS, PPS in the order VideoToolbox reports them.
    private static func parameterSets(of format: CMFormatDescription) -> [Data] {
        var count = 0
        guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
        ) == noErr else { return [] }

        return (0..<count).compactMap { index in
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            ) == noErr, let pointer else { return nil }
            return Data(bytes: pointer, count: size)
        }
    }

    private static func makeEncoder(width: Int, height: Int, refreshRate: Int, bitrate: Int) throws -> VTCompressionSession {
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw NSError(domain: "StreamPipeline", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed: \(status)"])
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_P3_D65)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: refreshRate))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }
}
