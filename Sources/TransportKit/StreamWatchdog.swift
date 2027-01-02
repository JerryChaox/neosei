/// A ready loopback socket only proves that the local forwarder is alive. Require evidence
/// from both the host and the renderer, independently, using the client's monotonic clock.
public struct StreamWatchdog: Sendable {
    public enum Action: Equatable, Sendable {
        case none, requestKeyframe, reconnect
    }

    private let started: ContinuousClock.Instant
    private let resuming: Bool
    private var nextPong: UInt64
    private var lastPong: ContinuousClock.Instant?
    private var lastVideo: ContinuousClock.Instant?
    private var keyframeRequested: ContinuousClock.Instant?

    public init(firstPing: UInt64, resuming: Bool, now: ContinuousClock.Instant = .now) {
        started = now
        nextPong = firstPing
        self.resuming = resuming
    }

    /// Pongs queued before suspension and duplicate replies can't prove the new path works.
    @discardableResult
    public mutating func receivePong(_ nonce: UInt64, now: ContinuousClock.Instant = .now) -> Bool {
        guard nonce >= nextPong else { return false }
        nextPong = nonce &+ 1
        lastPong = now
        return true
    }

    public var hasRecovered: Bool { lastPong != nil && lastVideo != nil }
    public var isProbing: Bool { resuming && !hasRecovered }

    public mutating func check(videoAdvanced: Bool, now: ContinuousClock.Instant = .now) -> Action {
        if videoAdvanced {
            lastVideo = now
            keyframeRequested = nil
        }
        if isProbing, now - started >= .seconds(2) { return .reconnect }
        if now - (lastPong ?? started) >= .seconds(5) { return .reconnect }

        // ScreenCaptureKit can be silent indefinitely on a static desktop. The host re-encodes
        // its last image on request. Allow a cold media dial (tsnet alone can take 6s) more time.
        if let keyframeRequested {
            let grace: Duration = lastVideo == nil ? .seconds(6) : .seconds(4)
            if now - keyframeRequested >= grace { return .reconnect }
        } else {
            let idleLimit: Duration = lastVideo == nil ? .seconds(resuming ? 1 : 2) : .seconds(8)
            guard now - (lastVideo ?? started) >= idleLimit else { return .none }
            keyframeRequested = now
            return .requestKeyframe
        }
        return .none
    }
}

/// Suspension pauses retries. Only a working stream, a foreground transition or a manual
/// retry starts a new budget. A welcome followed by a dead media socket consumes an attempt.
public struct StreamRetries: Sendable {
    public private(set) var isSuspended = false
    private var attempts = 0

    public init() {}

    public mutating func suspend() { isSuspended = true }

    public mutating func resume() {
        isSuspended = false
        attempts = 0
    }

    public mutating func reset() { attempts = 0 }

    public mutating func nextDelay() -> Duration? {
        guard !isSuspended, attempts < 6 else { return nil }
        defer { attempts += 1 }
        return .milliseconds(min(500 << attempts, 4000))
    }
}
