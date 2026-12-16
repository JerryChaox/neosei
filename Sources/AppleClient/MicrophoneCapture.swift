#if os(iOS)
import AVFoundation
import SharedCore

/// Records this device's microphone as `MicrophoneFormat` chunks, with the Mac's own sound cancelled out of it.
final class MicrophoneCapture: @unchecked Sendable {
    /// Starting the voice processor takes long enough to stutter the stream if done on the main queue.
    private let queue = DispatchQueue(label: "com.neosei.client.microphone", qos: .userInitiated)
    // Confined to `queue`.
    private var engine: AVAudioEngine?
    private var observers: [NSObjectProtocol] = []
    private var pendingStop: DispatchWorkItem?

    /// - Parameters:
    ///   - prepare: puts the audio session in a state that can record.
    ///   - onChunk: called on an audio queue.
    ///   - onStopped: recording could not start, or the system ended it (a call, Siri, a route change).
    func start(prepare: @escaping @Sendable () -> Void, onChunk: @escaping @Sendable (Data) -> Void, onStopped: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            // Pressed again before the last recording wound down: carry on with it.
            pendingStop?.cancel()
            pendingStop = nil
            if engine?.isRunning == true { return }
            tearDown()
            prepare()
            let engine = AVAudioEngine()
            let input = engine.inputNode
            try? input.setVoiceProcessingEnabled(true)
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, let encoder = ChunkEncoder(from: format) else {
                onStopped()
                return
            }
            input.installTap(onBus: 0, bufferSize: 1_024, format: format) { buffer, _ in
                let chunk = encoder.encode(buffer)
                if !chunk.isEmpty { onChunk(chunk) }
            }
            engine.prepare()
            guard (try? engine.start()) != nil else {
                onStopped()
                return
            }
            self.engine = engine
            observers = [
                NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak engine] _ in
                    if engine?.isRunning != true { onStopped() }
                },
                NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { note in
                    if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue { onStopped() }
                },
            ]
        }
    }

    /// - Parameter completion: runs once nothing more will be recorded, unless recording starts again first.
    func stop(completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            pendingStop?.cancel()
            let stop = DispatchWorkItem { [self] in
                pendingStop = nil
                tearDown()
                completion()
            }
            pendingStop = stop
            // The tap hands over audio about 100 ms at a time: without the wait, the end of the last word is lost.
            queue.asyncAfter(deadline: .now() + .milliseconds(150), execute: stop)
        }
    }

    private func tearDown() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }
}

private final class ChunkEncoder: @unchecked Sendable {
    private let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: MicrophoneFormat.sampleRate, channels: 1, interleaved: true)!
    private let converter: AVAudioConverter

    init?(from input: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: input, to: output) else { return nil }
        // The voice processor can report several channels; the first is the processed voice.
        converter.channelMap = [0]
        self.converter = converter
    }

    func encode(_ buffer: AVAudioPCMBuffer) -> Data {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * output.sampleRate / buffer.format.sampleRate) + 64
        guard let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return Data() }
        var supplied = false
        converter.convert(to: result, error: nil) { _, status in
            status.pointee = supplied ? .noDataNow : .haveData
            defer { supplied = true }
            return supplied ? nil : buffer
        }
        return Data(bytes: result.int16ChannelData![0], count: Int(result.frameLength) * MemoryLayout<Int16>.size)
    }
}
#endif
