import Foundation

/// Lifecycle state of the host's physical-screen privacy curtain.
public enum CurtainStatus: String, Codable, Sendable, Equatable {
    /// Headless Mac (no physical displays attached) — Curtain Mode is not applicable.
    case unavailable
    /// Physical display present, Curtain Mode disabled.
    case off
    /// Curtain Mode enabled while idle; physical screen stays visible until a remote stream begins.
    case armed
    /// Physical display(s) actively shielded during a live remote stream.
    case active
}

/// Pure, deterministic state machine governing when physical displays should be shielded.
public struct CurtainStateMachine: Sendable, Equatable {
    public struct Transition: Sendable, Equatable {
        public let previousStatus: CurtainStatus
        public let status: CurtainStatus
        public let previousWireState: Bool?
        public let wireState: Bool?

        public var shouldActivateShield: Bool { previousStatus != .active && status == .active }
        public var shouldDeactivateShield: Bool { previousStatus == .active && status != .active }
        public var wireStateChanged: Bool { previousWireState != wireState }
    }

    public private(set) var isEnabled: Bool
    public private(set) var isStreaming: Bool
    public private(set) var hasPhysicalDisplay: Bool
    /// True when a remote client toggled Curtain Mode on from its preview card before starting a stream,
    /// shielding the physical Mac immediately while keeping remote previews & streams 100% visible.
    public private(set) var isRemoteRequested: Bool

    public init(
        isEnabled: Bool = false,
        isStreaming: Bool = false,
        hasPhysicalDisplay: Bool = false,
        isRemoteRequested: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.isStreaming = isStreaming
        self.hasPhysicalDisplay = hasPhysicalDisplay
        self.isRemoteRequested = isRemoteRequested
    }

    public var status: CurtainStatus {
        guard hasPhysicalDisplay else { return .unavailable }
        if isRemoteRequested { return .active }
        guard isEnabled else { return .off }
        return isStreaming ? .active : .armed
    }

    public var isShieldActive: Bool {
        status == .active
    }

    /// Wire representation for `ControlMessage.hostState(curtainMode:)` and `.previewFrame(curtainMode:)`:
    /// `nil` on headless Macs, `true` when the shield is active (or armed while streaming), `false` otherwise.
    public var wireState: Bool? {
        switch status {
        case .unavailable: nil
        case .off, .armed: false
        case .active: true
        }
    }

    @discardableResult
    public mutating func setEnabled(_ enabled: Bool) -> Transition {
        transition {
            $0.isEnabled = enabled
            if !enabled { $0.isRemoteRequested = false }
        }
    }

    /// Toggled from a remote preview card (idle) or live stream: shields the physical Mac immediately on `true`,
    /// and lifts the shield immediately on `false`.
    @discardableResult
    public mutating func setRemoteRequested(_ enabled: Bool) -> Transition {
        transition {
            $0.isRemoteRequested = enabled
            $0.isEnabled = enabled
        }
    }

    @discardableResult
    public mutating func setStreaming(_ streaming: Bool) -> Transition {
        transition {
            $0.isStreaming = streaming
            if !streaming { $0.isRemoteRequested = false }
        }
    }

    @discardableResult
    public mutating func setHasPhysicalDisplay(_ hasPhysical: Bool) -> Transition {
        transition { $0.hasPhysicalDisplay = hasPhysical }
    }

    /// Local user pressed the emergency escape shortcut on the physical Mac.
    @discardableResult
    public mutating func localEscapeTriggered() -> Transition {
        transition {
            $0.isEnabled = false
            $0.isRemoteRequested = false
        }
    }

    private mutating func transition(_ mutate: (inout Self) -> Void) -> Transition {
        let oldStatus = status
        let oldWire = wireState
        mutate(&self)
        return Transition(
            previousStatus: oldStatus,
            status: status,
            previousWireState: oldWire,
            wireState: wireState
        )
    }
}

/// Detects local emergency-exit key sequences while Curtain Mode is shielding the physical screen:
/// either the instant chord `⌃⌥⌘C` or tapping `Esc` five times within two seconds.
public struct CurtainEscapeDetector: Sendable, Equatable {
    public static let chordKeyCode: UInt16 = MacKeyCode.c
    public static let chordModifiers: KeyModifiers = [.control, .option, .command]
    public static let requiredEscapeTaps = 5
    public static let escapeTapWindowSeconds: Double = 2.0

    private var escapeTimestamps: [Double] = []

    public init() {}

    /// Processes a local key-down event and returns `true` when the curtain should lift immediately.
    public mutating func handleKeyDown(keyCode: UInt16, modifiers: KeyModifiers, timestamp: Double) -> Bool {
        if keyCode == Self.chordKeyCode && modifiers == Self.chordModifiers {
            escapeTimestamps.removeAll(keepingCapacity: true)
            return true
        }
        if keyCode == MacKeyCode.escape && modifiers.isEmpty {
            let cutoff = timestamp - Self.escapeTapWindowSeconds
            escapeTimestamps.removeAll { $0 < cutoff || $0 > timestamp }
            escapeTimestamps.append(timestamp)
            if escapeTimestamps.count >= Self.requiredEscapeTaps {
                escapeTimestamps.removeAll(keepingCapacity: true)
                return true
            }
            return false
        }
        escapeTimestamps.removeAll(keepingCapacity: true)
        return false
    }

    public mutating func reset() {
        escapeTimestamps.removeAll(keepingCapacity: true)
    }
}
