import SharedCore
import SwiftUI

enum PointerMode {
    case touch
    case trackpad
}

/// macOS virtual key codes (ANSI layout) — what the host feeds to `CGEvent(keyboardEventSource:)`.
enum MacKeyCode {
    static let returnKey: UInt16 = 36
    static let tab: UInt16 = 48
    static let delete: UInt16 = 51
    static let escape: UInt16 = 53
    static let v: UInt16 = 9

    static let forCharacter: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
        " ": 49, "`": 50,
    ]

    #if os(iOS)
    /// USB HID usage (UIKey.keyCode) → macOS virtual key code, for hardware keyboards on iPad/iPhone.
    static let forHIDUsage: [Int: UInt16] = {
        var map: [Int: UInt16] = [:]
        for (offset, char) in "abcdefghijklmnopqrstuvwxyz1234567890".enumerated() {
            map[0x04 + offset] = forCharacter[char]
        }
        let punctuation: [(Int, Character)] = [
            (0x2C, " "), (0x2D, "-"), (0x2E, "="), (0x2F, "["), (0x30, "]"), (0x31, "\\"),
            (0x33, ";"), (0x34, "'"), (0x35, "`"), (0x36, ","), (0x37, "."), (0x38, "/"),
        ]
        for (usage, char) in punctuation { map[usage] = forCharacter[char] }
        let special: [Int: UInt16] = [
            0x28: returnKey, 0x29: escape, 0x2A: delete, 0x2B: tab, 0x39: 57,
            0x3A: 122, 0x3B: 120, 0x3C: 99, 0x3D: 118, 0x3E: 96, 0x3F: 97,
            0x40: 98, 0x41: 100, 0x42: 101, 0x43: 109, 0x44: 103, 0x45: 111,
            0x4A: 115, 0x4B: 116, 0x4C: 117, 0x4D: 119, 0x4E: 121,
            0x4F: 124, 0x50: 123, 0x51: 125, 0x52: 126,
        ]
        map.merge(special) { $1 }
        return map
    }()
    #endif
}

/// Maps a point in the stream surface to normalized display coordinates under aspect-fill.
private func normalizedPoint(_ point: CGPoint, bounds: CGSize, display: DisplaySpec?) -> (x: Double, y: Double) {
    guard bounds.width > 0, bounds.height > 0 else { return (0, 0) }
    var content = bounds
    if let display, display.pixelWidth > 0, display.pixelHeight > 0 {
        let fill = max(bounds.width / CGFloat(display.pixelWidth), bounds.height / CGFloat(display.pixelHeight))
        content = CGSize(width: CGFloat(display.pixelWidth) * fill, height: CGFloat(display.pixelHeight) * fill)
    }
    let x = (point.x - (bounds.width - content.width) / 2) / content.width
    let y = (point.y - (bounds.height - content.height) / 2) / content.height
    return (min(max(x, 0), 1), min(max(y, 0), 1))
}

#if os(iOS)
struct InputSurface: UIViewRepresentable {
    let session: ClientSession
    let mode: PointerMode
    let softKeyboard: Bool
    let zoom: StreamZoom
    let onZoomChange: (StreamZoom) -> Void
    let onToggleChrome: () -> Void

    func makeUIView(context: Context) -> TouchSurfaceView {
        let view = TouchSurfaceView()
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: TouchSurfaceView, context: Context) {
        view.session = session
        view.mode = mode
        view.softKeyboard = softKeyboard
        view.zoom = zoom
        view.onZoomChange = onZoomChange
        view.onToggleChrome = onToggleChrome
    }
}

final class TouchSurfaceView: UIView, UIGestureRecognizerDelegate {
    weak var session: ClientSession?
    var mode: PointerMode = .touch
    var zoom = StreamZoom()
    var onZoomChange: ((StreamZoom) -> Void)?
    var onToggleChrome: (() -> Void)?
    var softKeyboard = false {
        didSet { if softKeyboard != oldValue { claimKeyboard() } }
    }

    private let keyboardProxy = KeyboardProxyView()
    private var lastLongPressLocation: CGPoint?
    private var lastPinchLocation: CGPoint?
    private var isTouchDragging = false
    private let pinch = UIPinchGestureRecognizer()
    private let scroll = UIPanGestureRecognizer()
    private static let trackpadGain = 1.6

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap))
        twoFingerTap.numberOfTouchesRequired = 2
        let twoFingerDoubleTap = UITapGestureRecognizer(target: self, action: #selector(resetZoom))
        twoFingerDoubleTap.numberOfTouchesRequired = 2
        twoFingerDoubleTap.numberOfTapsRequired = 2
        twoFingerTap.require(toFail: twoFingerDoubleTap)
        let threeFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap))
        threeFingerTap.numberOfTouchesRequired = 3
        pinch.addTarget(self, action: #selector(handlePinch))
        pinch.delegate = self
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
        longPress.minimumPressDuration = 0.45
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan))
        pan.maximumNumberOfTouches = 1
        scroll.addTarget(self, action: #selector(handleScroll))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        scroll.delegate = self
        [tap, twoFingerTap, twoFingerDoubleTap, threeFingerTap, longPress, pan, scroll, pinch].forEach(addGestureRecognizer)

        keyboardProxy.session = { [weak self] in self?.session }
        keyboardProxy.pressHandler = { [weak self] presses, isDown in self?.forward(presses, isDown: isDown) ?? false }
        addSubview(keyboardProxy)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var canBecomeFirstResponder: Bool { true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        claimKeyboard()
    }

    private func claimKeyboard() {
        guard window != nil else { return }
        if softKeyboard {
            keyboardProxy.becomeFirstResponder()
        } else {
            becomeFirstResponder()
        }
    }

    // MARK: Gestures

    private func absolute(_ action: PointerAction, at point: CGPoint, dx: Double = 0, dy: Double = 0) {
        let content = zoom.contentPoint(point, in: bounds.size)
        let p = normalizedPoint(content, bounds: bounds.size, display: session?.activeDisplay)
        session?.sendInput(.absolutePointer(action: action, x: p.x, y: p.y, deltaX: dx, deltaY: dy))
    }

    private func relative(_ action: PointerAction, dx: Double = 0, dy: Double = 0) {
        session?.sendInput(.relativePointer(action: action, dx: dx, dy: dy))
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        switch mode {
        case .touch:
            let p = g.location(in: self)
            absolute(.move, at: p)
            absolute(.down, at: p)
            absolute(.up, at: p)
        case .trackpad:
            relative(.down)
            relative(.up)
        }
    }

    @objc private func handleTwoFingerTap(_ g: UITapGestureRecognizer) {
        switch mode {
        case .touch:
            let p = g.location(in: self)
            absolute(.rightDown, at: p)
            absolute(.rightUp, at: p)
        case .trackpad:
            relative(.rightDown)
            relative(.rightUp)
        }
    }

    /// Touch: right click. Trackpad: press-and-hold then drag.
    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: self)
        switch (mode, g.state) {
        case (.touch, .began):
            absolute(.move, at: p)
            absolute(.rightDown, at: p)
            absolute(.rightUp, at: p)
        case (.trackpad, .began):
            lastLongPressLocation = p
            relative(.down)
        case (.trackpad, .changed):
            if let last = lastLongPressLocation {
                relative(.move, dx: (p.x - last.x) * Self.trackpadGain, dy: (p.y - last.y) * Self.trackpadGain)
            }
            lastLongPressLocation = p
        case (.trackpad, .ended), (.trackpad, .cancelled):
            lastLongPressLocation = nil
            relative(.up)
        default:
            break
        }
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        // Never emit a single-finger drag if a two-finger pinch or scroll is underway.
        if pinch.isActive || scroll.isActive || g.numberOfTouches > 1 {
            if isTouchDragging {
                isTouchDragging = false
                absolute(.up, at: g.location(in: self))
            }
            return
        }
        let p = g.location(in: self)
        let t = g.translation(in: self)
        switch (mode, g.state) {
        case (.touch, .began):
            isTouchDragging = true
            let start = CGPoint(x: p.x - t.x, y: p.y - t.y)
            absolute(.move, at: start)
            absolute(.down, at: start)
            absolute(.move, at: p)
        case (.touch, .changed):
            if isTouchDragging { absolute(.move, at: p) }
        case (.touch, .ended), (.touch, .cancelled):
            if isTouchDragging {
                isTouchDragging = false
                absolute(.up, at: p)
            }
        case (.trackpad, .began), (.trackpad, .changed):
            relative(.move, dx: t.x * Self.trackpadGain, dy: t.y * Self.trackpadGain)
            g.setTranslation(.zero, in: self)
        default:
            break
        }
    }

    /// Pinch zooms the local view (1x–4x) around the fingers; moving the fingers while pinching pans seamlessly.
    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        guard g.numberOfTouches >= 2 || g.state == .ended || g.state == .cancelled else { return }
        let p = g.location(in: self)
        switch g.state {
        case .began:
            lastPinchLocation = p
        case .changed:
            var next = zoom
            next.pinch(by: g.scale, from: lastPinchLocation ?? p, to: p, in: bounds.size)
            g.scale = 1
            lastPinchLocation = p
            zoom = next
            onZoomChange?(next)
        case .ended, .cancelled:
            lastPinchLocation = nil
            if zoom.scale < 1.04 {
                zoom = StreamZoom()
                onZoomChange?(zoom)
            }
        default:
            lastPinchLocation = nil
        }
    }

    @objc private func resetZoom() {
        zoom = StreamZoom()
        onZoomChange?(zoom)
    }

    @objc private func handleThreeFingerTap() {
        onToggleChrome?()
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g === pinch && other === scroll) || (g === scroll && other === pinch)
    }

    /// Two-finger drag pans around the zoomed viewport when zoomed in (> 1x), and scrolls the remote Mac at 1x.
    @objc private func handleScroll(_ g: UIPanGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        if pinch.isActive { return }
        if zoom.isZoomed {
            var next = zoom
            next.pan(by: CGSize(width: t.x, height: t.y), in: bounds.size)
            zoom = next
            onZoomChange?(next)
            return
        }
        switch mode {
        case .touch:
            absolute(.scroll, at: g.location(in: self), dx: t.x, dy: t.y)
        case .trackpad:
            relative(.scroll, dx: t.x, dy: t.y)
        }
    }

    // MARK: Hardware keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, isDown: true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, isDown: false) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, isDown: false) { super.pressesCancelled(presses, with: event) }
    }

    /// Returns true when every press mapped to a Mac key and was sent.
    fileprivate func forward(_ presses: Set<UIPress>, isDown: Bool) -> Bool {
        guard let session else { return false }
        var handled = true
        for press in presses {
            guard let key = press.key, let code = MacKeyCode.forHIDUsage[key.keyCode.rawValue] else {
                handled = false
                continue
            }
            session.sendInput(.key(keyCode: code, isDown: isDown, modifiers: Self.modifiers(key.modifierFlags)))
        }
        return handled
    }

    private static func modifiers(_ flags: UIKeyModifierFlags) -> KeyModifiers {
        var mods: KeyModifiers = []
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.alternate) { mods.insert(.option) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.shift) { mods.insert(.shift) }
        return mods
    }
}

/// Invisible first responder that summons the software keyboard. Backed by a text view so system
/// IMEs (Pinyin, emoji, dictation) compose normally; only committed text is sent to the host.
private final class KeyboardProxyView: UITextView, UITextViewDelegate {
    var session: () -> ClientSession? = { nil }
    var pressHandler: (Set<UIPress>, Bool) -> Bool = { _, _ in false }

    init() {
        // Outside the parent's bounds so it never intercepts touches.
        super.init(frame: CGRect(x: -2, y: -2, width: 1, height: 1), textContainer: nil)
        delegate = self
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        keyboardType = .default
        backgroundColor = .clear
        textColor = .clear
        tintColor = .clear
        isScrollEnabled = false
    }

    required init?(coder: NSCoder) { fatalError() }

    func textViewDidChange(_ textView: UITextView) {
        guard let session = session(), !text.isEmpty else { return }
        // With ⌘/⌥/⌃ latched, a composing letter is a shortcut, not Pinyin input.
        if markedTextRange != nil {
            guard !session.latchedModifiers.isEmpty, text.count == 1 else { return }
            unmarkText()
        }
        let committed = text!
        text = ""
        session.sendText(committed)
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText: String) -> Bool {
        guard replacementText == "\n", markedTextRange == nil else { return true }
        session()?.sendKey(MacKeyCode.returnKey)
        return false
    }

    override func deleteBackward() {
        if text.isEmpty {
            session()?.sendKey(MacKeyCode.delete)
        } else {
            super.deleteBackward()
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !pressHandler(presses, true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !pressHandler(presses, false) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !pressHandler(presses, false) { super.pressesCancelled(presses, with: event) }
    }
}

private extension UIGestureRecognizer {
    var isActive: Bool { state == .began || state == .changed }
}

#elseif os(macOS)
struct InputSurface: NSViewRepresentable {
    let session: ClientSession
    let hideLocalCursor: Bool
    let capturesKeyboard: Bool
    let onToggleChrome: () -> Void

    func makeNSView(context: Context) -> PointerSurfaceView {
        let view = PointerSurfaceView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: PointerSurfaceView, context: Context) {
        view.session = session
        view.hideLocalCursor = hideLocalCursor
        view.capturesKeyboard = capturesKeyboard
        view.onToggleChrome = onToggleChrome
    }
}

final class PointerSurfaceView: NSView {
    weak var session: ClientSession?
    var onToggleChrome: (() -> Void)?
    /// False while an overlay (pairing card) needs the keyboard.
    var capturesKeyboard = true {
        didSet {
            guard capturesKeyboard != oldValue else { return }
            if capturesKeyboard {
                window?.makeFirstResponder(self)
            } else if window?.firstResponder === self {
                window?.makeFirstResponder(nil)
            }
        }
    }
    /// False while hovering the glass chrome, so its buttons get a visible local arrow.
    var hideLocalCursor = true {
        didSet {
            guard hideLocalCursor != oldValue else { return }
            syncCursorState()
        }
    }
    private var mouseInsideView = false
    private var inLocalEdgeZone = false
    private var lastSentRemoteCursorVisible: Bool?
    private static let lineScrollPoints = 10.0
    private static let edgeInset: CGFloat = 6.0
    /// Transparent 1x1 cursor hides the local pointer inside the stream canvas so only the remote Mac's
    /// real cursor (with native I-beam / hand / resize shapes) is visible; AppKit restores the system cursor
    /// automatically when leaving the canvas or hovering over floating glass controls / window edges.
    private static let invisibleCursor: NSCursor = {
        let image = NSImage(size: NSSize(width: 1, height: 1))
        return NSCursor(image: image, hotSpot: .zero)
    }()

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { capturesKeyboard }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var shouldHideLocalCursor: Bool {
        hideLocalCursor && mouseInsideView && !inLocalEdgeZone
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if shouldHideLocalCursor {
            let safeRect = bounds.insetBy(dx: Self.edgeInset, dy: Self.edgeInset)
            if safeRect.width > 0, safeRect.height > 0 {
                addCursorRect(safeRect, cursor: Self.invisibleCursor)
            }
            if window?.styleMask.contains(.fullScreen) != true {
                addCursorRect(NSRect(x: 0, y: 0, width: 84, height: 34), cursor: .arrow)
            }
        } else {
            addCursorRect(bounds, cursor: .arrow)
        }
    }

    private func isLocalExclusionZone(_ pt: CGPoint) -> Bool {
        if pt.x < Self.edgeInset || pt.x > bounds.width - Self.edgeInset
            || pt.y < Self.edgeInset || pt.y > bounds.height - Self.edgeInset {
            return true
        }
        if window?.styleMask.contains(.fullScreen) != true && pt.x < 84 && pt.y < 34 {
            return true
        }
        return false
    }

    private func syncCursorState() {
        let hideLocal = shouldHideLocalCursor
        window?.invalidateCursorRects(for: self)
        (hideLocal ? Self.invisibleCursor : NSCursor.arrow).set()
        if lastSentRemoteCursorVisible != hideLocal {
            lastSentRemoteCursorVisible = hideLocal
            session?.setRemoteCursorVisible(hideLocal)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        if capturesKeyboard { window?.makeFirstResponder(self) }
        window?.invalidateCursorRects(for: self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        mouseInsideView = true
        inLocalEdgeZone = isLocalExclusionZone(convert(event.locationInWindow, from: nil))
        syncCursorState()
    }

    override func mouseExited(with event: NSEvent) {
        mouseInsideView = false
        syncCursorState()
    }

    private func absolute(_ action: PointerAction, _ event: NSEvent, dx: Double = 0, dy: Double = 0) {
        let p = normalizedPoint(convert(event.locationInWindow, from: nil), bounds: bounds.size, display: session?.activeDisplay)
        session?.sendInput(.absolutePointer(action: action, x: p.x, y: p.y, deltaX: dx, deltaY: dy))
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        mouseInsideView = true
        let excluded = isLocalExclusionZone(pt)
        if excluded != inLocalEdgeZone {
            inLocalEdgeZone = excluded
            syncCursorState()
        }
        guard shouldHideLocalCursor else { return }
        absolute(.move, event)
    }
    override func mouseDragged(with event: NSEvent) { absolute(.move, event) }
    override func rightMouseDragged(with event: NSEvent) { absolute(.move, event) }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        absolute(.down, event)
    }
    override func mouseUp(with event: NSEvent) { absolute(.up, event) }
    override func rightMouseDown(with event: NSEvent) { absolute(.rightDown, event) }
    override func rightMouseUp(with event: NSEvent) { absolute(.rightUp, event) }

    override func scrollWheel(with event: NSEvent) {
        let gain = event.hasPreciseScrollingDeltas ? 1 : Self.lineScrollPoints
        absolute(.scroll, event, dx: event.scrollingDeltaX * gain, dy: event.scrollingDeltaY * gain)
    }

    override func keyDown(with event: NSEvent) { key(event, isDown: true) }

    override func keyUp(with event: NSEvent) {
        if isToggleChromeShortcut(event) { return }
        key(event, isDown: false)
    }

    /// ⌃⌥H shows or hides the stream chrome locally instead of reaching the remote Mac.
    private func isToggleChromeShortcut(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.control, .option]
            && event.keyCode == 4 // H
    }

    /// ⌘-shortcuts go to the remote Mac; AppKit never delivers their keyUp, so send both edges here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown else { return false }
        if isToggleChromeShortcut(event) {
            if !event.isARepeat { onToggleChrome?() }
            return true
        }
        key(event, isDown: true)
        key(event, isDown: false)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        let flag: NSEvent.ModifierFlags? = switch event.keyCode {
        case 55, 54: .command
        case 56, 60: .shift
        case 58, 61: .option
        case 59, 62: .control
        case 57: .capsLock
        default: nil
        }
        guard let flag else { return }
        key(event, isDown: event.modifierFlags.contains(flag))
    }

    private func key(_ event: NSEvent, isDown: Bool) {
        var mods: KeyModifiers = []
        let flags = event.modifierFlags
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.shift) { mods.insert(.shift) }
        session?.sendInput(.key(keyCode: event.keyCode, isDown: isDown, modifiers: mods))
    }
}
#endif
