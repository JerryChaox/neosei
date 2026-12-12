import AppKit
import CoreGraphics
import SharedCore

/// Posts remote input as CGEvents confined to the virtual display's global bounds.
@MainActor
final class InputInjector {
    private let displayID: CGDirectDisplayID
    private let source = CGEventSource(stateID: .hidSystemState)
    private var cursor: CGPoint
    private var leftDown = false
    private var rightDown = false
    private var lastClick = (time: TimeInterval(0), point: CGPoint.zero, count: Int64(0))

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
        let bounds = CGDisplayBounds(displayID)
        cursor = CGPoint(x: bounds.midX, y: bounds.midY)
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
                if action == .move { cursor = clamped(CGPoint(x: cursor.x + dx, y: cursor.y + dy)) }
                pointer(action, scroll: .zero)
            }
        case let .key(keyCode, isDown, modifiers):
            let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown)
            event?.flags = Self.flags(modifiers)
            event?.post(tap: .cghidEventTap)
        case let .text(text):
            type(text)
        case .systemGesture:
            break
        }
    }

    private func pointer(_ action: PointerAction, scroll: CGVector) {
        switch action {
        case .move:
            if leftDown {
                postMouse(.leftMouseDragged, button: .left)
            } else if rightDown {
                postMouse(.rightMouseDragged, button: .right)
            } else {
                postMouse(.mouseMoved, button: .left)
            }
        case .down:
            leftDown = true
            postMouse(.leftMouseDown, button: .left, clickCount: registerClick())
        case .up:
            leftDown = false
            postMouse(.leftMouseUp, button: .left, clickCount: lastClick.count)
        case .rightDown:
            rightDown = true
            postMouse(.rightMouseDown, button: .right)
        case .rightUp:
            rightDown = false
            postMouse(.rightMouseUp, button: .right)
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

    private func postMouse(_ type: CGEventType, button: CGMouseButton, clickCount: Int64 = 1) {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: cursor, mouseButton: button)
        event?.setIntegerValueField(.mouseEventClickState, value: clickCount)
        event?.post(tap: .cghidEventTap)
    }

    private func registerClick() -> Int64 {
        let now = ProcessInfo.processInfo.systemUptime
        let isRepeat = now - lastClick.time < NSEvent.doubleClickInterval
            && abs(cursor.x - lastClick.point.x) < 4 && abs(cursor.y - lastClick.point.y) < 4
        lastClick = (now, cursor, isRepeat ? lastClick.count + 1 : 1)
        return lastClick.count
    }

    private func type(_ text: String) {
        let units = Array(text.utf16)
        // CGEvent carries at most 20 UTF-16 units per keyboard event.
        for start in stride(from: 0, to: units.count, by: 20) {
            let chunk = Array(units[start..<min(start + 20, units.count)])
            for isDown in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown)
                event?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                event?.post(tap: .cghidEventTap)
            }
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
