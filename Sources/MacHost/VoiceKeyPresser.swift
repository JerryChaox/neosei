import CoreGraphics
import Foundation
import SharedCore

/// Presses the key that wakes the Mac's own voice app: once as the client starts talking, and again (or lets go)
/// once its last word has played.
@MainActor
final class VoiceKeyPresser {
    private static let defaultsKey = "neosei.voiceKey"

    private(set) var setting: VoiceKey
    /// What was pressed, so changing the setting mid-utterance still ends the press that began it.
    private var pressed: VoiceKey?
    private var releasedAt: ContinuousClock.Instant?
    private let source = CGEventSource(stateID: .hidSystemState)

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

    private func post(_ key: VoiceKey.Key, down: Bool) {
        let event = CGEvent(keyboardEventSource: source, virtualKey: key.keyCode, keyDown: down)
        // Voice apps watch modifier changes, and tell left from right by the device bits.
        event?.type = .flagsChanged
        event?.flags = down ? key.flags : []
        event?.post(tap: .cghidEventTap)
    }
}

private extension VoiceKey.Key {
    var keyCode: CGKeyCode {
        switch self {
        case .fn: 63
        case .rightOption: 61
        case .leftOption: 58
        case .rightCommand: 54
        case .rightControl: 62
        }
    }

    /// The modifier and its side (IOKit's NX_DEVICE…KEYMASK bits).
    var flags: CGEventFlags {
        switch self {
        case .fn: .maskSecondaryFn
        case .rightOption: [.maskAlternate, CGEventFlags(rawValue: 0x40)]
        case .leftOption: [.maskAlternate, CGEventFlags(rawValue: 0x20)]
        case .rightCommand: [.maskCommand, CGEventFlags(rawValue: 0x10)]
        case .rightControl: [.maskControl, CGEventFlags(rawValue: 0x2000)]
        }
    }
}
