import AVFoundation
import SharedCore
import TransportKit

/// Plays host system audio (48 kHz stereo AAC-LC, or legacy Int16 LE PCM) through a jitter buffer sized to the
/// network: it builds up `AudioJitterEstimator.target` before playing, at the start and whenever playback runs dry,
/// never holding a sound longer than that, and drops audio that would hold it more than `slack` beyond that, so it
/// never drifts far behind video.
final class AudioStreamPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let lock = NSLock()
    /// Held from deciding what to play until it is on the node, and across a flush. Completions take only `lock`.
    private let scheduling = NSLock()
    /// Playback is wanted; the engine itself may be down (interruption, route change, background).
    private var running = false
    private var muted = false
    #if os(iOS)
    private var recording = false
    #endif
    /// Scheduled on the node and not yet played.
    private var queuedFrames: AVAudioFrameCount = 0
    /// Building up the buffer before playing, in `held`.
    private var priming = true
    private var held: [AVAudioPCMBuffer] = []
    private var heldFrames: AVAudioFrameCount = 0
    /// Tells a priming deadline whether the priming it was set for is still on.
    private var primeEpoch = 0
    private var jitter = AudioJitterEstimator()
    /// Bumped whenever the node is stopped, so completions from flushed buffers are ignored.
    private var generation = 0
    private var observers: [NSObjectProtocol] = []
    /// Used only from the media receive queue, which delivers frames serially.
    private lazy var aacDecoder = AACDecoder(output: format)

    private static let bytesPerFrame = 4
    private static let sampleRate = 48_000.0
    private static let slack = 0.08

    init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        // Route changes (headphones, AirPlay) stop the engine; resume playback when that happens.
        // Delivered on the main queue, where every other engine start and stop happens.
        observers.append(NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.resumeIfRunning() })
        #if os(iOS)
        // A call or Siri stops the engine too; the system says when playback may come back.
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  type == AVAudioSession.InterruptionType.ended.rawValue,
                  let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt,
                  AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) else { return }
            self?.resumeIfRunning()
        })
        #endif
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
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
        lock.withLock { running = true }
        resumeIfRunning()
    }

    /// Starts the engine when playback is wanted and it is down: on start, and again after an
    /// interruption, a route change or a stretch in the background.
    func resumeIfRunning() {
        guard lock.withLock({ running }), !engine.isRunning else { return }
        #if os(iOS)
        activateSession()
        #endif
        scheduling.withLock {
            resetQueue()
            node.stop()
            engine.prepare()
            // Playing a node whose engine failed to start raises an Objective-C exception.
            guard (try? engine.start()) != nil else { return }
            node.play()
        }
    }

    #if os(iOS)
    /// The audio session is shared by playback and the microphone, so one place decides what it allows.
    func setRecording(_ on: Bool) {
        lock.withLock { recording = on }
        if lock.withLock({ running }) { activateSession() }
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        if lock.withLock({ recording }) {
            // Headphones stay on A2DP: their own microphone would drop the Mac's sound to call quality.
            try? session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        } else {
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        try? session.setPreferredIOBufferDuration(0.005)
        try? session.setActive(true)
    }
    #endif

    func stop() {
        let wasRunning = lock.withLock {
            defer { running = false }
            return running
        }
        flush()
        engine.stop()
        #if os(iOS)
        if wasRunning {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    func ingest(_ payload: Data, flags: MediaFlags, timestampUs: UInt64) {
        guard lock.withLock({ running && !muted }) else { return }
        let arrival = ProcessInfo.processInfo.systemUptime
        // AAC is decoded even when the buffer is full so the decoder's state stays continuous.
        let decoded = flags.contains(.audioAAC) ? aacDecoder?.decode(payload) : makePCMBuffer(payload)
        guard let buffer = decoded, buffer.frameLength > 0 else { return }
        scheduling.withLock {
            let (batch, token, deadline): ([AVAudioPCMBuffer], Int, (epoch: Int, after: Double)?) = lock.withLock {
                jitter.record(timestamp: Double(timestampUs) / 1_000_000, arrival: arrival)
                let target = AVAudioFrameCount(jitter.target * Self.sampleRate)
                if priming {
                    held.append(buffer)
                    heldFrames += buffer.frameLength
                    if heldFrames >= target { return (takeHeld(), generation, nil) }
                    guard held.count == 1 else { return ([], generation, nil) }
                    primeEpoch &+= 1
                    return ([], generation, (primeEpoch, jitter.target))
                }
                guard queuedFrames < target + AVAudioFrameCount(Self.slack * Self.sampleRate) else {
                    return ([], generation, nil)
                }
                queuedFrames += buffer.frameLength
                return ([buffer], generation, nil)
            }
            schedule(batch, token: token)
            if let deadline {
                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + deadline.after) { [weak self] in
                    self?.releaseHeld(epoch: deadline.epoch)
                }
            }
        }
    }

    /// Plays what is held once its first packet has waited the target, however little followed it: a short sound,
    /// or the end of one, would otherwise wait for the next.
    private func releaseHeld(epoch: Int) {
        scheduling.withLock {
            let (batch, token) = lock.withLock {
                (priming && primeEpoch == epoch && !held.isEmpty ? takeHeld() : [], generation)
            }
            schedule(batch, token: token)
        }
    }

    /// Call with `lock` held.
    private func takeHeld() -> [AVAudioPCMBuffer] {
        defer { held = []; heldFrames = 0; priming = false }
        queuedFrames += heldFrames
        return held
    }

    /// Call with `scheduling` held, so a flush can't come between deciding to play buffers and handing them over.
    private func schedule(_ batch: [AVAudioPCMBuffer], token: Int) {
        for buffer in batch {
            let frameCount = buffer.frameLength
            node.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
                guard let self else { return }
                self.lock.withLock {
                    guard self.generation == token else { return }
                    self.queuedFrames -= frameCount
                    if self.queuedFrames == 0 { self.priming = true }
                }
            }
        }
    }

    /// Call with `scheduling` held.
    private func resetQueue() {
        lock.withLock {
            generation &+= 1
            primeEpoch &+= 1
            queuedFrames = 0
            priming = true
            held = []
            heldFrames = 0
        }
    }

    private func flush() {
        scheduling.withLock {
            resetQueue()
            node.stop()
            if lock.withLock({ running }), engine.isRunning { node.play() }
        }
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
        // A zero-size compressed buffer raises.
        guard !packet.isEmpty else { return nil }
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
