import AVFAudio
import Foundation

/// Re-chunks 48 kHz stereo Int16 PCM into 1024-frame AAC-LC access units (~96 kbps).
/// Not thread-safe: confine each instance to one serial queue.
final class AACEncoder {
    struct Packet { let data: Data; let timestampUs: UInt64 }

    private static let sampleRate = 48_000.0
    private static let channels: AVAudioChannelCount = 2
    private static let framesPerPacket: AVAudioFrameCount = 1024

    private let converter: AVAudioConverter
    private let aacFormat: AVAudioFormat
    private let chunk: AVAudioPCMBuffer
    /// Interleaved samples waiting for a full access unit, and the capture time of the first one.
    private var pending: [Int16] = []
    private var pendingStartUs = 0.0

    init?() {
        guard let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Self.sampleRate,
                                            channels: Self.channels, interleaved: true)
        else { return nil }
        var description = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: AudioFormatFlags(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: Self.framesPerPacket,
            mBytesPerFrame: 0,
            mChannelsPerFrame: Self.channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let aacFormat = AVAudioFormat(streamDescription: &description),
              let converter = AVAudioConverter(from: pcmFormat, to: aacFormat),
              let chunk = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: Self.framesPerPacket)
        else { return nil }
        converter.bitRate = 96_000
        self.converter = converter
        self.aacFormat = aacFormat
        self.chunk = chunk
    }

    func reset() {
        converter.reset()
        discardPending()
    }

    /// Drops a partial access unit, so the next one starts at a fresh timestamp after a gap in the input.
    func discardPending() {
        pending.removeAll(keepingCapacity: true)
    }

    func encode(interleavedPCM pcm: Data, timestampUs: UInt64) -> [Packet] {
        if pending.isEmpty { pendingStartUs = Double(timestampUs) }
        pcm.withUnsafeBytes { pending.append(contentsOf: $0.bindMemory(to: Int16.self)) }

        let samplesPerPacket = Int(Self.framesPerPacket * Self.channels)
        var packets: [Packet] = []
        while pending.count >= samplesPerPacket {
            pending.withUnsafeBufferPointer { source in
                chunk.int16ChannelData![0].update(from: source.baseAddress!, count: samplesPerPacket)
            }
            pending.removeFirst(samplesPerPacket)
            chunk.frameLength = Self.framesPerPacket
            let timestamp = UInt64(pendingStartUs)
            pendingStartUs += Double(Self.framesPerPacket) / Self.sampleRate * 1_000_000
            packets += convertChunk().map { Packet(data: $0, timestampUs: timestamp) }
        }
        return packets
    }

    private func convertChunk() -> [Data] {
        let output = AVAudioCompressedBuffer(format: aacFormat, packetCapacity: 4,
                                             maximumPacketSize: max(converter.maximumOutputPacketSize, 1536))
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { [chunk] _, inputStatus in
            guard !supplied else {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return chunk
        }
        guard status != .error, let descriptions = output.packetDescriptions else {
            if let error { hostLog.error("AAC encode failed: \(error.localizedDescription, privacy: .public)") }
            return []
        }
        return (0..<Int(output.packetCount)).map { index in
            let description = descriptions[index]
            return Data(bytes: output.data.advanced(by: Int(description.mStartOffset)), count: Int(description.mDataByteSize))
        }
    }
}
