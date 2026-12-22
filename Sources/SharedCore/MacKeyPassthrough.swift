import Foundation

/// Pure decision logic for macOS client `CGEventTap` keyboard passthrough.
///
/// When the Neosei macOS stream window is focused, a `CGEventTap` intercepts keyboard events before
/// WindowServer symbolic hotkeys (`⌘Tab`, `⌘Space`, `⌃←/→`, `⌃↑/↓`, `⌘⇧3/4/5`) or local launchers
/// (Raycast/Alfred) can steal them, forwarding exact key-down/key-up/modifier transitions to the remote Mac.
public enum MacKeyPassthrough {
    /// Matches `InputInjector.remoteEventTag` ("NSCRTN") so synthetic remote-injected events never loop.
    public static let remoteEventTag: Int64 = 0x4E53_4352_544E

    public enum KeyKind: Sendable, Equatable {
        case keyDown
        case keyUp
        case flagsChanged
    }

    public enum Decision: Sendable, Equatable {
        /// Let macOS / AppKit handle the event locally without forwarding.
        case passThrough
        /// Handle Neosei's local stream-chrome toggle (`⌃⌥H`) and swallow the event so the remote Mac ignores it.
        case toggleChrome(fireAction: Bool)
        /// Swallow locally and forward directly to the remote Mac.
        case forward(keyCode: UInt16, isDown: Bool, modifiers: KeyModifiers)
    }

    // Device-dependent modifier masks from IOKit/hidsystem/IOLLEvent.h.
    private static let deviceLeftControlMask: UInt64  = 0x0000_0001
    private static let deviceLeftShiftMask: UInt64    = 0x0000_0002
    private static let deviceRightShiftMask: UInt64   = 0x0000_0004
    private static let deviceLeftCommandMask: UInt64  = 0x0000_0008
    private static let deviceRightCommandMask: UInt64 = 0x0000_0010
    private static let deviceLeftOptionMask: UInt64   = 0x0000_0020
    private static let deviceRightOptionMask: UInt64  = 0x0000_0040
    private static let deviceRightControlMask: UInt64 = 0x0000_2000

    // Standard CGEventFlags device-independent masks.
    private static let maskAlphaShift: UInt64 = 0x0001_0000
    private static let maskShift: UInt64      = 0x0002_0000
    private static let maskControl: UInt64    = 0x0004_0000
    private static let maskAlternate: UInt64  = 0x0008_0000
    private static let maskCommand: UInt64    = 0x0010_0000

    private static let escapeKeyCode: UInt16 = 53
    private static let hKeyCode: UInt16 = 4
    private static let fnKeyCode: UInt16 = 63

    /// Decodes `KeyModifiers` from raw `CGEventFlags.rawValue`.
    public static func modifiers(fromRawFlags rawFlags: UInt64) -> KeyModifiers {
        var mods: KeyModifiers = []
        if rawFlags & maskCommand != 0 { mods.insert(.command) }
        if rawFlags & maskAlternate != 0 { mods.insert(.option) }
        if rawFlags & maskControl != 0 { mods.insert(.control) }
        if rawFlags & maskShift != 0 { mods.insert(.shift) }
        return mods
    }

    /// Determines whether a modifier key is pressed (`true`) or released (`false`) on a `.flagsChanged` event,
    /// accurately handling simultaneous left + right modifier presses via IOKit device masks.
    /// Returns `nil` for non-modifier or pass-through keys (such as `Fn/Globe` keyCode 63).
    public static func modifierIsDown(keyCode: UInt16, rawFlags: UInt64) -> Bool? {
        switch keyCode {
        case 55: // Left Command
            return resolveSidedModifier(rawFlags: rawFlags, generic: maskCommand, side: deviceLeftCommandMask, otherSide: deviceRightCommandMask)
        case 54: // Right Command
            return resolveSidedModifier(rawFlags: rawFlags, generic: maskCommand, side: deviceRightCommandMask, otherSide: deviceLeftCommandMask)
        case 56: // Left Shift
            return resolveSidedModifier(rawFlags: rawFlags, generic: maskShift, side: deviceLeftShiftMask, otherSide: deviceRightShiftMask)
        case 60: // Right Shift
            return resolveSidedModifier(rawFlags: rawFlags, generic: maskShift, side: deviceRightShiftMask, otherSide: deviceLeftShiftMask)
        case 58: // Left Option
            return resolveSidedModifier(rawFlags: rawFlags, generic: maskAlternate, side: deviceLeftOptionMask, otherSide: deviceRightOptionMask)
        case 61: // Right Option
            return resolveSidedModifier(rawFlags: rawFlags, generic: maskAlternate, side: deviceRightOptionMask, otherSide: deviceLeftOptionMask)
        case 59: // Left Control
            return resolveSidedModifier(rawFlags: rawFlags, generic: maskControl, side: deviceLeftControlMask, otherSide: deviceRightControlMask)
        case 62: // Right Control
            return resolveSidedModifier(rawFlags: rawFlags, generic: maskControl, side: deviceRightControlMask, otherSide: deviceLeftControlMask)
        case 57: // Caps Lock
            return (rawFlags & maskAlphaShift) != 0
        default:
            return nil
        }
    }

    private static func resolveSidedModifier(rawFlags: UInt64, generic: UInt64, side: UInt64, otherSide: UInt64) -> Bool {
        guard (rawFlags & generic) != 0 else { return false }
        if (rawFlags & side) != 0 { return true }
        // If only the opposite side's hardware bit is set, this side was just released.
        if (rawFlags & otherSide) != 0 { return false }
        // Synthetic events may carry only the generic mask without device-side bits.
        return true
    }

    /// Classifies a macOS `CGEventTap` keyboard event.
    public static func classify(
        kind: KeyKind,
        keyCode: UInt16,
        rawFlags: UInt64,
        isAutorepeat: Bool,
        isIntercepting: Bool,
        eventSourceUserData: Int64
    ) -> Decision {
        guard isIntercepting, eventSourceUserData != remoteEventTag else {
            return .passThrough
        }

        let mods = modifiers(fromRawFlags: rawFlags)

        switch kind {
        case .flagsChanged:
            // Keep Fn/Globe native so MacBook Fn+media/hardware combos continue working locally.
            guard keyCode != fnKeyCode, let isDown = modifierIsDown(keyCode: keyCode, rawFlags: rawFlags) else {
                return .passThrough
            }
            return .forward(keyCode: keyCode, isDown: isDown, modifiers: mods)

        case .keyDown, .keyUp:
            // Never trap macOS Force Quit (⌘⌥⎋) or Curtain Mode emergency escape (⌃⌥⌘⎋).
            if keyCode == escapeKeyCode && (mods == [.command, .option] || mods == [.control, .option, .command]) {
                return .passThrough
            }
            // Keep ⌃⌥H local for toggling the floating stream chrome.
            if keyCode == hKeyCode && mods == [.control, .option] {
                return .toggleChrome(fireAction: kind == .keyDown && !isAutorepeat)
            }
            return .forward(keyCode: keyCode, isDown: kind == .keyDown, modifiers: mods)
        }
    }
}
