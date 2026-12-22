// The Mac's virtual key codes: what the client sends and the host posts, and how a shortcut is written.

/// macOS virtual key codes (ANSI layout) — what the host feeds to `CGEvent(keyboardEventSource:)`.
public enum MacKeyCode {
    public static let returnKey: UInt16 = 36
    public static let period: UInt16 = 47
    public static let tab: UInt16 = 48
    public static let space: UInt16 = 49
    public static let delete: UInt16 = 51
    public static let escape: UInt16 = 53
    public static let rightCommand: UInt16 = 54
    public static let leftCommand: UInt16 = 55
    public static let leftShift: UInt16 = 56
    public static let capsLock: UInt16 = 57
    public static let leftOption: UInt16 = 58
    public static let leftControl: UInt16 = 59
    public static let rightShift: UInt16 = 60
    public static let rightOption: UInt16 = 61
    public static let rightControl: UInt16 = 62
    public static let c: UInt16 = 8
    public static let v: UInt16 = 9
    public static let leftArrow: UInt16 = 123
    public static let rightArrow: UInt16 = 124
    public static let downArrow: UInt16 = 125
    public static let upArrow: UInt16 = 126

    public static func modifier(forKeyCode keyCode: UInt16) -> KeyModifiers? {
        switch keyCode {
        case leftCommand, rightCommand: .command
        case leftShift, rightShift: .shift
        case leftOption, rightOption: .option
        case leftControl, rightControl: .control
        default: nil
        }
    }

    public static func modifierKeyCodes(for modifiers: KeyModifiers) -> [(modifier: KeyModifiers, keyCode: UInt16)] {
        var result: [(KeyModifiers, UInt16)] = []
        if modifiers.contains(.control) { result.append((.control, leftControl)) }
        if modifiers.contains(.option) { result.append((.option, leftOption)) }
        if modifiers.contains(.shift) { result.append((.shift, leftShift)) }
        if modifiers.contains(.command) { result.append((.command, leftCommand)) }
        return result
    }

    public static let forCharacter: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
        " ": 49, "`": 50,
    ]
}

extension VoiceKey.Key {
    /// A preset's name, or the shortcut as a Mac menu writes it, such as ⌃⌥Space.
    public var title: String {
        switch self {
        case .fn: "Fn"
        case .rightOption: "Right Option"
        case .leftOption: "Left Option"
        case .rightCommand: "Right Command"
        case .rightControl: "Right Control"
        default: shortcut
        }
    }

    public var shortcut: String {
        Self.modifierKeys.filter { modifiers.contains($0.modifier) }.map(\.symbol).joined() + (Self.names[keyCode] ?? "")
    }

    /// In the order a Mac writes them, each with the left-hand key that holds it.
    public static let modifierKeys: [(modifier: KeyModifiers, symbol: String, keyCode: UInt16)] = [
        (.control, "⌃", 59), (.option, "⌥", 58), (.shift, "⇧", 56), (.command, "⌘", 55),
    ]

    public static let functionKeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]

    public static let names: [UInt16: String] = {
        var names: [UInt16: String] = [
            49: "Space", 36: "Return", 48: "Tab", 53: "Escape", 51: "Delete", 63: "Fn",
            62: "⌃", 61: "⌥", 60: "⇧", 54: "⌘",
        ]
        for (char, code) in MacKeyCode.forCharacter where char != " " { names[code] = char.uppercased() }
        for (number, code) in functionKeys.enumerated() { names[code] = "F\(number + 1)" }
        for modifier in modifierKeys { names[modifier.keyCode] = modifier.symbol }
        return names
    }()
}
