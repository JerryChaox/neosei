import Foundation
#if os(iOS)
import UIKit
#endif

/// Protocol version for wire compatibility checks.
public enum NeoseiProtocol {
    public static let version: UInt16 = 1
    public static let bonjourServiceType = "_neosei._tcp"
    public static let defaultControlPort: UInt16 = 47910
    public static let defaultMediaPort: UInt16 = 47911
    public static let packetMagic: UInt16 = 0x4E53 // "NS"
}

// MARK: - Display & Session Negotiation

/// Video encoding quality preset requested by the client.
/// Unknown future values decode as `nil` in `DisplaySpec` so older peers never fail the control channel.
public enum StreamQuality: String, Codable, Sendable, CaseIterable, Equatable {
    /// 8-bit 4:2:0, balanced bitrate ceiling (12 Mbps @ 60 Hz / 18 Mbps @ 120 Hz). Matches legacy hosts.
    case standard
    /// 8-bit 4:2:0, elevated bitrate ceiling (35 Mbps @ 60 Hz / 45 Mbps @ 120 Hz) for LAN & fast links.
    case high
    /// 4:4:4 chroma (no chroma subsampling) + elevated bitrate ceiling (40 Mbps @ 60 Hz / 50 Mbps @ 120 Hz)
    /// for crisp code and small UI text; falls back cleanly to 4:2:0 when hardware 4:4:4 is unavailable.
    case sharpText

    /// Quality to fall back to when 4:4:4 hardware encode or decode is unavailable.
    public var fallbackWithoutChroma444: StreamQuality {
        self == .sharpText ? .high : self
    }
}

/// Resolved bitrate ceiling, ABR backoff ladder, and chroma preference for a `(StreamQuality, refreshRate)` pair.
public struct StreamEncodingProfile: Sendable, Equatable {
    public let quality: StreamQuality
    public let refreshRate: Int
    public let prefersChroma444: Bool
    /// Target ceiling in bits per second.
    public let maxBitrate: Int
    /// Strictly descending ABR step-down ladder in bits per second, ending at a safe low-bandwidth floor.
    public let bitrateLadder: [Int]
    /// Step size in bits per second when ABR climbs back up after congestion clears.
    public let recoveryStepBitrate: Int

    public init(
        quality: StreamQuality,
        refreshRate: Int,
        prefersChroma444: Bool,
        maxBitrate: Int,
        bitrateLadder: [Int],
        recoveryStepBitrate: Int
    ) {
        self.quality = quality
        self.refreshRate = refreshRate
        self.prefersChroma444 = prefersChroma444
        self.maxBitrate = maxBitrate
        self.bitrateLadder = bitrateLadder
        self.recoveryStepBitrate = recoveryStepBitrate
    }

    public static func resolve(quality: StreamQuality, refreshRate: Int) -> StreamEncodingProfile {
        let clampedHz = min(max(refreshRate, DisplaySpec.refreshRateRange.lowerBound), DisplaySpec.refreshRateRange.upperBound)
        let highRefresh = clampedHz >= 120
        switch quality {
        case .standard:
            return StreamEncodingProfile(
                quality: .standard,
                refreshRate: clampedHz,
                prefersChroma444: false,
                maxBitrate: highRefresh ? 18_000_000 : 12_000_000,
                bitrateLadder: [8_000_000, 5_000_000, 3_000_000],
                recoveryStepBitrate: 2_000_000
            )
        case .high:
            return StreamEncodingProfile(
                quality: .high,
                refreshRate: clampedHz,
                prefersChroma444: false,
                maxBitrate: highRefresh ? 45_000_000 : 35_000_000,
                bitrateLadder: [25_000_000, 16_000_000, 10_000_000, 6_000_000, 3_000_000],
                recoveryStepBitrate: 4_000_000
            )
        case .sharpText:
            return StreamEncodingProfile(
                quality: .sharpText,
                refreshRate: clampedHz,
                prefersChroma444: true,
                maxBitrate: highRefresh ? 50_000_000 : 40_000_000,
                bitrateLadder: [28_000_000, 18_000_000, 12_000_000, 6_000_000, 3_000_000],
                recoveryStepBitrate: 4_000_000
            )
        }
    }

    /// Next lower bitrate on the ABR ladder, or nil if already at or below the floor.
    public func nextLowerBitrate(from current: Int) -> Int? {
        bitrateLadder.first(where: { $0 < current })
    }

    /// Next recovered bitrate when congestion has cleared, capped at `maxBitrate`.
    public func nextRecoveredBitrate(from current: Int) -> Int {
        min(maxBitrate, current + recoveryStepBitrate)
    }
}

public struct DisplaySpec: Codable, Sendable, Equatable {
    /// Physical backing pixel width requested for the virtual display.
    public let pixelWidth: Int
    /// Physical backing pixel height requested for the virtual display.
    public let pixelHeight: Int
    /// Logical scale factor (e.g., 2.0 for HiDPI, 3.0 for iPhone).
    public let scale: Double
    /// Target refresh rate in Hz (e.g., 60, 120).
    public let refreshRate: Int
    /// Preferred video codec.
    public let codec: VideoCodec
    /// Optional encoding quality tier. Absent on legacy peers (treated as `.standard`).
    public let quality: StreamQuality?

    public var effectiveQuality: StreamQuality { quality ?? .standard }

    public init(
        pixelWidth: Int,
        pixelHeight: Int,
        scale: Double = 2.0,
        refreshRate: Int = 60,
        codec: VideoCodec = .hevc,
        quality: StreamQuality? = nil
    ) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scale = scale
        self.refreshRate = refreshRate
        self.codec = codec
        self.quality = quality
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pixelWidth = try container.decode(Int.self, forKey: .pixelWidth)
        pixelHeight = try container.decode(Int.self, forKey: .pixelHeight)
        scale = try container.decode(Double.self, forKey: .scale)
        refreshRate = try container.decode(Int.self, forKey: .refreshRate)
        codec = try container.decode(VideoCodec.self, forKey: .codec)
        // A quality tier from a newer peer reads as nil (.standard), not as a failed message.
        quality = (try? container.decodeIfPresent(StreamQuality.self, forKey: .quality)) ?? nil
    }

    public static let pixelRange = 64...8192
    public static let refreshRateRange = 24...120

    /// A spec arrives off the wire; out-of-range values would otherwise reach display and encoder setup unchecked.
    public var sanitized: DisplaySpec {
        DisplaySpec(
            pixelWidth: min(max(pixelWidth, Self.pixelRange.lowerBound), Self.pixelRange.upperBound),
            pixelHeight: min(max(pixelHeight, Self.pixelRange.lowerBound), Self.pixelRange.upperBound),
            scale: scale,
            refreshRate: min(max(refreshRate, Self.refreshRateRange.lowerBound), Self.refreshRateRange.upperBound),
            codec: codec,
            quality: quality
        )
    }
}

/// What kind of device a client is, so the Mac can show it with the right icon. Absent from clients before 1.4.
public enum ClientPlatform: String, Codable, Sendable {
    case iPhone, iPad, mac

    #if os(iOS)
    public static var current: ClientPlatform { UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone }
    #else
    public static var current: ClientPlatform { .mac }
    #endif
}

public enum VideoCodec: String, Codable, Sendable {
    case hevc
    case h264
}

// MARK: - Input Events

public enum PointerAction: String, Codable, Sendable {
    case move
    case down
    case up
    case rightDown
    case rightUp
    case scroll
    case pinch
}

public struct KeyModifiers: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let shift   = KeyModifiers(rawValue: 1 << 0)
    public static let control = KeyModifiers(rawValue: 1 << 1)
    public static let option  = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)
}

public enum SystemGestureAction: String, Codable, Sendable {
    case missionControl, spaceLeft, spaceRight, appExpose
}

public enum InputEvent: Codable, Sendable, Equatable {
    /// Absolute normalized coordinates [0.0, 1.0] in virtual display space (Direct Touch mode).
    case absolutePointer(action: PointerAction, x: Double, y: Double, deltaX: Double = 0, deltaY: Double = 0)
    /// Relative cursor deltas in points (Trackpad mode).
    case relativePointer(action: PointerAction, dx: Double, dy: Double)
    /// macOS virtual key code (CGKeyCode) down/up.
    case key(keyCode: UInt16, isDown: Bool, modifiers: KeyModifiers)
    /// Direct Unicode text input (for iOS software keyboard / IME).
    case text(String)
    case systemGesture(SystemGestureAction)
}

// MARK: - Control Channel Messages

public enum PowerAction: String, Codable, Sendable {
    case lock, displaySleep, sleep, wake, setKeepAwakeOn, setKeepAwakeOff
}

/// What `ControlMessage.microphone` carries: mono Int16 little-endian PCM at a rate speech recognizers use natively.
public enum MicrophoneFormat {
    public static let sampleRate = 24_000.0
}

/// The key that wakes the Mac's own voice app (Voxt, Superwhisper…), pressed by the host while
/// the client's microphone is on.
public struct VoiceKey: Codable, Sendable, Equatable {
    /// A Mac key (virtual key code) with the modifiers held around it. A modifier key on its own is a key too:
    /// voice apps often listen for one, and tell its side apart.
    public struct Key: Codable, Sendable, Hashable {
        public var keyCode: UInt16
        public var modifiers: KeyModifiers

        public init(keyCode: UInt16, modifiers: KeyModifiers = []) {
            self.keyCode = keyCode
            self.modifiers = modifiers
        }

        public static let fn = Key(keyCode: 63)
        public static let rightOption = Key(keyCode: 61)
        public static let leftOption = Key(keyCode: 58)
        public static let rightCommand = Key(keyCode: 54)
        public static let rightControl = Key(keyCode: 62)
        public static let presets: [Key] = [.fn, .rightOption, .leftOption, .rightCommand, .rightControl]
    }

    /// How the voice app reads its key: a tap starts it and another ends it, or it listens while the key is held.
    public enum Trigger: String, Codable, Sendable, CaseIterable {
        case tap, hold
    }

    /// nil: the microphone wakes nothing.
    public var key: Key?
    public var trigger: Trigger

    public init(key: Key? = nil, trigger: Trigger = .tap) {
        self.key = key
        self.trigger = trigger
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // A key or trigger from a newer peer reads as none, not as a failed message.
        key = (try? container.decodeIfPresent(Key.self, forKey: .key)) ?? nil
        trigger = (try? container.decodeIfPresent(Trigger.self, forKey: .trigger)) ?? .tap
    }
}

public enum ControlMessage: Codable, Sendable, Equatable {
    case authChallenge(hostID: String, hostName: String, nonce: Data, ephemeralPublicKey: Data)
    case authResponse(clientID: String, clientName: String, publicKey: Data, ephemeralPublicKey: Data, signature: Data, autoTrustProof: Data?, pairingCode: String?, requestApproval: Bool? = nil, platform: String? = nil)
    case authResult(accepted: Bool, reason: String?)
    case hello(protocolVersion: UInt16, clientName: String, display: DisplaySpec, mediaUDPPort: UInt16, forceTakeOver: Bool? = nil)
    case welcome(protocolVersion: UInt16, hostName: String, activeDisplay: DisplaySpec, mediaUDPPort: UInt16, tailscaleHosts: [String]? = nil, macAddress: String? = nil, irohEndpointID: String? = nil, irohRelayURL: String? = nil)
    case sessionBusy(hostName: String, activeClientName: String)
    case requestPreview(maxWidth: Int)
    case previewFrame(hostName: String, width: Int, height: Int, jpegData: Data, activeClientName: String? = nil, curtainMode: Bool? = nil)
    case displayResize(DisplaySpec)
    case input(InputEvent)
    case clipboard(text: String)
    case setCursorVisible(Bool)
    case requestIDR
    case ping(nonce: UInt64, sentAtUs: UInt64)
    case pong(nonce: UInt64, clientSentAtUs: UInt64, serverReceivedAtUs: UInt64)
    case bye(reason: String)
    case powerAction(PowerAction)
    case unlockSession(password: String)
    /// `microphoneReady` is nil from a host that can't take a microphone, and false until its audio driver is installed.
    /// `voiceKey` is nil from a host that can't press one.
    /// `curtainMode` is nil from a host that doesn't support Curtain Mode or has no physical display.
    case hostState(isLocked: Bool, keepAwake: Bool, macAddress: String?, microphoneReady: Bool? = nil, voiceKey: VoiceKey? = nil, curtainMode: Bool? = nil)
    /// A chunk of the client's voice in `MicrophoneFormat`; an empty one ends the utterance.
    case microphone(Data)
    /// Asks for the audio driver, which the host installs once an administrator password is typed on its screen.
    case installMicrophone
    /// Sent only to a host whose `hostState` carries a `voiceKey`.
    case setVoiceKey(VoiceKey)
    /// Sent only to a host whose `hostState` carries a non-nil `curtainMode`.
    case setCurtainMode(Bool)
}

// MARK: - Media Packet Header (20 bytes, big-endian)

public enum MediaKind: UInt8, Sendable {
    case video = 1
    case audio = 2
}

public struct MediaFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let keyframe  = MediaFlags(rawValue: 1 << 0)
    public static let config    = MediaFlags(rawValue: 1 << 1) // VPS/SPS/PPS
    public static let endOfUnit = MediaFlags(rawValue: 1 << 2)
    public static let audioAAC  = MediaFlags(rawValue: 1 << 3) // 48kHz stereo AAC-LC (~96kbps)
}

/// Fixed 24-byte header for UDP/QUIC low-latency media packets (supports MTU fragmentation).
public struct MediaPacketHeader: Sendable, Equatable {
    public static let byteSize = 24

    public let kind: MediaKind
    public let flags: MediaFlags
    public let frameSeq: UInt32
    public let fragIndex: UInt16
    public let fragCount: UInt16
    public let timestampUs: UInt64
    public let payloadLength: UInt32

    public init(
        kind: MediaKind,
        flags: MediaFlags,
        frameSeq: UInt32,
        fragIndex: UInt16 = 0,
        fragCount: UInt16 = 1,
        timestampUs: UInt64,
        payloadLength: UInt32
    ) {
        self.kind = kind
        self.flags = flags
        self.frameSeq = frameSeq
        self.fragIndex = fragIndex
        self.fragCount = fragCount
        self.timestampUs = timestampUs
        self.payloadLength = payloadLength
    }

    public func serialize() -> Data {
        var data = Data(capacity: Self.byteSize)
        data.appendBigEndian(NeoseiProtocol.packetMagic)
        data.append(kind.rawValue)
        data.append(flags.rawValue)
        data.appendBigEndian(frameSeq)
        data.appendBigEndian(fragIndex)
        data.appendBigEndian(fragCount)
        data.appendBigEndian(timestampUs)
        data.appendBigEndian(payloadLength)
        return data
    }

    public static func deserialize(_ data: Data) -> MediaPacketHeader? {
        guard data.count >= Self.byteSize else { return nil }
        return data.withUnsafeBytes { raw -> MediaPacketHeader? in
            let magic = raw.loadUnaligned(fromByteOffset: 0, as: UInt16.self).bigEndian
            guard magic == NeoseiProtocol.packetMagic else { return nil }
            guard let kind = MediaKind(rawValue: raw.load(fromByteOffset: 2, as: UInt8.self)) else { return nil }
            let flags = MediaFlags(rawValue: raw.load(fromByteOffset: 3, as: UInt8.self))
            let frameSeq = raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian
            let fragIndex = raw.loadUnaligned(fromByteOffset: 8, as: UInt16.self).bigEndian
            let fragCount = raw.loadUnaligned(fromByteOffset: 10, as: UInt16.self).bigEndian
            let timestampUs = raw.loadUnaligned(fromByteOffset: 12, as: UInt64.self).bigEndian
            let payloadLength = raw.loadUnaligned(fromByteOffset: 20, as: UInt32.self).bigEndian
            return MediaPacketHeader(
                kind: kind,
                flags: flags,
                frameSeq: frameSeq,
                fragIndex: fragIndex,
                fragCount: fragCount,
                timestampUs: timestampUs,
                payloadLength: payloadLength
            )
        }
    }
}

/// Splits an encoded video/audio frame into MTU-safe UDP datagrams (default payload chunk 1180B to stay safe over WireGuard/Tailscale MTU 1280).
public enum MediaPacketizer {
    public static let defaultMaxPayloadBytes = 1180

    public static func fragment(
        payload: Data,
        kind: MediaKind,
        flags: MediaFlags,
        frameSeq: UInt32,
        timestampUs: UInt64,
        maxPayloadBytes: Int = defaultMaxPayloadBytes
    ) -> [Data] {
        let total = max(1, (payload.count + maxPayloadBytes - 1) / maxPayloadBytes)
        guard total <= Int(UInt16.max) else { return [] }

        var packets: [Data] = []
        packets.reserveCapacity(total)

        for i in 0..<total {
            let start = i * maxPayloadBytes
            let end = min(start + maxPayloadBytes, payload.count)
            let chunk = payload.subdata(in: start..<end)
            var pktFlags = flags
            if i == total - 1 {
                pktFlags.insert(.endOfUnit)
            }
            let header = MediaPacketHeader(
                kind: kind,
                flags: pktFlags,
                frameSeq: frameSeq,
                fragIndex: UInt16(i),
                fragCount: UInt16(total),
                timestampUs: timestampUs,
                payloadLength: UInt32(chunk.count)
            )
            var packet = header.serialize()
            packet.append(chunk)
            packets.append(packet)
        }
        return packets
    }
}

/// Reassembles fragmented UDP packets into complete frames, dropping stale incomplete frames cleanly.
public final class MediaReassembler: @unchecked Sendable {
    private struct PartialFrame {
        let kind: MediaKind
        let flags: MediaFlags
        let timestampUs: UInt64
        let fragCount: Int
        var chunks: [Data?]
        var receivedCount: Int
    }

    public struct AssembledFrame: Sendable {
        public let kind: MediaKind
        public let flags: MediaFlags
        public let frameSeq: UInt32
        public let timestampUs: UInt64
        public let payload: Data

        public init(kind: MediaKind, flags: MediaFlags, frameSeq: UInt32, timestampUs: UInt64, payload: Data) {
            self.kind = kind
            self.flags = flags
            self.frameSeq = frameSeq
            self.timestampUs = timestampUs
            self.payload = payload
        }
    }

    private var partials: [UInt32: PartialFrame] = [:]
    private var lastCompletedSeq: UInt32?
    private let maxBufferedFrames: Int

    public init(maxBufferedFrames: Int = 8) {
        self.maxBufferedFrames = maxBufferedFrames
    }

    public func ingest(_ datagram: Data) -> AssembledFrame? {
        guard let header = MediaPacketHeader.deserialize(datagram) else { return nil }
        let expectedEnd = MediaPacketHeader.byteSize + Int(header.payloadLength)
        guard datagram.count >= expectedEnd, header.fragCount > 0, header.fragIndex < header.fragCount else {
            return nil
        }

        let payloadSlice = datagram.subdata(in: MediaPacketHeader.byteSize..<expectedEnd)

        if header.fragCount == 1 {
            lastCompletedSeq = header.frameSeq
            pruneStale(before: header.frameSeq)
            return AssembledFrame(
                kind: header.kind,
                flags: header.flags,
                frameSeq: header.frameSeq,
                timestampUs: header.timestampUs,
                payload: payloadSlice
            )
        }

        var partial = partials[header.frameSeq] ?? PartialFrame(
            kind: header.kind,
            flags: header.flags,
            timestampUs: header.timestampUs,
            fragCount: Int(header.fragCount),
            chunks: Array(repeating: nil, count: Int(header.fragCount)),
            receivedCount: 0
        )
        // A datagram that disagrees with its frame's fragment count would index past the frame's chunks.
        guard partial.fragCount == Int(header.fragCount) else { return nil }

        let idx = Int(header.fragIndex)
        if partial.chunks[idx] == nil {
            partial.chunks[idx] = payloadSlice
            partial.receivedCount += 1
        }

        if partial.receivedCount == partial.fragCount {
            partials.removeValue(forKey: header.frameSeq)
            var full = Data()
            for chunk in partial.chunks {
                if let chunk { full.append(chunk) }
            }
            lastCompletedSeq = header.frameSeq
            pruneStale(before: header.frameSeq)
            return AssembledFrame(
                kind: partial.kind,
                flags: partial.flags,
                frameSeq: header.frameSeq,
                timestampUs: partial.timestampUs,
                payload: full
            )
        } else {
            partials[header.frameSeq] = partial
            if partials.count > maxBufferedFrames {
                if let oldest = partials.keys.min() {
                    partials.removeValue(forKey: oldest)
                }
            }
            return nil
        }
    }

    private func pruneStale(before seq: UInt32) {
        partials = partials.filter { $0.key > seq }
    }
}

/// Serializes/deserializes HEVC parameter sets (VPS, SPS, PPS) for `.config` media packets.
/// Video frame payloads use raw HVCC 4-byte big-endian length-prefixed NALUs directly from VideoToolbox.
public enum HEVCParameterSetCodec {
    public static func encode(_ parameterSets: [Data]) -> Data {
        var out = Data()
        out.append(UInt8(min(parameterSets.count, 255)))
        for ps in parameterSets.prefix(255) {
            out.appendBigEndian(UInt16(ps.count))
            out.append(ps)
        }
        return out
    }

    public static func decode(_ data: Data) -> [Data]? {
        guard !data.isEmpty else { return nil }
        let count = Int(data[data.startIndex])
        var offset = data.startIndex + 1
        var sets: [Data] = []
        sets.reserveCapacity(count)
        for _ in 0..<count {
            guard offset + 2 <= data.endIndex else { return nil }
            let len = (Int(data[offset]) << 8) | Int(data[offset + 1])
            offset += 2
            guard offset + len <= data.endIndex else { return nil }
            sets.append(data.subdata(in: offset..<(offset + len)))
            offset += len
        }
        return sets
    }
}

/// Adaptive bitrate controller that gates high bitrates behind direct paths (LAN, USB, Tailscale Direct,
/// iroh Direct P2P) and caps relayed iroh paths to a conservative relay-friendly ceiling.
public struct StreamBitrateController: Sendable, Equatable {
    public static let defaultRelayMaxBitrate = 4_000_000
    public static let bitrateLadder = [8_000_000, 5_000_000, 4_000_000, 3_000_000, 2_000_000, 1_500_000]
    public static let relayBitrateFloorLadder = [4_000_000, 3_000_000, 2_000_000, 1_500_000]
    public static let stepDownCooldownNs: UInt64 = 1_500_000_000
    public static let recoveryIdleNs: UInt64 = 5_000_000_000

    public static func directMaxBitrate(forRefreshRate refreshRate: Int) -> Int {
        refreshRate >= 120 ? 18_000_000 : 12_000_000
    }

    public let profile: StreamEncodingProfile
    public let directMaxBitrate: Int
    public let relayMaxBitrate: Int
    public private(set) var isRelayed: Bool
    public private(set) var targetBitrate: Int
    private var lastDropAt: UInt64 = 0
    private var lastStepDownAt: UInt64 = 0
    private var lastBitrateChangeAt: UInt64 = 0

    /// Active bitrate ceiling for the current transport path.
    public var maxBitrate: Int {
        isRelayed ? min(directMaxBitrate, relayMaxBitrate) : directMaxBitrate
    }

    public init(refreshRate: Int, isRelayed: Bool = false, relayMaxBitrate: Int = defaultRelayMaxBitrate) {
        self.init(
            profile: StreamEncodingProfile.resolve(quality: .standard, refreshRate: refreshRate),
            isRelayed: isRelayed,
            relayMaxBitrate: relayMaxBitrate
        )
    }

    public init(profile: StreamEncodingProfile, isRelayed: Bool = false, relayMaxBitrate: Int = defaultRelayMaxBitrate) {
        self.profile = profile
        self.directMaxBitrate = profile.maxBitrate
        self.relayMaxBitrate = relayMaxBitrate
        self.isRelayed = isRelayed
        self.targetBitrate = isRelayed ? min(profile.maxBitrate, relayMaxBitrate) : profile.maxBitrate
    }

    /// Switches between Direct and Relay ceilings. Returns the new target bitrate if the encoder should be updated.
    @discardableResult
    public mutating func setRelayed(_ relayed: Bool, at nowNs: UInt64) -> Int? {
        guard relayed != isRelayed else { return nil }
        isRelayed = relayed
        let cap = maxBitrate
        if relayed {
            guard targetBitrate > cap else { return nil }
            targetBitrate = cap
            lastBitrateChangeAt = nowNs
            return targetBitrate
        }
        // Upgrading Relay -> Direct: snap back immediately unless congestion just occurred.
        let recentDrop = lastDropAt != 0 && nowNs >= lastDropAt && nowNs - lastDropAt < Self.stepDownCooldownNs
        guard !recentDrop, targetBitrate < cap else { return nil }
        targetBitrate = cap
        lastBitrateChangeAt = nowNs
        return targetBitrate
    }

    /// Steps down the ladder after a transport congestion drop, at most once per cooldown interval.
    @discardableResult
    public mutating func noteCongestion(at nowNs: UInt64) -> Int? {
        lastDropAt = nowNs
        let cooledDown = lastStepDownAt == 0 || (nowNs >= lastStepDownAt && nowNs - lastStepDownAt >= Self.stepDownCooldownNs)
        let ladder = isRelayed
            ? Self.relayBitrateFloorLadder
            : (profile.bitrateLadder + Self.relayBitrateFloorLadder)
        guard cooledDown,
              let lower = ladder.first(where: { $0 < targetBitrate })
        else { return nil }
        lastStepDownAt = nowNs
        lastBitrateChangeAt = nowNs
        targetBitrate = lower
        return targetBitrate
    }

    /// Gently recovers bitrate after sustained drop-free operation, never exceeding the active path's `maxBitrate`.
    @discardableResult
    public mutating func recoverIfIdle(at nowNs: UInt64) -> Int? {
        let cap = maxBitrate
        guard targetBitrate < cap else { return nil }
        let dropIdle = lastDropAt == 0 || (nowNs >= lastDropAt && nowNs - lastDropAt >= Self.recoveryIdleNs)
        let changeIdle = lastBitrateChangeAt == 0 || (nowNs >= lastBitrateChangeAt && nowNs - lastBitrateChangeAt >= Self.recoveryIdleNs)
        guard dropIdle, changeIdle else { return nil }
        let step = isRelayed ? 1_000_000 : profile.recoveryStepBitrate
        let next = min(cap, targetBitrate + step)
        guard next != targetBitrate else { return nil }
        targetBitrate = next
        lastBitrateChangeAt = nowNs
        return targetBitrate
    }
}

private extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }
}
