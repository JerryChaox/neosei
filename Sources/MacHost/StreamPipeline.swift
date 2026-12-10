import CoreMedia
import CoreVideo
import Foundation
import OSLog
import ScreenCaptureKit
import SharedCore
import TransportKit
import VideoToolbox

/// Captures one virtual display with ScreenCaptureKit and streams it as HEVC over `MediaUDPSender`
/// using the locked wire format: a `.config` packet before every keyframe, then raw HVCC frames.
final class StreamPipeline: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Stats { var frames = 0; var bytes = 0 }

    private let displayID: CGDirectDisplayID
    private let width: Int
    private let height: Int
    private let refreshRate: Int
    private let sender: any MediaFrameSink
    private let encoder: VTCompressionSession
    private let captureQueue = DispatchQueue(label: "com.neosei.host.capture", qos: .userInteractive)

    private let lock = NSLock()
    private var stream: SCStream?
    private var stopped = false
    private var forceKeyframe = true
    private var stats = Stats()
    private var emittedFrames = 0
    /// Last captured frame: re-encoded as a keyframe on demand because SCK delivers nothing while the screen is static.
    private var latestFrame: CVPixelBuffer?
    private var lastPTS = CMTime.invalid

    init(displayID: CGDirectDisplayID, width: Int, height: Int, refreshRate: Int, sender: any MediaFrameSink) throws {
        self.displayID = displayID
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.sender = sender
        self.encoder = try Self.makeEncoder(width: width, height: height, refreshRate: refreshRate)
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

        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)

        let alreadyStopped = lock.withLock {
            if !stopped { self.stream = stream }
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
    }

    func requestKeyframe() {
        lock.withLock { forceKeyframe = true }
        captureQueue.async { [weak self] in self?.resendLatestAsKeyframe() }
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
        guard type == .screen,
              let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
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

    // MARK: - Encode & Send

    private func encode(_ pixelBuffer: CVPixelBuffer, at requestedPTS: CMTime, forceKeyframe: Bool) {
        // VideoToolbox rejects non-increasing timestamps; a resent frame may race a fresh capture.
        let pts = lock.withLock {
            let pts = lastPTS.isValid && requestedPTS <= lastPTS ? lastPTS + CMTime(value: 1, timescale: 1_000_000) : requestedPTS
            lastPTS = pts
            return pts
        }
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

    private static func makeEncoder(width: Int, height: Int, refreshRate: Int) throws -> VTCompressionSession {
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

        let bitrate = refreshRate >= 120 ? 18_000_000 : 12_000_000
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: refreshRate))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }
}
