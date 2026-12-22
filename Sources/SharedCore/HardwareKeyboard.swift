import Foundation

/// How iPad/iPhone hardware keyboards reach Mac system shortcuts that iPadOS intercepts globally
/// (⌘Tab for App Switcher, ⌘Space for Spotlight, ⌘H for Home, ⌘⇧3/4 for screenshots).
public enum HardwareShortcutMap: String, CaseIterable, Codable, Sendable, Hashable {
    /// ⌥Tab → ⌘Tab (with stateful hold-to-switch App Switcher) and ⌥Space → ⌘Space.
    /// Leaves ⌃Tab (browser/editor tabs) and ⌃Space (IDE completion) untouched.
    case option
    /// ⌃Tab → ⌘Tab (with stateful hold-to-switch App Switcher) and ⌃Space → ⌘Space.
    /// Leaves ⌥Space untouched for users whose Mac launcher uses ⌥Space.
    case control
    /// Swaps physical Control and Command (⌃ → Mac ⌘, ⌘ → Mac ⌃), letting ⌃Tab, ⌃Space, ⌃H,
    /// and ⌃⇧3/4 reach the Mac as ⌘ shortcuts while physical ⌘Tab/⌘Space stay with iPadOS.
    case swapControlCommand
    /// Raw 1:1 hardware key passthrough with no shortcut remapping.
    case off

    public var title: String {
        switch self {
        case .option: "Option"
        case .control: "Control"
        case .swapControlCommand: "Swap ⌃ & ⌘"
        case .off: "Off"
        }
    }

    public var subtitle: String? {
        switch self {
        case .option: "⌥Tab · ⌥Space"
        case .control: "⌃Tab · ⌃Space"
        case .swapControlCommand: "⌃ as ⌘"
        case .off: nil
        }
    }
}

public extension MacKeyCode {
    /// USB HID Keyboard/Keypad Page (0x07) usage → macOS virtual key code (ANSI/ISO/JIS).
    static let forHIDUsage: [Int: UInt16] = {
        var map: [Int: UInt16] = [:]
        for (offset, char) in "abcdefghijklmnopqrstuvwxyz1234567890".enumerated() {
            map[0x04 + offset] = forCharacter[char]
        }
        let punctuation: [(Int, Character)] = [
            (0x2C, " "), (0x2D, "-"), (0x2E, "="), (0x2F, "["), (0x30, "]"), (0x31, "\\"),
            (0x32, "\\"), // Non-US # / ~ shares physical backslash code on macOS
            (0x33, ";"), (0x34, "'"), (0x35, "`"), (0x36, ","), (0x37, "."), (0x38, "/"),
        ]
        for (usage, char) in punctuation { map[usage] = forCharacter[char] }
        let special: [Int: UInt16] = [
            0x28: returnKey, 0x29: escape, 0x2A: delete, 0x2B: tab, 0x39: capsLock,
            // F1–F12
            0x3A: 122, 0x3B: 120, 0x3C: 99, 0x3D: 118, 0x3E: 96, 0x3F: 97,
            0x40: 98, 0x41: 100, 0x42: 101, 0x43: 109, 0x44: 103, 0x45: 111,
            // Navigation & Help
            0x49: 114, // Insert → Help
            0x4A: 115, 0x4B: 116, 0x4C: 117, 0x4D: 119, 0x4E: 121,
            0x4F: rightArrow, 0x50: leftArrow, 0x51: downArrow, 0x52: upArrow,
            // Numeric keypad
            0x53: 71, // Num Lock / Clear
            0x54: 75, // Keypad /
            0x55: 67, // Keypad *
            0x56: 78, // Keypad -
            0x57: 69, // Keypad +
            0x58: 76, // Keypad Enter
            0x59: 83, 0x5A: 84, 0x5B: 85, 0x5C: 86, 0x5D: 87,
            0x5E: 88, 0x5F: 89, 0x60: 91, 0x61: 92, 0x62: 82,
            0x63: 65, // Keypad .
            0x64: 10, // ISO Section (§ / ±)
            0x67: 81, // Keypad =
            // F13–F20
            0x68: 105, 0x69: 107, 0x6A: 113, 0x6B: 106,
            0x6C: 64, 0x6D: 79, 0x6E: 80, 0x6F: 90,
            0x75: 114, // Help
            // International (JIS / Korean)
            0x87: 94,  // JIS Underscore
            0x89: 93,  // JIS Yen
            0x90: 104, // LANG1 (Kana / Hangul)
            0x91: 102, // LANG2 (Eisu / Hanja)
            // Left and right Control, Shift, Option, Command.
            0xE0: leftControl, 0xE1: leftShift, 0xE2: leftOption, 0xE3: leftCommand,
            0xE4: rightControl, 0xE5: rightShift, 0xE6: rightOption, 0xE7: rightCommand,
        ]
        map.merge(special) { $1 }
        return map
    }()
}

/// Platform-independent state machine translating iPad/iPhone hardware keyboard HID events and
/// `UIKeyCommand` interceptions into macOS `InputEvent` sequences without stuck keys or modifiers.
public struct HardwareKeyboardState: Sendable {
    public enum HIDUsage {
        public static let tab = 0x2B
        public static let space = 0x2C
        public static let period = 0x37
        public static let leftControl = 0xE0
        public static let leftShift = 0xE1
        public static let leftOption = 0xE2
        public static let leftCommand = 0xE3
        public static let rightControl = 0xE4
        public static let rightShift = 0xE5
        public static let rightOption = 0xE6
        public static let rightCommand = 0xE7
    }

    public struct PressResult: Sendable, Equatable {
        public let events: [InputEvent]
        public let consumedLatched: Bool
        public let recognized: Bool

        public init(events: [InputEvent], consumedLatched: Bool, recognized: Bool) {
            self.events = events
            self.consumedLatched = consumedLatched
            self.recognized = recognized
        }
    }

    public private(set) var map: HardwareShortcutMap
    /// Physical HID usages currently held down on the remote Mac → the Mac virtual key code sent.
    public private(set) var heldPhysicalKeys: [Int: UInt16] = [:]
    /// Physical trigger modifiers still held on the keyboard whose Mac key was released for a remap.
    private var suppressedPhysicalModifiers: Set<Int> = []
    /// Non-modifier keys whose key-down fired a one-shot sequence, so their key-up is ignored.
    private var swallowedKeyUps: Set<Int> = []
    /// Non-nil while a held substitute modifier (⌥ or ⌃) is holding virtual ⌘ on the Mac for App Switcher.
    public private(set) var virtualCommandTrigger: KeyModifiers?

    public init(map: HardwareShortcutMap = .option) {
        self.map = map
    }

    /// Switches remap mode, cleanly releasing any keys currently held on the Mac first.
    public mutating func setMap(_ newMap: HardwareShortcutMap) -> [InputEvent] {
        guard newMap != map else { return [] }
        let released = releaseAll()
        map = newMap
        return released
    }

    /// Translates a `pressesBegan` (`isDown: true`) or `pressesEnded`/`pressesCancelled` (`isDown: false`).
    public mutating func handlePress(
        hidUsage: Int,
        isDown: Bool,
        physicalModifiers: KeyModifiers,
        latchedModifiers: KeyModifiers = []
    ) -> PressResult {
        guard let macCode = mappedMacKeyCode(forHIDUsage: hidUsage) else {
            return PressResult(events: [], consumedLatched: false, recognized: false)
        }

        if let physMod = Self.physicalModifier(forHIDUsage: hidUsage) {
            let events = handleModifierPress(
                hidUsage: hidUsage,
                macCode: macCode,
                physicalModifier: physMod,
                isDown: isDown,
                physicalModifiers: physicalModifiers
            )
            return PressResult(events: events, consumedLatched: false, recognized: true)
        }

        if !isDown {
            if swallowedKeyUps.remove(hidUsage) != nil {
                return PressResult(events: [], consumedLatched: false, recognized: true)
            }
            guard let sentCode = heldPhysicalKeys.removeValue(forKey: hidUsage) else {
                // Already handled by UIKeyCommand or released on focus loss.
                return PressResult(events: [], consumedLatched: false, recognized: true)
            }
            return PressResult(
                events: [.key(keyCode: sentCode, isDown: false, modifiers: heldMacModifiers)],
                consumedLatched: false,
                recognized: true
            )
        }

        var events: [InputEvent] = []
        reconcileStaleModifiers(reportedPhysical: physicalModifiers, hidUsage: hidUsage, into: &events)

        let effectivePhysical = physicalModifiers.union(heldPhysicalModifiers)
        if let remapped = handleRemappedKeyDown(
            hidUsage: hidUsage,
            effectivePhysical: effectivePhysical,
            physicalModifiers: physicalModifiers,
            latchedModifiers: latchedModifiers,
            fromKeyCommand: false,
            into: &events
        ) {
            return PressResult(events: events, consumedLatched: remapped, recognized: true)
        }

        let mods = effectiveMacModifiers(from: physicalModifiers, latchedModifiers: latchedModifiers)
        heldPhysicalKeys[hidUsage] = macCode
        events.append(.key(keyCode: macCode, isDown: true, modifiers: mods))
        return PressResult(events: events, consumedLatched: !latchedModifiers.isEmpty, recognized: true)
    }

    /// Translates a `UIKeyCommand` (which fires once on key-down with no separate key-up callback).
    public mutating func handleInterceptedCommand(
        hidUsage: Int,
        physicalModifiers: KeyModifiers,
        latchedModifiers: KeyModifiers = []
    ) -> PressResult {
        guard let macCode = mappedMacKeyCode(forHIDUsage: hidUsage) else {
            return PressResult(events: [], consumedLatched: false, recognized: false)
        }

        var events: [InputEvent] = []
        reconcileStaleModifiers(reportedPhysical: physicalModifiers, hidUsage: hidUsage, into: &events)

        let effectivePhysical = physicalModifiers.union(heldPhysicalModifiers)
        if let remapped = handleRemappedKeyDown(
            hidUsage: hidUsage,
            effectivePhysical: effectivePhysical,
            physicalModifiers: physicalModifiers,
            latchedModifiers: latchedModifiers,
            fromKeyCommand: true,
            into: &events
        ) {
            return PressResult(events: events, consumedLatched: remapped, recognized: true)
        }

        let targetMods = effectiveMacModifiers(from: physicalModifiers, latchedModifiers: latchedModifiers)
        let missingForSystemKey = targetMods.subtracting(heldMacModifiers)
        if !missingForSystemKey.isEmpty, macCode == MacKeyCode.tab || macCode == MacKeyCode.space {
            // Spotlight and Dock App Switcher expect real modifier down/up edges when not already held.
            appendWrappedShortcut(macCode, modifiers: missingForSystemKey, baseHeld: heldMacModifiers, into: &events)
        } else {
            events.append(.key(keyCode: macCode, isDown: true, modifiers: targetMods))
            events.append(.key(keyCode: macCode, isDown: false, modifiers: heldMacModifiers))
        }
        return PressResult(events: events, consumedLatched: !latchedModifiers.isEmpty, recognized: true)
    }

    /// Releases every key and modifier currently held on the Mac (used on focus loss, scene deactivation,
    /// app resign-active, or overlay takeover).
    public mutating func releaseAll() -> [InputEvent] {
        var events: [InputEvent] = []

        // 1. Release non-modifier keys first while modifiers are still coherent.
        let regularUsages = heldPhysicalKeys.keys
            .filter { Self.physicalModifier(forHIDUsage: $0) == nil }
            .sorted()
        for usage in regularUsages {
            if let code = heldPhysicalKeys.removeValue(forKey: usage) {
                events.append(.key(keyCode: code, isDown: false, modifiers: heldMacModifiers))
            }
        }

        // 2. Release virtual Command (if App Switcher remap was held).
        if virtualCommandTrigger != nil {
            virtualCommandTrigger = nil
            events.append(.key(keyCode: MacKeyCode.leftCommand, isDown: false, modifiers: heldMacModifiers))
        }

        // 3. Release remaining physical modifier keys.
        let modifierUsages = heldPhysicalKeys.keys.sorted()
        for usage in modifierUsages {
            if let code = heldPhysicalKeys.removeValue(forKey: usage) {
                events.append(.key(keyCode: code, isDown: false, modifiers: heldMacModifiers))
            }
        }

        suppressedPhysicalModifiers.removeAll()
        swallowedKeyUps.removeAll()
        return events
    }

    /// True if any hardware key or virtual modifier is currently held on the remote Mac.
    public var hasHeldKeys: Bool {
        !heldPhysicalKeys.isEmpty || virtualCommandTrigger != nil || !suppressedPhysicalModifiers.isEmpty
    }

    // MARK: - Private helpers

    private var remapTriggerModifier: KeyModifiers? {
        switch map {
        case .option: .option
        case .control: .control
        case .swapControlCommand, .off: nil
        }
    }

    private var heldMacModifiers: KeyModifiers {
        var mods = heldPhysicalKeys.values.reduce(into: KeyModifiers()) { result, code in
            if let mod = MacKeyCode.modifier(forKeyCode: code) { result.insert(mod) }
        }
        if virtualCommandTrigger != nil { mods.insert(.command) }
        return mods
    }

    private var heldPhysicalModifiers: KeyModifiers {
        var mods: KeyModifiers = []
        for usage in heldPhysicalKeys.keys {
            if let mod = Self.physicalModifier(forHIDUsage: usage) { mods.insert(mod) }
        }
        for usage in suppressedPhysicalModifiers {
            if let mod = Self.physicalModifier(forHIDUsage: usage) { mods.insert(mod) }
        }
        return mods
    }

    private func mappedMacKeyCode(forHIDUsage usage: Int) -> UInt16? {
        if map == .swapControlCommand {
            switch usage {
            case HIDUsage.leftControl: return MacKeyCode.leftCommand
            case HIDUsage.rightControl: return MacKeyCode.rightCommand
            case HIDUsage.leftCommand: return MacKeyCode.leftControl
            case HIDUsage.rightCommand: return MacKeyCode.rightControl
            default: break
            }
        }
        return MacKeyCode.forHIDUsage[usage]
    }

    private func mappedModifiers(_ physical: KeyModifiers) -> KeyModifiers {
        guard map == .swapControlCommand else { return physical }
        var result = physical.subtracting([.control, .command])
        if physical.contains(.control) { result.insert(.command) }
        if physical.contains(.command) { result.insert(.control) }
        return result
    }

    private func effectiveMacModifiers(from physicalModifiers: KeyModifiers, latchedModifiers: KeyModifiers) -> KeyModifiers {
        var mapped = mappedModifiers(physicalModifiers)
        if let trigger = virtualCommandTrigger {
            mapped.remove(trigger)
            mapped.insert(.command)
        }
        return mapped.union(heldMacModifiers).union(latchedModifiers)
    }

    private mutating func handleModifierPress(
        hidUsage: Int,
        macCode: UInt16,
        physicalModifier: KeyModifiers,
        isDown: Bool,
        physicalModifiers: KeyModifiers
    ) -> [InputEvent] {
        if isDown {
            if suppressedPhysicalModifiers.contains(hidUsage) { return [] }
            if virtualCommandTrigger == physicalModifier {
                // Sibling key of the active App Switcher trigger (e.g. Right Option while Left Option holds ⌘).
                suppressedPhysicalModifiers.insert(hidUsage)
                return []
            }
            heldPhysicalKeys[hidUsage] = macCode
            var mods = mappedModifiers(physicalModifiers)
            if let trigger = virtualCommandTrigger {
                mods.remove(trigger)
                mods.insert(.command)
            }
            mods.formUnion(heldMacModifiers)
            return [.key(keyCode: macCode, isDown: true, modifiers: mods)]
        }

        if suppressedPhysicalModifiers.remove(hidUsage) != nil {
            if virtualCommandTrigger == physicalModifier,
               !isPhysicalModifierHeld(physicalModifier) {
                virtualCommandTrigger = nil
                return [.key(keyCode: MacKeyCode.leftCommand, isDown: false, modifiers: heldMacModifiers)]
            }
            return []
        }

        guard let sentCode = heldPhysicalKeys.removeValue(forKey: hidUsage) else { return [] }
        return [.key(keyCode: sentCode, isDown: false, modifiers: heldMacModifiers)]
    }

    /// Handles substitute remaps for hard-blocked iPadOS shortcuts (⌘Tab and ⌘Space).
    /// Returns `consumedLatched` if remapped, or `nil` when the key should pass through normally.
    private mutating func handleRemappedKeyDown(
        hidUsage: Int,
        effectivePhysical: KeyModifiers,
        physicalModifiers: KeyModifiers,
        latchedModifiers: KeyModifiers,
        fromKeyCommand: Bool,
        into events: inout [InputEvent]
    ) -> Bool? {
        guard let trigger = remapTriggerModifier else { return nil }

        // App Switcher: ⌥Tab / ⌥⇧Tab (or ⌃Tab / ⌃⇧Tab) → stateful ⌘Tab / ⌘⇧Tab.
        // Leave multi-modifier combos like ⌘⌥Tab or ⌃⌥Tab untouched.
        if hidUsage == HIDUsage.tab,
           effectivePhysical.contains(trigger),
           effectivePhysical.subtracting([trigger, .shift]).isEmpty {
            suppressHeldPhysicalModifier(trigger, into: &events)
            let extraShift: KeyModifiers = effectivePhysical.contains(.shift) ? .shift : []
            let hasPhysicalTrigger = isPhysicalModifierSuppressed(trigger)
            if hasPhysicalTrigger {
                if virtualCommandTrigger == nil {
                    virtualCommandTrigger = trigger
                    events.append(.key(keyCode: MacKeyCode.leftCommand, isDown: true, modifiers: heldMacModifiers.union(extraShift)))
                }
                let mods = heldMacModifiers.union(extraShift).union(latchedModifiers)
                if fromKeyCommand {
                    events.append(.key(keyCode: MacKeyCode.tab, isDown: true, modifiers: mods))
                    events.append(.key(keyCode: MacKeyCode.tab, isDown: false, modifiers: heldMacModifiers.union(extraShift)))
                } else {
                    heldPhysicalKeys[hidUsage] = MacKeyCode.tab
                    events.append(.key(keyCode: MacKeyCode.tab, isDown: true, modifiers: mods))
                }
            } else {
                // Trigger modifier wasn't observed going down (synthetic command): emit a clean one-shot tap.
                appendWrappedShortcut(MacKeyCode.tab, modifiers: [.command], baseHeld: heldMacModifiers.union(extraShift).union(latchedModifiers), into: &events)
                if !fromKeyCommand { swallowedKeyUps.insert(hidUsage) }
            }
            return !latchedModifiers.isEmpty
        }

        // Spotlight / Raycast: exact ⌥Space (or ⌃Space) → one-shot ⌘Space.
        if hidUsage == HIDUsage.space, effectivePhysical == trigger {
            suppressHeldPhysicalModifier(trigger, into: &events)
            let base = heldMacModifiers.union(latchedModifiers)
            if base.contains(.command) {
                events.append(.key(keyCode: MacKeyCode.space, isDown: true, modifiers: base))
                events.append(.key(keyCode: MacKeyCode.space, isDown: false, modifiers: heldMacModifiers))
            } else {
                appendWrappedShortcut(MacKeyCode.space, modifiers: [.command], baseHeld: base, into: &events)
            }
            if !fromKeyCommand { swallowedKeyUps.insert(hidUsage) }
            return !latchedModifiers.isEmpty
        }

        return nil
    }

    /// Releases any tracked modifier whose key-up iPadOS silently dropped (for example after ⌘⇧3/4
    /// screenshots or Globe overlays that never resigned active).
    private mutating func reconcileStaleModifiers(
        reportedPhysical: KeyModifiers,
        hidUsage: Int,
        into events: inout [InputEvent]
    ) {
        let allModifiers: [KeyModifiers] = [.shift, .control, .option, .command]
        for mod in allModifiers {
            // iPadOS strips .command from UIKey.modifierFlags on ⌘-period (Cancel).
            if mod == .command && hidUsage == HIDUsage.period { continue }
            guard !reportedPhysical.contains(mod) else { continue }

            // Release stale physical modifier keys on the Mac.
            let staleUsages = heldPhysicalKeys.keys
                .filter { Self.physicalModifier(forHIDUsage: $0) == mod }
                .sorted()
            for usage in staleUsages {
                if let code = heldPhysicalKeys.removeValue(forKey: usage) {
                    events.append(.key(keyCode: code, isDown: false, modifiers: heldMacModifiers))
                }
            }

            // Clear stale suppressed trigger modifiers and virtual Command.
            let staleSuppressed = suppressedPhysicalModifiers.filter { Self.physicalModifier(forHIDUsage: $0) == mod }
            if !staleSuppressed.isEmpty {
                suppressedPhysicalModifiers.subtract(staleSuppressed)
                if virtualCommandTrigger == mod {
                    virtualCommandTrigger = nil
                    events.append(.key(keyCode: MacKeyCode.leftCommand, isDown: false, modifiers: heldMacModifiers))
                }
            }
        }
    }

    private mutating func suppressHeldPhysicalModifier(_ modifier: KeyModifiers, into events: inout [InputEvent]) {
        let matching = heldPhysicalKeys.keys
            .filter { Self.physicalModifier(forHIDUsage: $0) == modifier }
            .sorted()
        for usage in matching {
            if let code = heldPhysicalKeys.removeValue(forKey: usage) {
                suppressedPhysicalModifiers.insert(usage)
                events.append(.key(keyCode: code, isDown: false, modifiers: heldMacModifiers))
            }
        }
    }

    private func isPhysicalModifierHeld(_ modifier: KeyModifiers) -> Bool {
        heldPhysicalKeys.keys.contains { Self.physicalModifier(forHIDUsage: $0) == modifier }
            || isPhysicalModifierSuppressed(modifier)
    }

    private func isPhysicalModifierSuppressed(_ modifier: KeyModifiers) -> Bool {
        suppressedPhysicalModifiers.contains { Self.physicalModifier(forHIDUsage: $0) == modifier }
    }

    private func appendWrappedShortcut(
        _ keyCode: UInt16,
        modifiers: KeyModifiers,
        baseHeld: KeyModifiers,
        into events: inout [InputEvent]
    ) {
        let pairs = MacKeyCode.modifierKeyCodes(for: modifiers)
        var active = baseHeld
        for (flag, code) in pairs {
            active.insert(flag)
            events.append(.key(keyCode: code, isDown: true, modifiers: active))
        }
        events.append(.key(keyCode: keyCode, isDown: true, modifiers: active))
        events.append(.key(keyCode: keyCode, isDown: false, modifiers: active))
        for (flag, code) in pairs.reversed() {
            active.remove(flag)
            events.append(.key(keyCode: code, isDown: false, modifiers: active))
        }
    }

    public static func physicalModifier(forHIDUsage usage: Int) -> KeyModifiers? {
        switch usage {
        case HIDUsage.leftControl, HIDUsage.rightControl: .control
        case HIDUsage.leftShift, HIDUsage.rightShift: .shift
        case HIDUsage.leftOption, HIDUsage.rightOption: .option
        case HIDUsage.leftCommand, HIDUsage.rightCommand: .command
        default: nil
        }
    }
}
