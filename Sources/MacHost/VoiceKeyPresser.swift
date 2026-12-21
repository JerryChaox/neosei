import CoreGraphics
import Foundation
import Observation
import SharedCore

/// Presses the key that wakes the Mac's own voice app: once as the client starts talking, and again (or lets go)
/// once its last word has played.
@MainActor @Observable
final class VoiceKeyPresser {
    private static let defaultsKey = "neosei.voiceKey"

    private(set) var setting: VoiceKey
    /// What was pressed, so changing the setting mid-utterance still ends the press that began it.
    @ObservationIgnored private var pressed: VoiceKey?
    @ObservationIgnored private var releasedAt: ContinuousClock.Instant?
    @ObservationIgnored private let source = CGEventSource(stateID: .hidSystemState)

    /// How long the next press should wait: a tap right after the last one reads as a double tap, or reaches a
    /// voice app still busy with the last utterance, and every later tap would then start what it meant to stop.
    var settleSeconds: Double {
        guard let releasedAt else { return 0 }
        return max(0, 1 - (ContinuousClock.now - releasedAt) / .seconds(1))
    }

    init() {
        setting = UserDefaults.standard.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(VoiceKey.self, from: $0) } ?? VoiceKey()
    }

    func set(_ key: VoiceKey) {
        setting = key
        UserDefaults.standard.set(try? JSONEncoder().encode(key), forKey: Self.defaultsKey)
    }

    var isPressed: Bool { pressed != nil }

    func press() {
        guard pressed == nil, let key = setting.key else { return }
        pressed = setting
        post(key, down: true)
        if setting.trigger == .tap { post(key, down: false) }
    }

    func release() {
        guard let pressed, let key = pressed.key else { return }
        self.pressed = nil
        if pressed.trigger == .tap { post(key, down: true) }
        post(key, down: false)
        releasedAt = .now
    }

    /// Presses or lets go of the key as a hand would: its modifiers go down first and up last.
    private func post(_ key: VoiceKey.Key, down: Bool) {
        let held = Self.heldKeys.filter { key.modifiers.contains($0.modifier) }.map(\.keyCode)
        let heldFlags = held.reduce(into: CGEventFlags()) { $0.formUnion(Self.modifierFlags[$1]!) }
        var flags = CGEventFlags()
        if down {
            for code in held {
                flags.formUnion(Self.modifierFlags[code]!)
                send(code, down: true, flags: flags)
            }
        }
        let own = down ? Self.modifierFlags[key.keyCode] ?? [] : []
        send(key.keyCode, down: down, flags: heldFlags.union(own))
        if !down {
            flags = heldFlags
            for code in held.reversed() {
                flags.subtract(Self.modifierFlags[code]!)
                send(code, down: false, flags: flags)
            }
        }
    }

    private func send(_ keyCode: CGKeyCode, down: Bool, flags: CGEventFlags) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { return }
        // Voice apps watch modifier changes, and tell left from right by the device bits.
        if Self.modifierFlags[keyCode] != nil { event.type = .flagsChanged }
        event.flags = flags.union(InputInjector.intrinsicFlags(of: keyCode))
        event.post(tap: .cghidEventTap)
    }

    /// Each modifier key's flag and side (IOKit's NX_DEVICE…KEYMASK bits).
    private static let modifierFlags: [CGKeyCode: CGEventFlags] = [
        63: .maskSecondaryFn,
        59: [.maskControl, CGEventFlags(rawValue: 0x1)], 62: [.maskControl, CGEventFlags(rawValue: 0x2000)],
        56: [.maskShift, CGEventFlags(rawValue: 0x2)], 60: [.maskShift, CGEventFlags(rawValue: 0x4)],
        58: [.maskAlternate, CGEventFlags(rawValue: 0x20)], 61: [.maskAlternate, CGEventFlags(rawValue: 0x40)],
        55: [.maskCommand, CGEventFlags(rawValue: 0x8)], 54: [.maskCommand, CGEventFlags(rawValue: 0x10)],
    ]

    /// The left-hand key that holds each modifier of a shortcut, in the order they go down.
    private static let heldKeys: [(modifier: KeyModifiers, keyCode: CGKeyCode)] = [
        (.control, 59), (.option, 58), (.shift, 56), (.command, 55),
    ]
}
