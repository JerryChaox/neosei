import AppKit
import CoreGraphics
import SharedCore

/// Posts remote input as CGEvents confined to the virtual display's global bounds.
@MainActor
final class InputInjector {
    /// Stamped onto every CGEvent posted by Neosei so Curtain Mode's event tap passes remote input through.
    static let remoteEventTag: Int64 = 0x4E53_4352_544E // "NSCRTN"

    private var displayID: CGDirectDisplayID
    private let source = CGEventSource(stateID: .hidSystemState)
    private var cursor: CGPoint
    private var leftDown = false
    private var rightDown = false
    /// Keys the client holds, so they can be let go if it disappears before sending the key-up.
    private var keysDown: Set<CGKeyCode> = []
    private var lastClick = (time: TimeInterval(0), point: CGPoint.zero, count: Int64(0))
    /// CGEvent deltas are integral; the fraction rides along to the next event so slow motion isn't rounded away.
    private var deltaCarry = CGVector.zero
    private var scrollCarry = CGVector.zero

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
        let bounds = CGDisplayBounds(displayID)
        cursor = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    /// Refreshes the target display ID and re-clamps the tracked cursor after mirroring or display resize.
    func updateDisplay(_ newDisplayID: CGDirectDisplayID? = nil) {
        if let newDisplayID {
            displayID = newDisplayID
        }
        guard let bounds = displayBounds else { return }
        if !bounds.contains(cursor) {
            cursor = CGPoint(x: bounds.midX, y: bounds.midY)
        } else {
            cursor = clamped(cursor, to: bounds)
        }
        deltaCarry = .zero
        scrollCarry = .zero
    }

    func inject(_ event: InputEvent) {
        switch event {
        case let .absolutePointer(action, x, y, deltaX, deltaY):
            guard let bounds = displayBounds else { return }
            let target = clamped(CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height), to: bounds)
            // Apps that track drags by delta rather than position see none unless the event carries it.
            let delta = CGVector(dx: target.x - cursor.x, dy: target.y - cursor.y)
            cursor = target
            pointer(action, scroll: CGVector(dx: deltaX, dy: deltaY), delta: delta)
        case let .relativePointer(action, dx, dy):
            guard let bounds = displayBounds else { return }
            if action == .scroll {
                pointer(action, scroll: CGVector(dx: dx, dy: dy))
            } else {
                let delta = CGVector(dx: Self.bounded(dx), dy: Self.bounded(dy))
                if delta != .zero { cursor = clamped(CGPoint(x: cursor.x + delta.dx, y: cursor.y + delta.dy), to: bounds) }
                pointer(action, delta: delta)
            }
        case let .key(keyCode, isDown, modifiers):
            if Self.modifierFlag(of: keyCode) != nil {
                // With both Shifts down, the Mac client reports the first one's release as another press.
                let current = Self.flags(modifiers)
                keysDown = keysDown.filter { Self.modifierFlag(of: $0).map(current.contains) ?? true }
            }
            if isDown {
                keysDown.insert(keyCode)
            } else {
                keysDown.remove(keyCode)
            }
            let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown)
            // A modifier latched on the client never gets a key-up of its own, so the key's must not carry it.
            event?.flags = (isDown ? Self.flags(modifiers) : heldModifiers).union(Self.intrinsicFlags(of: keyCode))
            Self.postRemote(event)
        case let .text(text):
            Self.typeText(text, source: source)
        case let .systemGesture(gesture):
            Self.perform(gesture, source: source)
        }
    }

    /// Lets go of whatever the client still held when its session ended, so the Mac isn't left mid-drag or with
    /// a modifier down.
    func releaseAll() {
        if leftDown {
            leftDown = false
            postMouse(.leftMouseUp, button: .left, clickCount: max(lastClick.count, 1))
        }
        if rightDown {
            rightDown = false
            postMouse(.rightMouseUp, button: .right, clickCount: 1)
        }
        for key in keysDown {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
            event?.flags = []
            Self.postRemote(event)
        }
        keysDown.removeAll()
    }

    /// Types the password and submits it. Static so the lock screen can be answered before any virtual display exists.
    static func unlockWithPassword(_ password: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        typeText(password, source: source)
        tap(returnKey, source: source)
    }

    /// Pointer movement doesn't end a screen saver; a key press does, and Shift alone types nothing.
    static func endScreenSaver() {
        tap(shiftKey, flags: .maskShift)
    }

    static func postRemote(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: remoteEventTag)
        event.post(tap: .cghidEventTap)
    }

    static func tap(_ key: CGKeyCode, flags: CGEventFlags = [], source: CGEventSource? = CGEventSource(stateID: .hidSystemState)) {
        for isDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown)
            // macOS keeps the flags of the last key event as its modifier state: a key-up carrying ⌃ leaves it
            // held, and every later click is a right click.
            event?.flags = isDown ? flags : []
            Self.postRemote(event)
        }
    }

    private func pointer(_ action: PointerAction, scroll: CGVector = .zero, delta: CGVector = .zero) {
        switch action {
        case .move:
            if leftDown {
                postMouse(.leftMouseDragged, button: .left, clickCount: max(lastClick.count, 1), delta: delta)
            } else if rightDown {
                postMouse(.rightMouseDragged, button: .right, clickCount: 1, delta: delta)
            } else {
                postMouse(.mouseMoved, button: .left, clickCount: 0, delta: delta)
            }
        case .down:
            if rightDown {
                rightDown = false
                postMouse(.rightMouseUp, button: .right, clickCount: 1)
            }
            leftDown = true
            postMouse(.leftMouseDown, button: .left, clickCount: registerClick())
        case .up:
            leftDown = false
            postMouse(.leftMouseUp, button: .left, clickCount: max(lastClick.count, 1))
        case .rightDown:
            if leftDown {
                leftDown = false
                postMouse(.leftMouseUp, button: .left, clickCount: max(lastClick.count, 1))
            }
            rightDown = true
            postMouse(.rightMouseDown, button: .right, clickCount: 1)
        case .rightUp:
            rightDown = false
            postMouse(.rightMouseUp, button: .right, clickCount: 1)
        case .scroll:
            let total = CGVector(dx: scrollCarry.dx + Self.bounded(scroll.dx), dy: scrollCarry.dy + Self.bounded(scroll.dy))
            let whole = CGVector(dx: total.dx.rounded(.towardZero), dy: total.dy.rounded(.towardZero))
            scrollCarry = CGVector(dx: total.dx - whole.dx, dy: total.dy - whole.dy)
            guard whole != .zero else { return }
            let event = CGEvent(
                scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                wheel1: Int32(whole.dy), wheel2: Int32(whole.dx), wheel3: 0
            )
            event?.location = cursor
            event?.flags = heldModifiers
            Self.postRemote(event)
        case .pinch:
            break // macOS has no public API to synthesize magnify gestures.
        }
    }

    private func postMouse(_ type: CGEventType, button: CGMouseButton, clickCount: Int64 = 1, delta: CGVector = .zero) {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: cursor, mouseButton: button)
        event?.flags = heldModifiers
        if clickCount > 0 {
            event?.setIntegerValueField(.mouseEventClickState, value: clickCount)
        }
        if delta != .zero {
            let total = CGVector(dx: deltaCarry.dx + delta.dx, dy: deltaCarry.dy + delta.dy)
            let whole = CGVector(dx: total.dx.rounded(.towardZero), dy: total.dy.rounded(.towardZero))
            deltaCarry = CGVector(dx: total.dx - whole.dx, dy: total.dy - whole.dy)
            event?.setIntegerValueField(.mouseEventDeltaX, value: Int64(whole.dx))
            event?.setIntegerValueField(.mouseEventDeltaY, value: Int64(whole.dy))
        }
        Self.postRemote(event)
    }

    private func registerClick() -> Int64 {
        let now = ProcessInfo.processInfo.systemUptime
        let isRepeat = now - lastClick.time < NSEvent.doubleClickInterval
            && abs(cursor.x - lastClick.point.x) < 4 && abs(cursor.y - lastClick.point.y) < 4
        lastClick = (now, cursor, isRepeat ? lastClick.count + 1 : 1)
        return lastClick.count
    }

    private static let returnKey: CGKeyCode = 0x24
    private static let tabKey: CGKeyCode = 0x30
    private static let shiftKey: CGKeyCode = 0x38
    /// CGEvent carries at most 20 UTF-16 units per keyboard event.
    private static let maxUnitsPerEvent = 20

    /// Line breaks and tabs go out as real key presses; everything else as Unicode payloads, split between scalars
    /// so a surrogate pair never straddles two events.
    private static func typeText(_ text: String, source: CGEventSource?) {
        var chunk: [UInt16] = []
        func flush() {
            guard !chunk.isEmpty else { return }
            for isDown in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown)
                // Otherwise a modifier still held on the host turns the text into shortcuts.
                event?.flags = []
                event?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                Self.postRemote(event)
            }
            chunk.removeAll(keepingCapacity: true)
        }
        for scalar in text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars {
            switch scalar {
            case "\n", "\r":
                flush()
                tap(returnKey, source: source)
            case "\t":
                flush()
                tap(tabKey, source: source)
            default:
                if chunk.count + scalar.utf16.count > maxUnitsPerEvent { flush() }
                chunk.append(contentsOf: scalar.utf16)
            }
        }
        flush()
    }

    /// Posts the shortcut the user has bound to the gesture; by default ⌃ + an arrow key.
    private static func perform(_ gesture: SystemGestureAction, source: CGEventSource?) {
        let (hotKey, arrow): (Int32, CGKeyCode) = switch gesture {
        case .missionControl: (32, 126)
        case .appExpose: (33, 125)
        case .spaceLeft: (79, 123)
        case .spaceRight: (81, 124)
        }
        // Real arrow keys carry Fn, and the shortcut only matches with it set.
        let (key, flags) = SymbolicHotKey.binding(hotKey) ?? (arrow, [.maskControl, .maskSecondaryFn])
        SymbolicHotKey.whileEnabled(hotKey) { tap(key, flags: flags, source: source) }
    }

    /// Flags a real keyboard sets on the key itself. Without them ⌃ + arrow from a hardware keyboard never
    /// reaches Mission Control or switches Spaces.
    static func intrinsicFlags(of key: CGKeyCode) -> CGEventFlags {
        switch key {
        case 123...126: [.maskSecondaryFn, .maskNumericPad]
        case 96...101, 103, 105...107, 109, 111, 113...122, 64, 79, 80, 90: .maskSecondaryFn // F1–F20, Help, Home, End, Page Up/Down, ⌦
        default: []
        }
    }

    /// Nil while the display is offline or mid-reconfiguration: a click would then land at the global origin.
    private var displayBounds: CGRect? {
        let bounds = CGDisplayBounds(displayID)
        return bounds.width > 0 && bounds.height > 0 ? bounds : nil
    }

    private func clamped(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX - 1),
            y: min(max(point.y, bounds.minY), bounds.maxY - 1)
        )
    }

    /// Deltas come off the wire and end up in fixed-width integer event fields, which trap out of range.
    private static func bounded(_ delta: Double) -> Double {
        min(max(delta, -10_000), 10_000)
    }

    /// The modifiers the client is physically holding, whatever the system's own state says.
    private var heldModifiers: CGEventFlags {
        keysDown.reduce(into: []) { $0.formUnion(Self.modifierFlag(of: $1) ?? []) }
    }

    private static func modifierFlag(of key: CGKeyCode) -> CGEventFlags? {
        switch key {
        case 54, 55: .maskCommand
        case 56, 60: .maskShift
        case 58, 61: .maskAlternate
        case 59, 62: .maskControl
        default: nil
        }
    }

    private static func flags(_ modifiers: KeyModifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        return flags
    }
}

/// Mission Control's shortcuts are WindowServer "symbolic hot keys". The calls that read and toggle them are
/// private, so they are resolved at runtime: a missing symbol costs the lookup, never the launch.
@MainActor
private enum SymbolicHotKey {
    private typealias GetValue = @convention(c) (Int32, UnsafeMutablePointer<UniChar>?, UnsafeMutablePointer<UniChar>?, UnsafeMutablePointer<UInt64>?) -> Int32
    private typealias IsEnabled = @convention(c) (Int32) -> Bool
    private typealias SetEnabled = @convention(c) (Int32, Bool) -> Int32

    private static let getValue = symbol("CGSGetSymbolicHotKeyValue", as: GetValue.self)
    private static let isEnabled = symbol("CGSIsSymbolicHotKeyEnabled", as: IsEnabled.self)
    private static let setEnabled = symbol("CGSSetSymbolicHotKeyEnabled", as: SetEnabled.self)

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: type) }
    }

    /// The key combination currently bound to the shortcut; nil when it has none or the lookup is unavailable.
    static func binding(_ hotKey: Int32) -> (key: CGKeyCode, flags: CGEventFlags)? {
        guard let getValue else { return nil }
        var character: UniChar = 0
        var key: UniChar = 0xFFFF
        // The callee writes 32 bits; 64 leaves room should that ever widen.
        var modifiers: UInt64 = 0
        guard getValue(hotKey, &character, &key, &modifiers) == 0, key != 0xFFFF else { return nil }
        return (key, CGEventFlags(rawValue: modifiers & 0xFFFF_FFFF))
    }

    /// Runs `body` with the shortcut live even if the user switched it off in System Settings, then restores that.
    static func whileEnabled(_ hotKey: Int32, _ body: () -> Void) {
        guard let isEnabled, let setEnabled, !isEnabled(hotKey) else {
            body()
            return
        }
        _ = setEnabled(hotKey, true)
        body()
        Task {
            // WindowServer matches the posted keys asynchronously.
            try? await Task.sleep(for: .milliseconds(500))
            _ = setEnabled(hotKey, false)
        }
    }
}
