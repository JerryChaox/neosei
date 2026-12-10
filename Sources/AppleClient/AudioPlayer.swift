import AVFoundation
import SharedCore
import TransportKit

/// Plays host system audio (48 kHz stereo AAC-LC, or legacy Int16 LE PCM) with a jitter buffer
/// capped near 60 ms, so audio never drifts behind video: late chunks are dropped rather than queued.
final class AudioStreamPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let lock = NSLock()
    private var running = false
    private var muted = false
    private var queuedFrames: AVAudioFrameCount = 0
    /// Bumped whenever the node is stopped, so completions from flushed buffers are ignored.
    private var generation = 0
    private var configObserver: NSObjectProtocol?
    /// Used only from the media receive queue, which delivers frames serially.
    private lazy var aacDecoder = AACDecoder(output: format)

    private static let bytesPerFrame = 4
    private static let maxQueuedFrames: AVAudioFrameCount = 2_880 // 60 ms

    init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        // Route changes (headphones, AirPlay) stop the engine; resume playback when that happens.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in self?.restartIfRunning() }
    }

    deinit {
        configObserver.map(NotificationCenter.default.removeObserver)
        engine.stop()
    }

    var isMuted: Bool {
        get { lock.withLock { muted } }
        set {
            lock.withLock { muted = newValue }
            if newValue { flush() }
        }
    }

    func start() {
        guard !lock.withLock({ running }) else { return }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setPreferredIOBufferDuration(0.005)
        try? session.setActive(true)
        #endif
        engine.prepare()
        guard (try? engine.start()) != nil else { return }
        node.play()
        lock.withLock { running = true }
    }

    func stop() {
        lock.withLock { running = false }
        flush()
        engine.stop()
    }

    func ingest(_ payload: Data, flags: MediaFlags) {
        guard lock.withLock({ running && !muted }) else { return }
        // AAC is decoded even when the queue is full so the decoder's state stays continuous.
        let decoded = flags.contains(.audioAAC) ? aacDecoder?.decode(payload) : makePCMBuffer(payload)
        guard let buffer = decoded, buffer.frameLength > 0 else { return }
        let frameCount = buffer.frameLength
        let token: Int? = lock.withLock {
            guard queuedFrames < Self.maxQueuedFrames else { return nil }
            queuedFrames += frameCount
            return generation
        }
        guard let token else { return }
        node.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock {
                if self.generation == token { self.queuedFrames -= frameCount }
            }
        }
    }

    private func flush() {
        lock.withLock {
            generation &+= 1
            queuedFrames = 0
        }
        node.stop()
        if lock.withLock({ running }) { node.play() }
    }

    private func restartIfRunning() {
        guard lock.withLock({ running }), !engine.isRunning else { return }
        lock.withLock {
            generation &+= 1
            queuedFrames = 0
        }
        engine.prepare()
        try? engine.start()
        node.play()
    }

    private func makePCMBuffer(_ payload: Data) -> AVAudioPCMBuffer? {
        let frameCount = AVAudioFrameCount(payload.count / Self.bytesPerFrame)
        guard frameCount > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = frameCount
        let left = channels[0], right = channels[1]
        payload.withUnsafeBytes { raw in
            for i in 0..<Int(frameCount) {
                let offset = i * Self.bytesPerFrame
                left[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int16.self))) / 32_768
                right[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 2, as: Int16.self))) / 32_768
            }
        }
        return buffer
    }
}

/// Decodes raw AAC-LC access units (48 kHz stereo, 1024 frames each) to the player's Float32 format.
private final class AACDecoder {
    private let converter: AVAudioConverter
    private let inputFormat: AVAudioFormat
    private let output: AVAudioFormat

    init?(output: AVAudioFormat) {
        var description = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let inputFormat = AVAudioFormat(streamDescription: &description),
              let converter = AVAudioConverter(from: inputFormat, to: output) else { return nil }
        self.inputFormat = inputFormat
        self.converter = converter
        self.output = output
    }

    func decode(_ packet: Data) -> AVAudioPCMBuffer? {
        let input = AVAudioCompressedBuffer(format: inputFormat, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count)
        )
        guard let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 2048) else { return nil }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: pcm, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return input
        }
        return status == .error ? nil : pcm
    }
}
