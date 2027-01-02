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

    private struct EncoderMode: Equatable {
        let profileLevel: String
        let capturePixelFormat: OSType
        /// Guides VideoToolbox's internal color conversion (e.g. BGRA -> 444v) so RGB frames do not silently downsample to 4:2:0.
        let encoderSourcePixelFormat: OSType?
        let isChroma444: Bool
        let label: String

        static let hevc444_8bit = EncoderMode(
            profileLevel: "HEVC_Main444_AutoLevel",
            capturePixelFormat: kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
            encoderSourcePixelFormat: kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
            isChroma444: true,
            label: "HEVC 4:4:4 8-bit"
        )
        static let hevc444_10bit = EncoderMode(
            profileLevel: "HEVC_Main44410_AutoLevel",
            capturePixelFormat: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
            encoderSourcePixelFormat: nil,
            isChroma444: true,
            label: "HEVC 4:4:4 10-bit"
        )
        static let hevc420_8bit = EncoderMode(
            profileLevel: kVTProfileLevel_HEVC_Main_AutoLevel as String,
            capturePixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            encoderSourcePixelFormat: nil,
            isChroma444: false,
            label: "HEVC 4:2:0 8-bit"
        )
    }

    private let displayID: CGDirectDisplayID
    private let width: Int
    private let height: Int
    private let refreshRate: Int
    private let encodingProfile: StreamEncodingProfile
    private let showsCursor: Bool
    private let sender: any MediaFrameSink
    private var encoder: VTCompressionSession
    private var encoderMode: EncoderMode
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
    private var scDisplay: SCDisplay?
    private var activePixelFormat: OSType?
    private var desiredShowsCursor: Bool
    private var appliedShowsCursor: Bool
    /// Serializes every `SCStream` control mutation (`updateConfiguration`, `updateContentFilter`, `stopCapture`)
    /// so ScreenCaptureKit never serializes a configuration concurrently with another update or teardown.
    private var streamOpTask: Task<Void, Never>?
    private var excludedWindowIDs: Set<CGWindowID>
    private var stopped = false
    private var forceKeyframe = true
    private var stats = Stats()
    private var emittedFrames = 0
    /// Last captured frame: re-encoded as a keyframe on demand because SCK delivers nothing while the screen is static.
    private var latestFrame: CVPixelBuffer?
    private var lastPTS = CMTime.invalid
    private var onInterrupted: (@Sendable () -> Void)?
    private var onChromaFallback: (@Sendable () -> Void)?
    private var chromaFallbackTriggered = false

    // ABR state, confined to `captureQueue` (the same queue that submits frames to the encoder).
    private var abr: StreamBitrateController
    private var lastRecoveryKeyframeAt: UInt64 = 0
    private var recoveryPending = false

    /// Whether the active hardware encoder is producing 4:4:4 chroma.
    var isUsingChroma444: Bool {
        lock.withLock { encoderMode.isChroma444 }
    }

    /// Effective quality achieved by this pipeline (`.high` if `.sharpText` fell back to 4:2:0).
    var actualQuality: StreamQuality {
        isUsingChroma444 ? encodingProfile.quality : encodingProfile.quality.fallbackWithoutChroma444
    }

    init(displayID: CGDirectDisplayID, width: Int, height: Int, refreshRate: Int,
         quality: StreamQuality = .standard, showsCursor: Bool = true,
         isRelayed: Bool = false, excludedWindowIDs: Set<CGWindowID> = [],
         sender: any MediaFrameSink) throws {
        self.displayID = displayID
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        let profile = StreamEncodingProfile.resolve(quality: quality, refreshRate: refreshRate)
        self.encodingProfile = profile
        self.showsCursor = showsCursor
        self.desiredShowsCursor = showsCursor
        self.appliedShowsCursor = showsCursor
        self.excludedWindowIDs = excludedWindowIDs
        self.sender = sender
        let abr = StreamBitrateController(profile: profile, isRelayed: isRelayed)
        self.abr = abr
        let (session, mode) = try Self.makeBestEncoder(
            width: width,
            height: height,
            refreshRate: refreshRate,
            bitrate: abr.targetBitrate,
            prefersChroma444: profile.prefersChroma444
        )
        self.encoder = session
        self.encoderMode = mode
        super.init()
        if isRelayed {
            hostLog.info("ABR starting at \(abr.targetBitrate / 1_000_000, privacy: .public) Mbps (relay cap)")
        }
    }

    deinit {
        VTCompressionSessionInvalidate(encoder)
    }

    @discardableResult
    func start() async throws -> CGDirectDisplayID {
        let display = try await locateDisplay()
        do {
            try await startCapture(on: display, pixelFormat: encoderMode.capturePixelFormat)
        } catch where encoderMode.isChroma444 {
            // If ScreenCaptureKit rejects direct 444v on a host GPU/OS, try BGRA (encoded via VT to 444v),
            // and if 4:4:4 still cannot start, fall back cleanly to 4:2:0.
            var started = false
            if encoderMode == .hevc444_8bit {
                hostLog.warning("SCStream rejected 444v capture (\(error.localizedDescription, privacy: .public)); retrying BGRA -> 4:4:4")
                do {
                    try await startCapture(on: display, pixelFormat: kCVPixelFormatType_32BGRA)
                    started = true
                } catch {
                    hostLog.warning("SCStream BGRA -> 4:4:4 failed (\(error.localizedDescription, privacy: .public)); falling back to 4:2:0")
                }
            } else {
                hostLog.warning("SCStream 4:4:4 capture failed (\(error.localizedDescription, privacy: .public)); falling back to 4:2:0")
            }
            if !started {
                let fallbackBitrate = captureQueue.sync { abr.targetBitrate }
                let fallback = try Self.makeEncoder(
                    width: width,
                    height: height,
                    refreshRate: refreshRate,
                    bitrate: fallbackBitrate,
                    mode: .hevc420_8bit
                )
                let oldEncoder = lock.withLock { () -> VTCompressionSession in
                    let old = self.encoder
                    self.encoder = fallback
                    self.encoderMode = .hevc420_8bit
                    return old
                }
                VTCompressionSessionInvalidate(oldEncoder)
                try await startCapture(on: display, pixelFormat: EncoderMode.hevc420_8bit.capturePixelFormat)
            }
        }
        // A static desktop yields a single frame; if its packets drop the client would stay black.
        captureQueue.asyncAfter(deadline: .now() + .milliseconds(400)) { [weak self] in
            guard let self, self.lock.withLock({ self.emittedFrames <= 1 }) else { return }
            self.resendLatestAsKeyframe()
        }
        return display.displayID
    }

    private func makeStreamConfiguration(pixelFormat: OSType, showsCursor: Bool) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(refreshRate))
        config.pixelFormat = pixelFormat
        config.showsCursor = showsCursor
        config.queueDepth = 3
        config.colorSpaceName = CGColorSpace.displayP3
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        return config
    }

    private func enqueueStreamOp(_ work: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        lock.withLock {
            let previous = streamOpTask
            let next = Task {
                await previous?.value
                await work()
            }
            streamOpTask = next
            return next
        }
    }

    private func startCapture(on display: SCDisplay, pixelFormat: OSType) async throws {
        let (initialShowsCursor, excludedIDs) = lock.withLock { (desiredShowsCursor, excludedWindowIDs) }
        let config = makeStreamConfiguration(pixelFormat: pixelFormat, showsCursor: initialShowsCursor)
        let excludedWindows = try await Self.resolveExcludedWindows(ids: excludedIDs)
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: excludedWindows), configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)

        guard !lock.withLock({ stopped }) else { return }
        try await stream.startCapture()

        let (shouldStopNow, needsCursorSync) = lock.withLock { () -> (Bool, Bool) in
            if stopped {
                return (true, false)
            }
            self.stream = stream
            self.scDisplay = display
            self.activePixelFormat = pixelFormat
            self.appliedShowsCursor = initialShowsCursor
            return (false, self.desiredShowsCursor != initialShowsCursor)
        }
        if shouldStopNow {
            try? await stream.stopCapture()
            return
        }
        if needsCursorSync {
            scheduleCursorSync()
        }
    }

    func stop() async {
        let (stream, pendingOp) = lock.withLock { () -> (SCStream?, Task<Void, Never>?) in
            stopped = true
            scDisplay = nil
            activePixelFormat = nil
            let currentStream = self.stream
            self.stream = nil
            let op = self.streamOpTask
            self.streamOpTask = nil
            return (currentStream, op)
        }
        // Drain any in-flight SCStream configuration/filter update before stopping capture.
        await pendingOp?.value
        try? await stream?.stopCapture()
        VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
        audioQueue.async { self.aacEncoder?.reset() }
    }

    func requestKeyframe() {
        lock.withLock { forceKeyframe = true }
        captureQueue.async { [weak self] in self?.resendLatestAsKeyframe() }
    }

    /// Runs, on an arbitrary queue, when capture stops without `stop()` having asked for it. Set before `start()`.
    func setInterruptionHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { onInterrupted = handler }
    }

    /// Runs once when 4:4:4 hardware encoding fails at runtime before producing any frame, so the host can rebuild in 4:2:0.
    func setChromaFallbackHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { onChromaFallback = handler }
    }

    /// The transport shed frames and its backlog has now drained: only a keyframe makes the stream decodable
    /// again. At most two a second, since a keyframe is the costliest thing to push into a link that just choked.
    func recoverFromDrop() {
        captureQueue.async { [weak self] in
            guard let self, !self.recoveryPending else { return }
            self.recoveryPending = true
            let now = DispatchTime.now().uptimeNanoseconds
            let earliest = self.lastRecoveryKeyframeAt + 500_000_000
            let delay = earliest > now ? earliest - now : 0
            self.captureQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(delay))) { [weak self] in
                guard let self else { return }
                self.recoveryPending = false
                self.lastRecoveryKeyframeAt = DispatchTime.now().uptimeNanoseconds
                self.resendLatestAsKeyframe()
            }
        }
    }

    /// Dynamically updates excluded curtain windows on a live stream without restarting capture.
    /// Returns `true` when every requested window ID was found and excluded (or stream is not started yet).
    @discardableResult
    func setExcludedWindowIDs(_ ids: Set<CGWindowID>) async -> Bool {
        let hasLiveStream: Bool = lock.withLock {
            excludedWindowIDs = ids
            return !stopped && stream != nil && scDisplay != nil
        }
        guard hasLiveStream else { return true }
        let resultBox = LockedResult()
        let op = enqueueStreamOp { [weak self] in
            guard let self else { return }
            let target: (SCStream, SCDisplay)? = self.lock.withLock {
                guard !self.stopped, let stream = self.stream, let display = self.scDisplay else { return nil }
                return (stream, display)
            }
            guard let (stream, display) = target else { return }
            do {
                let windows = try await Self.resolveExcludedWindows(ids: ids)
                if !ids.isEmpty && windows.count < ids.count {
                    hostLog.warning("Curtain exclusion incomplete: found \(windows.count, privacy: .public)/\(ids.count, privacy: .public) window(s)")
                    resultBox.set(false)
                    return
                }
                let stillLive = self.lock.withLock { !self.stopped && self.stream === stream }
                guard stillLive else { return }
                let filter = SCContentFilter(display: display, excludingWindows: windows)
                try await stream.updateContentFilter(filter)
            } catch {
                hostLog.error("Failed to update SCContentFilter for Curtain Mode: \(error.localizedDescription, privacy: .public)")
                resultBox.set(false)
            }
        }
        await op.value
        return resultBox.get()
    }

    private final class LockedResult: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        func set(_ newValue: Bool) { lock.withLock { value = newValue } }
        func get() -> Bool { lock.withLock { value } }
    }

    private static func resolveExcludedWindows(ids: Set<CGWindowID>) async throws -> [SCWindow] {
        guard !ids.isEmpty else { return [] }
        var matched: [SCWindow] = []
        for attempt in 0..<8 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(40)) }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            matched = content.windows.filter { ids.contains($0.windowID) }
            if matched.count == ids.count { return matched }
        }
        return matched
    }

    /// Dynamically toggles remote cursor capture without restarting SCStream so macOS clients
    /// never show double cursors when hovering over local window edges, traffic lights, or floating chrome.
    /// Builds an immutable `SCStreamConfiguration` snapshot per call and serializes all updates so
    /// ScreenCaptureKit never races `serializeStreamProperties` against concurrent toggles or `stopCapture`.
    func setCursorVisible(_ visible: Bool) {
        let shouldSchedule: Bool = lock.withLock {
            desiredShowsCursor = visible
            return !stopped && stream != nil && activePixelFormat != nil && appliedShowsCursor != visible
        }
        guard shouldSchedule else { return }
        scheduleCursorSync()
    }

    private func scheduleCursorSync() {
        _ = enqueueStreamOp { [weak self] in
            guard let self else { return }
            let snapshot: (SCStream, OSType, Bool)? = self.lock.withLock {
                guard !self.stopped,
                      let stream = self.stream,
                      let pixelFormat = self.activePixelFormat,
                      self.appliedShowsCursor != self.desiredShowsCursor else { return nil }
                return (stream, pixelFormat, self.desiredShowsCursor)
            }
            guard let (stream, pixelFormat, visible) = snapshot else { return }
            let config = self.makeStreamConfiguration(pixelFormat: pixelFormat, showsCursor: visible)
            do {
                try await stream.updateConfiguration(config)
                self.lock.withLock {
                    if self.stream === stream {
                        self.appliedShowsCursor = visible
                    }
                }
            } catch {
                hostLog.warning("Failed to update cursor visibility on SCStream: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Tightens the bitrate ceiling on iroh Relay paths and restores the full ceiling on Direct paths.
    func setRelayed(_ relayed: Bool) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            if let next = self.abr.setRelayed(relayed, at: now) {
                self.applyBitrate(next, reason: relayed ? "relay cap" : "direct")
            }
        }
    }

    /// The transport dropped a stale frame: step the bitrate down the ladder, at most once per 1.5s.
    func notifyCongestion() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            if let lower = self.abr.noteCongestion(at: now) {
                self.applyBitrate(lower, reason: "congestion")
            }
        }
    }

    /// Called per encoded frame on `captureQueue`: recovers after 5s without drops, up to the active path ceiling.
    private func recoverBitrateIfIdle() {
        let now = DispatchTime.now().uptimeNanoseconds
        if let next = abr.recoverIfIdle(at: now) {
            applyBitrate(next, reason: "recovery")
        }
    }

    private func applyBitrate(_ bitrate: Int, reason: String) {
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        hostLog.info("ABR target \(Double(bitrate) / 1_000_000, format: .fixed(precision: 1), privacy: .public) Mbps (\(reason, privacy: .public))")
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
    /// When physical displays mirror onto the virtual display, SCK may expose either the virtual display ID
    /// directly or the mirrored/primary display ID in the mirror set.
    private func locateDisplay() async throws -> SCDisplay {
        for attempt in 0..<10 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(150)) }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if let display = content.displays.first(where: { $0.displayID == displayID }) {
                return display
            }
            if let mirrored = content.displays.first(where: { CGDisplayMirrorsDisplay($0.displayID) == displayID }) {
                return mirrored
            }
            if CGDisplayIsInMirrorSet(displayID) != 0 {
                let primary = CGDisplayPrimaryDisplay(displayID)
                let main = CGMainDisplayID()
                if let display = content.displays.first(where: { $0.displayID == primary || $0.displayID == main }) {
                    return display
                }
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
        let handler = lock.withLock { stopped ? nil : onInterrupted }
        handler?()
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
                self?.triggerChromaFallbackIfNeeded()
                return
            }
            self?.send(encoded)
        }
        if status != noErr {
            hostLog.error("HEVC encode submit failed: \(status, privacy: .public)")
            triggerChromaFallbackIfNeeded()
        }
    }

    private func triggerChromaFallbackIfNeeded() {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            guard !stopped, encoderMode.isChroma444, emittedFrames == 0, !chromaFallbackTriggered else { return nil }
            chromaFallbackTriggered = true
            return onChromaFallback
        }
        if let handler {
            hostLog.warning("4:4:4 runtime encode failed before first frame; falling back to 4:2:0")
            handler()
        }
    }

    private func send(_ sample: CMSampleBuffer) {
        // Completing the old encoder during teardown can deliver callbacks after a takeover.
        guard !lock.withLock({ stopped }), let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKey = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let timestampUs = UInt64(max(0, CMTimeGetSeconds(pts)) * 1_000_000)

        if isKey, let format = CMSampleBufferGetFormatDescription(sample) {
            let config = HEVCParameterSetCodec.encode(Self.parameterSets(of: format))
            sender.sendFrame(payload: config, kind: .video, flags: [.config], timestampUs: timestampUs)
        }

        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return }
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

    private static func makeBestEncoder(
        width: Int,
        height: Int,
        refreshRate: Int,
        bitrate: Int,
        prefersChroma444: Bool
    ) throws -> (VTCompressionSession, EncoderMode) {
        let candidates: [EncoderMode] = prefersChroma444
            ? [.hevc444_8bit, .hevc444_10bit, .hevc420_8bit]
            : [.hevc420_8bit]
        var lastError: Error?
        for mode in candidates {
            do {
                let session = try makeEncoder(width: width, height: height, refreshRate: refreshRate, bitrate: bitrate, mode: mode)
                if prefersChroma444 && !mode.isChroma444 {
                    hostLog.warning("Hardware 4:4:4 HEVC unavailable; fell back to \(mode.label, privacy: .public)")
                } else {
                    hostLog.info("Encoder ready: \(mode.label, privacy: .public) @ \(bitrate / 1_000_000, privacy: .public) Mbps")
                }
                return (session, mode)
            } catch {
                lastError = error
                if mode.isChroma444 {
                    hostLog.warning("\(mode.label, privacy: .public) unavailable (\(error.localizedDescription, privacy: .public)); trying next profile")
                }
            }
        }
        throw lastError ?? NSError(domain: "StreamPipeline", code: -1, userInfo: [NSLocalizedDescriptionKey: "No supported HEVC encoder"])
    }

    private static func makeEncoder(
        width: Int,
        height: Int,
        refreshRate: Int,
        bitrate: Int,
        mode: EncoderMode
    ) throws -> VTCompressionSession {
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let sourceAttributes: CFDictionary? = mode.encoderSourcePixelFormat.map {
            [kCVPixelBufferPixelFormatTypeKey: $0] as CFDictionary
        }
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: sourceAttributes,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw NSError(domain: "StreamPipeline", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed: \(status)"])
        }

        if mode.isChroma444 {
            // Verify the hardware encoder advertises this 4:4:4 profile before accepting it.
            var supportedProps: CFDictionary?
            if VTSessionCopySupportedPropertyDictionary(session, supportedPropertyDictionaryOut: &supportedProps) == noErr,
               let dict = supportedProps as? [String: Any],
               let profileInfo = dict[kVTCompressionPropertyKey_ProfileLevel as String] as? [String: Any],
               let values = profileInfo["SupportedValueList"] as? [String],
               !values.contains(mode.profileLevel) {
                VTCompressionSessionInvalidate(session)
                throw NSError(domain: "StreamPipeline", code: Int(kVTPropertyNotSupportedErr),
                              userInfo: [NSLocalizedDescriptionKey: "Profile \(mode.profileLevel) not supported by hardware encoder"])
            }
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        let profileStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: mode.profileLevel as CFString)
        if mode.isChroma444 && profileStatus != noErr {
            VTCompressionSessionInvalidate(session)
            throw NSError(domain: "StreamPipeline", code: Int(profileStatus),
                          userInfo: [NSLocalizedDescriptionKey: "Profile \(mode.profileLevel) rejected: \(profileStatus)"])
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_P3_D65)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: refreshRate))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
        let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(session)
        if mode.isChroma444 && prepareStatus != noErr {
            VTCompressionSessionInvalidate(session)
            throw NSError(domain: "StreamPipeline", code: Int(prepareStatus),
                          userInfo: [NSLocalizedDescriptionKey: "Prepare \(mode.profileLevel) failed: \(prepareStatus)"])
        }
        return session
    }
}

/// Mirrors online physical displays onto Neosei's virtual display as master during an active stream so Macs with
/// screens share their real desktop instead of a blank secondary space. Uses `.forSession` configuration so macOS
/// restores native display geometry automatically even on crash, and explicitly restores on `stop()` / `deinit`.
final class DisplayMirror: @unchecked Sendable {
    private static let neoseiVendorID: UInt32 = 0x4E53        // "NS" (CVirtualDisplayBridge)
    private static let unknownVendorID: UInt32 = 0x756E6B6E   // "unkn" (macOS headless framebuffer)
    private static let virtualModelID: UInt32 = 0x76697274    // "virt" (macOS headless/virtual display)

    private let lock = NSLock()
    private var masterDisplayID: CGDirectDisplayID = kCGNullDirectDisplay
    private var mirroredDisplayIDs: [CGDirectDisplayID] = []
    private var originalModes: [CGDirectDisplayID: CGDisplayMode] = [:]
    /// What each display mirrored before the stream, for users who already mirror their displays.
    private var originalMasters: [CGDirectDisplayID: CGDirectDisplayID] = [:]

    /// Online non-virtual displays present before creating a virtual display.
    /// Returns an empty list on headless Macs (where only macOS's synthetic `unkn/virt` framebuffer or no display exists).
    static func onlinePhysicalDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).filter { id in
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            if vendor == neoseiVendorID { return false }
            if vendor == unknownVendorID && model == virtualModelID { return false }
            return true
        }
    }

    var isMirrored: Bool {
        lock.withLock { !mirroredDisplayIDs.isEmpty }
    }

    /// Selects the virtual display's mode and mirrors `physicalDisplayIDs` onto it. A headless Mac has nothing to
    /// mirror but still needs its mode chosen: left alone, WindowServer does not reliably pick the HiDPI one.
    @discardableResult
    func activate(
        masterDisplayID: CGDirectDisplayID,
        physicalDisplayIDs: [CGDirectDisplayID],
        pixelWidth: Int,
        pixelHeight: Int,
        hiDPI: Bool
    ) async -> Bool {
        let targets = physicalDisplayIDs.filter { $0 != masterDisplayID }

        // WindowServer registers a freshly created CGVirtualDisplay asynchronously.
        for _ in 0..<20 {
            if CGDisplayIsOnline(masterDisplayID) != 0 { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard CGDisplayIsOnline(masterDisplayID) != 0 else {
            hostLog.warning("Virtual display \(masterDisplayID, privacy: .public) not online; skipping display mirror")
            return false
        }

        // Snapshot each physical display's native mode before mirroring so `stop()` restores exact native bounds
        // immediately while Neosei stays alive in the menu bar.
        var savedModes: [CGDirectDisplayID: CGDisplayMode] = [:]
        var savedMasters: [CGDirectDisplayID: CGDirectDisplayID] = [:]
        for physID in targets {
            if let mode = CGDisplayCopyDisplayMode(physID) {
                savedModes[physID] = mode
            }
            let master = CGDisplayMirrorsDisplay(physID)
            if master != kCGNullDirectDisplay, master != masterDisplayID {
                savedMasters[physID] = master
            }
        }

        var preferredMode: CGDisplayMode?
        for attempt in 0..<4 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(50)) }
            if let mode = Self.matchingMode(for: masterDisplayID, pixelWidth: pixelWidth, pixelHeight: pixelHeight, hiDPI: hiDPI) {
                preferredMode = mode
                break
            }
        }
        guard applyMirror(master: masterDisplayID, slaves: targets, masterMode: preferredMode) else { return false }
        lock.withLock {
            self.masterDisplayID = masterDisplayID
            self.mirroredDisplayIDs = targets
            self.originalModes = savedModes
            self.originalMasters = savedMasters
        }
        // Brief settle so WindowServer finalizes mirror bounds and SCShareableContent sees the mirror set.
        try? await Task.sleep(for: .milliseconds(150))
        if !targets.isEmpty {
            hostLog.info("Mirrored \(targets.count, privacy: .public) physical display(s) onto virtual display \(masterDisplayID, privacy: .public)")
        }
        return true
    }

    /// Re-applies the mirror set and selects the newly applied mode after a virtual display resize.
    func ensureMirrored(pixelWidth: Int, pixelHeight: Int, hiDPI: Bool) async {
        let (master, targets) = lock.withLock { (masterDisplayID, mirroredDisplayIDs) }
        guard master != kCGNullDirectDisplay else { return }
        // Give CGVirtualDisplay.applySettings a moment to publish the updated mode list.
        var preferredMode: CGDisplayMode?
        for attempt in 0..<8 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(50)) }
            if let mode = Self.matchingMode(for: master, pixelWidth: pixelWidth, pixelHeight: pixelHeight, hiDPI: hiDPI) {
                preferredMode = mode
                break
            }
        }
        let needsMirror = targets.contains(where: { CGDisplayMirrorsDisplay($0) != master })
        let currentMode = CGDisplayCopyDisplayMode(master)
        let needsMode = preferredMode.map {
            currentMode?.pixelWidth != $0.pixelWidth || currentMode?.pixelHeight != $0.pixelHeight || currentMode?.width != $0.width
        } ?? false
        guard needsMirror || needsMode else { return }
        if applyMirror(master: master, slaves: targets, masterMode: preferredMode) {
            try? await Task.sleep(for: .milliseconds(100))
            hostLog.info("Updated mirrored virtual display \(master, privacy: .public) to \(pixelWidth, privacy: .public)x\(pixelHeight, privacy: .public)")
        }
    }

    /// Explicitly un-mirrors every physical display and restores its pre-mirror native display mode before releasing the virtual display.
    func stop() {
        let (mirrored, savedModes, savedMasters) = lock.withLock {
            defer {
                mirroredDisplayIDs = []
                originalModes = [:]
                originalMasters = [:]
                masterDisplayID = kCGNullDirectDisplay
            }
            return (mirroredDisplayIDs, originalModes, originalMasters)
        }
        // A display unplugged during the stream has nothing to restore.
        let targets = mirrored.filter { CGDisplayIsOnline($0) != 0 }
        guard !targets.isEmpty else { return }

        var config: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&config)
        guard beginErr == .success, let config else {
            hostLog.error("CGBeginDisplayConfiguration failed on un-mirror: \(beginErr.rawValue, privacy: .public)")
            return
        }
        for physID in targets {
            let formerMaster = savedMasters[physID].flatMap { CGDisplayIsOnline($0) != 0 ? $0 : nil }
            CGConfigureDisplayMirrorOfDisplay(config, physID, formerMaster ?? kCGNullDirectDisplay)
            if let nativeMode = savedModes[physID] {
                CGConfigureDisplayWithDisplayMode(config, physID, nativeMode, nil)
            }
        }
        // Completing invalidates the configuration whatever the outcome; cancelling it afterwards is a use after free.
        let completeErr = CGCompleteDisplayConfiguration(config, .forSession)
        if completeErr != .success {
            hostLog.error("CGCompleteDisplayConfiguration failed on un-mirror: \(completeErr.rawValue, privacy: .public)")
        } else {
            hostLog.info("Restored \(targets.count, privacy: .public) physical display(s) to native geometry")
        }
    }

    deinit {
        stop()
    }

    private func applyMirror(master: CGDirectDisplayID, slaves: [CGDirectDisplayID], masterMode: CGDisplayMode?) -> Bool {
        var config: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&config)
        guard beginErr == .success, let config else {
            hostLog.error("CGBeginDisplayConfiguration failed: \(beginErr.rawValue, privacy: .public)")
            return false
        }
        if let masterMode {
            CGConfigureDisplayWithDisplayMode(config, master, masterMode, nil)
        }
        for physID in slaves {
            let err = CGConfigureDisplayMirrorOfDisplay(config, physID, master)
            if err != .success {
                hostLog.error("CGConfigureDisplayMirrorOfDisplay(\(physID, privacy: .public) -> \(master, privacy: .public)) failed: \(err.rawValue, privacy: .public)")
                CGCancelDisplayConfiguration(config)
                return false
            }
        }
        let completeErr = CGCompleteDisplayConfiguration(config, .forSession)
        if completeErr != .success {
            hostLog.error("CGCompleteDisplayConfiguration(.forSession) failed: \(completeErr.rawValue, privacy: .public)")
            return false
        }
        return true
    }

    private static func matchingMode(for displayID: CGDirectDisplayID, pixelWidth: Int, pixelHeight: Int, hiDPI: Bool) -> CGDisplayMode? {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] else { return nil }
        let alignedW = pixelWidth % 2 == 0 ? pixelWidth : pixelWidth + 1
        let alignedH = pixelHeight % 2 == 0 ? pixelHeight : pixelHeight + 1
        if hiDPI {
            if let exactHiDPI = modes.first(where: { $0.pixelWidth == alignedW && $0.pixelHeight == alignedH && $0.width == alignedW / 2 && $0.height == alignedH / 2 }) {
                return exactHiDPI
            }
        }
        return modes.first(where: { $0.pixelWidth == alignedW && $0.pixelHeight == alignedH })
    }
}
