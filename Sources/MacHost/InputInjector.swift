import AppKit
import CoreGraphics
import SharedCore

/// Posts remote input as CGEvents confined to the virtual display's global bounds.
@MainActor
final class InputInjector {
    private var displayID: CGDirectDisplayID
    private let source = CGEventSource(stateID: .hidSystemState)
    private var cursor: CGPoint
    private var leftDown = false
    private var rightDown = false
    private var lastClick = (time: TimeInterval(0), point: CGPoint.zero, count: Int64(0))
    /// CGEvent deltas are integral; the fraction rides along to the next move so slow trackpad motion isn't rounded away.
    private var deltaCarry = CGVector.zero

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
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width > 0, bounds.height > 0 else { return }
        if !bounds.contains(cursor) {
            cursor = CGPoint(x: bounds.midX, y: bounds.midY)
        } else {
            cursor = clamped(cursor)
        }
        deltaCarry = .zero
    }

    func inject(_ event: InputEvent) {
        switch event {
        case let .absolutePointer(action, x, y, deltaX, deltaY):
            let bounds = CGDisplayBounds(displayID)
            cursor = clamped(CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height))
            pointer(action, scroll: CGVector(dx: deltaX, dy: deltaY))
        case let .relativePointer(action, dx, dy):
            if action == .scroll {
                pointer(action, scroll: CGVector(dx: dx, dy: dy))
            } else {
                if dx != 0 || dy != 0 { cursor = clamped(CGPoint(x: cursor.x + dx, y: cursor.y + dy)) }
                pointer(action, delta: CGVector(dx: dx, dy: dy))
            }
        case let .key(keyCode, isDown, modifiers):
            let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown)
            event?.flags = Self.flags(modifiers)
            event?.post(tap: .cghidEventTap)
        case let .text(text):
            Self.typeText(text, source: source)
        case let .systemGesture(gesture):
            // Real arrow keys carry Fn, and the Mission Control hotkeys only match with it set.
            Self.tap(Self.arrowKey(for: gesture), flags: [.maskControl, .maskSecondaryFn], source: source)
        }
    }

    /// Types the password and submits it. Static so the lock screen can be answered before any virtual display exists.
    static func unlockWithPassword(_ password: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        typeText(password, source: source)
        tap(returnKey, source: source)
    }

    static func tap(_ key: CGKeyCode, flags: CGEventFlags = [], source: CGEventSource? = CGEventSource(stateID: .hidSystemState)) {
        for isDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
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
            let event = CGEvent(
                scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                wheel1: Int32(scroll.dy.rounded()), wheel2: Int32(scroll.dx.rounded()), wheel3: 0
            )
            event?.location = cursor
            event?.post(tap: .cghidEventTap)
        case .pinch:
            break // macOS has no public API to synthesize magnify gestures.
        }
    }

    private func postMouse(_ type: CGEventType, button: CGMouseButton, clickCount: Int64 = 1, delta: CGVector = .zero) {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: cursor, mouseButton: button)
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
        event?.post(tap: .cghidEventTap)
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
                event?.post(tap: .cghidEventTap)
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

    private static func arrowKey(for gesture: SystemGestureAction) -> CGKeyCode {
        switch gesture {
        case .missionControl: 126
        case .spaceLeft: 123
        case .spaceRight: 124
        case .appExpose: 125
        }
    }

    private func clamped(_ point: CGPoint) -> CGPoint {
        let bounds = CGDisplayBounds(displayID)
        return CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX - 1),
            y: min(max(point.y, bounds.minY), bounds.maxY - 1)
        )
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
