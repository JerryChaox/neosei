/// How much audio the client holds before playing, from how unevenly packets arrive: the spread between the
/// quickest and slowest trip from capture to arrival over the last few seconds. It grows at once when a packet
/// comes late, so playback stops running dry on cellular or behind a keyframe on the shared stream, and once the
/// network has been steady a while settles back to the floor gradually: the player trims latency by dropping
/// audio, and a gradual fall spreads that into single packets rather than one long gap.
public struct AudioJitterEstimator: Sendable {
    public static let floor = 0.04
    public static let ceiling = 0.3
    static let window = 10.0
    static let margin = 0.015
    /// How fast, in seconds per second, the target falls.
    static let settleRate = 0.02

    /// Seconds of audio to build up before playing.
    public private(set) var target = floor
    private var trips: [(arrival: Double, delay: Double)] = []
    private var lastTimestamp: Double?
    private var lastArrival: Double?

    public init() {}

    /// `timestamp` is the packet's capture time on the host's clock, `arrival` the local clock, both in seconds:
    /// the two clocks' offset cancels out of the spread.
    public mutating func record(timestamp: Double, arrival: Double) {
        // A capture clock that runs backwards means a new stream.
        if let lastTimestamp, timestamp < lastTimestamp { trips.removeAll() }
        lastTimestamp = timestamp
        while let first = trips.first, arrival - first.arrival > Self.window { trips.removeFirst() }
        trips.append((arrival, arrival - timestamp))
        let delays = trips.map(\.delay)
        let spread = min(Self.ceiling, max(Self.floor, delays.max()! - delays.min()! + Self.margin))
        target = max(spread, target - Self.settleRate * (arrival - (lastArrival ?? arrival)))
        lastArrival = arrival
    }
}
