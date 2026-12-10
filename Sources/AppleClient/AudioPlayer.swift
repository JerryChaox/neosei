import AVFoundation
import SharedCore
import TransportKit

/// Plays host system audio (48 kHz stereo Int16 LE PCM) with a jitter buffer capped near 60 ms,
/// so audio never drifts behind video: late chunks are dropped rather than queued.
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

    func ingest(_ frame: MediaReassembler.AssembledFrame) {
        guard frame.kind == .audio else { return }
        let frameCount = AVAudioFrameCount(frame.payload.count / Self.bytesPerFrame)
        let token: Int? = lock.withLock {
            guard running, !muted, frameCount > 0, queuedFrames < Self.maxQueuedFrames else { return nil }
            queuedFrames += frameCount
            return generation
        }
        guard let token, let buffer = makeBuffer(frame.payload, frameCount: frameCount) else { return }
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

    private func makeBuffer(_ payload: Data, frameCount: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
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
