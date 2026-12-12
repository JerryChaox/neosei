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
    static let leftArrow: UInt16 = 123
    static let rightArrow: UInt16 = 124
    static let downArrow: UInt16 = 125
    static let upArrow: UInt16 = 126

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
            0x4F: rightArrow, 0x50: leftArrow, 0x51: downArrow, 0x52: upArrow,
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
/// Unified iOS stream canvas hosting `AVSampleBufferDisplayLayer` inside a native `UIScrollView`.
/// Because touch gestures convert directly via `gesture.location(in: videoView)`, finger coordinates
/// stay sub-pixel aligned with rendered video at any zoom (1x–4x), pan offset, or rotation.
struct IOSStreamCanvas: UIViewRepresentable {
    let session: ClientSession
    let mode: PointerMode
    let softKeyboard: Bool
    let resetZoomToken: Int
    let onMetrics: (ViewportMetrics) -> Void
    let onZoomStateChanged: (Bool) -> Void
    let onToggleChrome: () -> Void

    func makeUIView(context: Context) -> StreamCanvasView {
        let view = StreamCanvasView(decoder: session.decoder)
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: StreamCanvasView, context: Context) {
        view.session = session
        view.mode = mode
        view.softKeyboard = softKeyboard
        view.onMetrics = onMetrics
        view.onZoomStateChanged = onZoomStateChanged
        view.onToggleChrome = onToggleChrome
        view.applyResetToken(resetZoomToken)
    }
}

final class StreamCanvasView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    weak var session: ClientSession?
    var mode: PointerMode = .touch {
        didSet { if mode != oldValue { updateGestureRouting() } }
    }
    var onMetrics: ((ViewportMetrics) -> Void)?
    var onZoomStateChanged: ((Bool) -> Void)?
    var onToggleChrome: (() -> Void)?
    var softKeyboard = false {
        didSet { if softKeyboard != oldValue { claimKeyboard() } }
    }

    private let scrollView = UIScrollView()
    private let videoView = VideoDecoderView.SampleBufferView()
    private let keyboardProxy = KeyboardProxyView()
    private let trackpad = TrackpadGestures()
    private let remoteScroll = UIPanGestureRecognizer()
    /// Direct Touch recognizers; Trackpad mode swaps them for `trackpad`'s.
    private var touchRecognizers: [UIGestureRecognizer] = []
    private var isTouchDragging = false
    private var lastLayoutSize: CGSize = .zero
    private var lastMetrics: ViewportMetrics?
    private var lastReportedZoomed = false
    private var lastResetToken = 0

    init(decoder: VideoStreamDecoder) {
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true

        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bounces = false
        scrollView.bouncesZoom = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .black
        scrollView.panGestureRecognizer.minimumNumberOfTouches = 2
        scrollView.panGestureRecognizer.maximumNumberOfTouches = 2
        scrollView.panGestureRecognizer.isEnabled = false
        addSubview(scrollView)

        videoView.isUserInteractionEnabled = false
        scrollView.addSubview(videoView)
        decoder.attach(videoView.displayLayer.sampleBufferRenderer)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap))
        twoFingerTap.numberOfTouchesRequired = 2
        let twoFingerDoubleTap = UITapGestureRecognizer(target: self, action: #selector(resetZoom))
        twoFingerDoubleTap.numberOfTouchesRequired = 2
        twoFingerDoubleTap.numberOfTapsRequired = 2
        twoFingerTap.require(toFail: twoFingerDoubleTap)
        let threeFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap))
        threeFingerTap.numberOfTouchesRequired = 3
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
        longPress.minimumPressDuration = 0.45
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan))
        pan.maximumNumberOfTouches = 1
        remoteScroll.addTarget(self, action: #selector(handleScroll))
        remoteScroll.minimumNumberOfTouches = 2
        remoteScroll.maximumNumberOfTouches = 2
        remoteScroll.delegate = self
        touchRecognizers = [tap, twoFingerTap, longPress, pan]
        [tap, twoFingerTap, twoFingerDoubleTap, threeFingerTap, longPress, pan, remoteScroll].forEach(addGestureRecognizer)

        trackpad.session = { [weak self] in self?.session }
        trackpad.isAvailable = { [weak self] in
            guard let self else { return false }
            return !self.isPinching() && !self.scrollView.isDragging && !self.scrollView.panGestureRecognizer.isActive
        }
        trackpad.install(on: self)
        trackpad.secondaryTap.require(toFail: twoFingerDoubleTap)
        threeFingerTap.require(toFail: trackpad.swipe)
        if let pinch = scrollView.pinchGestureRecognizer {
            remoteScroll.require(toFail: pinch)
            trackpad.scroll.require(toFail: pinch)
            trackpad.simultaneousPartner = pinch
        }

        keyboardProxy.session = { [weak self] in self?.session }
        addSubview(keyboardProxy)
        updateGestureRouting()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var canBecomeFirstResponder: Bool { true }

    /// Three-finger swipes belong to the remote Mac, not to iOS undo/redo.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        claimKeyboard()
        reportMetrics()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if scrollView.frame != bounds {
            scrollView.frame = bounds
        }
        if bounds.size != lastLayoutSize {
            lastLayoutSize = bounds.size
            scrollView.setZoomScale(1.0, animated: false)
            scrollView.contentOffset = .zero
            videoView.transform = .identity
            videoView.frame = CGRect(origin: .zero, size: bounds.size)
            scrollView.contentSize = bounds.size
            updateGestureRouting()
        }
        reportMetrics()
    }

    func applyResetToken(_ token: Int) {
        guard token != lastResetToken else { return }
        lastResetToken = token
        resetZoom()
    }

    private func claimKeyboard() {
        guard window != nil else { return }
        if softKeyboard {
            keyboardProxy.becomeFirstResponder()
        } else {
            becomeFirstResponder()
        }
    }

    private func reportMetrics() {
        guard let screen = window?.windowScene?.screen, bounds.width > 0, bounds.height > 0 else { return }
        let metrics = ViewportMetrics(
            pointSize: bounds.size,
            scale: screen.scale,
            maximumFramesPerSecond: screen.maximumFramesPerSecond
        )
        guard metrics != lastMetrics else { return }
        lastMetrics = metrics
        onMetrics?(metrics)
    }

    // MARK: UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        videoView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateGestureRouting()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if scale < 1.04 {
            scrollView.setZoomScale(1.0, animated: true)
        }
        updateGestureRouting()
    }

    /// One pointer suite per mode; at > 1x the scroll view's own two-finger pan replaces remote scrolling.
    private func updateGestureRouting() {
        let zoomed = scrollView.zoomScale > 1.01
        let touch = mode == .touch
        touchRecognizers.forEach { $0.isEnabled = touch }
        trackpad.isEnabled = !touch
        trackpad.isScrollEnabled = !zoomed
        remoteScroll.isEnabled = touch && !zoomed
        scrollView.panGestureRecognizer.isEnabled = zoomed
        if zoomed != lastReportedZoomed {
            lastReportedZoomed = zoomed
            onZoomStateChanged?(zoomed)
        }
    }

    // MARK: Direct Touch gestures

    private func isPinching() -> Bool {
        scrollView.isZooming || scrollView.isZoomBouncing || (scrollView.pinchGestureRecognizer?.isActive == true)
    }

    /// Maps a point already in `videoView`'s local (unscaled) bounds to normalized Mac display coordinates.
    private func absolute(_ action: PointerAction, inVideoPoint pt: CGPoint, dx: Double = 0, dy: Double = 0) {
        let p = normalizedPoint(pt, bounds: videoView.bounds.size, display: session?.activeDisplay)
        session?.sendInput(.absolutePointer(action: action, x: p.x, y: p.y, deltaX: dx, deltaY: dy))
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard !isPinching() else { return }
        let p = g.location(in: videoView)
        absolute(.move, inVideoPoint: p)
        absolute(.down, inVideoPoint: p)
        absolute(.up, inVideoPoint: p)
    }

    @objc private func handleTwoFingerTap(_ g: UITapGestureRecognizer) {
        let p = g.location(in: videoView)
        absolute(.rightDown, inVideoPoint: p)
        absolute(.rightUp, inVideoPoint: p)
    }

    /// Press-and-hold is a right click.
    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        let p = g.location(in: videoView)
        absolute(.move, inVideoPoint: p)
        absolute(.rightDown, inVideoPoint: p)
        absolute(.rightUp, inVideoPoint: p)
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        if isPinching() || scrollView.isDragging || scrollView.panGestureRecognizer.isActive || remoteScroll.isActive || g.numberOfTouches > 1 {
            if isTouchDragging {
                isTouchDragging = false
                absolute(.up, inVideoPoint: g.location(in: videoView))
            }
            return
        }
        let p = g.location(in: videoView)
        switch g.state {
        case .began:
            isTouchDragging = true
            let t = g.translation(in: self)
            let start = CGPoint(x: p.x - t.x / scrollView.zoomScale, y: p.y - t.y / scrollView.zoomScale)
            absolute(.move, inVideoPoint: start)
            absolute(.down, inVideoPoint: start)
            absolute(.move, inVideoPoint: p)
        case .changed:
            if isTouchDragging { absolute(.move, inVideoPoint: p) }
        case .ended, .cancelled, .failed:
            if isTouchDragging {
                isTouchDragging = false
                absolute(.up, inVideoPoint: p)
            }
        default:
            break
        }
    }

    @objc private func resetZoom() {
        scrollView.setZoomScale(1.0, animated: true)
        updateGestureRouting()
    }

    @objc private func handleThreeFingerTap() {
        onToggleChrome?()
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Allow remoteScroll to co-exist only with scrollView's pinch recognizer (failed via require(toFail:)).
        if g === remoteScroll && other === scrollView.pinchGestureRecognizer { return true }
        return false
    }

    /// Two-finger drag scrolls the remote Mac at 1x (at > 1x, scrollView's built-in 2-finger pan takes over).
    @objc private func handleScroll(_ g: UIPanGestureRecognizer) {
        guard g.state == .began || g.state == .changed, !isPinching(), scrollView.zoomScale <= 1.01 else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        absolute(.scroll, inVideoPoint: g.location(in: videoView), dx: t.x, dy: t.y)
    }

    // MARK: Hardware keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !HardwareKeyboard.forward(presses, isDown: true, to: session) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !HardwareKeyboard.forward(presses, isDown: false, to: session) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !HardwareKeyboard.forward(presses, isDown: false, to: session) { super.pressesCancelled(presses, with: event) }
    }
}

// MARK: - Trackpad

/// The trackpad feel shared by the full-screen canvas (Trackpad mode) and the portrait split pad:
/// accelerated cursor, tap to click, tap-and-drag, press-and-hold drag, two-finger scroll and
/// right click, three-finger system swipes.
@MainActor
final class TrackpadGestures: NSObject, UIGestureRecognizerDelegate {
    var session: () -> ClientSession? = { nil }
    /// False while the hosting view is busy with a gesture of its own (pinch-zoom).
    var isAvailable: () -> Bool = { true }
    /// A host recognizer (pinch) that `scroll` may run alongside.
    weak var simultaneousPartner: UIGestureRecognizer?
    var isEnabled = true {
        didSet { applyEnabled() }
    }
    var isScrollEnabled = true {
        didSet { applyEnabled() }
    }

    let tap = UITapGestureRecognizer()
    let secondaryTap = UITapGestureRecognizer()
    let hold = UILongPressGestureRecognizer()
    let pan = UIPanGestureRecognizer()
    let scroll = UIPanGestureRecognizer()
    let swipe = UIPanGestureRecognizer()

    private var lastTapUp: (time: TimeInterval, location: CGPoint)?
    /// A finger landed right after a tap, on the same spot: if it moves, it drags.
    private var dragArmed = false
    private var isDragging = false
    private var holdSample: (time: TimeInterval, location: CGPoint)?
    private var scrollRemainder: CGPoint = .zero
    private var swipeFired = false

    private static let tapDragInterval: TimeInterval = 0.30
    private static let tapDragRadius: CGFloat = 44
    private static let swipeDistance: CGFloat = 44

    override init() {
        super.init()
        tap.addTarget(self, action: #selector(handleTap))
        secondaryTap.numberOfTouchesRequired = 2
        secondaryTap.addTarget(self, action: #selector(handleSecondaryTap))
        hold.minimumPressDuration = 0.45
        hold.addTarget(self, action: #selector(handleHold))
        pan.maximumNumberOfTouches = 1
        pan.addTarget(self, action: #selector(handlePan))
        pan.delegate = self
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        scroll.addTarget(self, action: #selector(handleScroll))
        scroll.delegate = self
        swipe.minimumNumberOfTouches = 3
        swipe.maximumNumberOfTouches = 3
        swipe.addTarget(self, action: #selector(handleSwipe))
    }

    func install(on view: UIView) {
        recognizers.forEach(view.addGestureRecognizer)
    }

    private var recognizers: [UIGestureRecognizer] { [tap, secondaryTap, hold, pan, scroll, swipe] }

    private func applyEnabled() {
        recognizers.forEach { $0.isEnabled = isEnabled }
        scroll.isEnabled = isEnabled && isScrollEnabled
        if !isEnabled {
            dragArmed = false
            lastTapUp = nil
            endDrag()
        }
    }

    /// Pointer gain for a finger speed in pt/s: 1.05× for precise targeting, easing up to 3× on a
    /// flick so one swipe crosses a wide Mac display.
    static func gain(forSpeed speed: CGFloat) -> CGFloat {
        let t = min(max((speed - 120) / 1500, 0), 1)
        return 1.05 + 1.95 * t * t * (3 - 2 * t)
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func send(_ action: PointerAction, dx: Double = 0, dy: Double = 0) {
        session()?.sendInput(.relativePointer(action: action, dx: dx, dy: dy))
    }

    private func move(dx: CGFloat, dy: CGFloat, speed: CGFloat) {
        let gain = Self.gain(forSpeed: speed)
        send(.move, dx: dx * gain, dy: dy * gain)
    }

    private func beginDrag() {
        guard !isDragging else { return }
        isDragging = true
        send(.down)
    }

    private func endDrag() {
        guard isDragging else { return }
        isDragging = false
        send(.up)
    }

    // MARK: One finger

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard isAvailable() else { return }
        send(.down)
        send(.up)
        dragArmed = false
        lastTapUp = (Self.now, g.location(in: g.view))
    }

    /// Arms tap-and-drag from the touch-down time, so a slow start to the drag still counts.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard g === pan else { return true }
        if let last = lastTapUp {
            let location = touch.location(in: g.view)
            dragArmed = Self.now - last.time <= Self.tapDragInterval
                && hypot(location.x - last.location.x, location.y - last.location.y) <= Self.tapDragRadius
            lastTapUp = nil
        } else {
            dragArmed = false
        }
        return true
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began, .changed:
            let t = g.translation(in: g.view)
            g.setTranslation(.zero, in: g.view)
            guard isAvailable() else {
                dragArmed = false
                endDrag()
                return
            }
            if g.state == .began, dragArmed { beginDrag() }
            dragArmed = false
            let v = g.velocity(in: g.view)
            move(dx: t.x, dy: t.y, speed: hypot(v.x, v.y))
        default:
            dragArmed = false
            endDrag()
        }
    }

    /// Press-and-hold, then drag: the second way to hold the left button down.
    @objc private func handleHold(_ g: UILongPressGestureRecognizer) {
        let location = g.location(in: g.view)
        let now = Self.now
        switch g.state {
        case .began:
            guard isAvailable() else { return }
            beginDrag()
        case .changed:
            if isDragging, let last = holdSample {
                let dx = location.x - last.location.x
                let dy = location.y - last.location.y
                move(dx: dx, dy: dy, speed: hypot(dx, dy) / max(now - last.time, 1.0 / 240))
            }
        default:
            holdSample = nil
            endDrag()
            return
        }
        holdSample = (now, location)
    }

    // MARK: Two fingers

    @objc private func handleSecondaryTap() {
        guard isAvailable() else { return }
        send(.rightDown)
        send(.rightUp)
    }

    /// Natural scrolling; the host scrolls in whole pixels, so fractions carry over to the next event.
    @objc private func handleScroll(_ g: UIPanGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        if g.state == .began {
            endDrag()
            scrollRemainder = .zero
        }
        let t = g.translation(in: g.view)
        g.setTranslation(.zero, in: g.view)
        guard isAvailable() else { return }
        let v = g.velocity(in: g.view)
        let gain = Self.gain(forSpeed: hypot(v.x, v.y))
        scrollRemainder.x += t.x * gain
        scrollRemainder.y += t.y * gain
        let dx = scrollRemainder.x.rounded(.towardZero)
        let dy = scrollRemainder.y.rounded(.towardZero)
        guard dx != 0 || dy != 0 else { return }
        scrollRemainder.x -= dx
        scrollRemainder.y -= dy
        send(.scroll, dx: dx, dy: dy)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g === scroll && other === simultaneousPartner
    }

    // MARK: Three fingers

    /// Fires once per swipe, as soon as the fingers have travelled far enough along one axis.
    @objc private func handleSwipe(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            endDrag()
            swipeFired = false
            fallthrough
        case .changed:
            guard !swipeFired, g.numberOfTouches == 3 else { return }
            let t = g.translation(in: g.view)
            guard max(abs(t.x), abs(t.y)) >= Self.swipeDistance else { return }
            swipeFired = true
            let action: SystemGestureAction = if abs(t.x) > abs(t.y) {
                t.x < 0 ? .spaceLeft : .spaceRight
            } else {
                t.y < 0 ? .missionControl : .appExpose
            }
            session()?.sendSystemGesture(action)
        default:
            break
        }
    }
}

/// Dedicated trackpad for the lower half of iPhone Portrait Split.
struct IOSTrackpadSurface: UIViewRepresentable {
    let session: ClientSession
    let onToggleChrome: () -> Void

    func makeUIView(context: Context) -> TrackpadSurfaceView {
        let view = TrackpadSurfaceView()
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: TrackpadSurfaceView, context: Context) {
        view.session = session
        view.onToggleChrome = onToggleChrome
    }
}

final class TrackpadSurfaceView: UIView {
    weak var session: ClientSession?
    var onToggleChrome: (() -> Void)?

    private let trackpad = TrackpadGestures()
    private let surface = CAGradientLayer()

    init() {
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        surface.colors = [UIColor(white: 0.11, alpha: 1).cgColor, UIColor(white: 0.04, alpha: 1).cgColor]
        layer.addSublayer(surface)

        trackpad.session = { [weak self] in self?.session }
        trackpad.install(on: self)
        let chromeTap = UITapGestureRecognizer(target: self, action: #selector(handleChromeTap))
        chromeTap.numberOfTouchesRequired = 3
        chromeTap.require(toFail: trackpad.swipe)
        addGestureRecognizer(chromeTap)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var canBecomeFirstResponder: Bool { true }

    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.frame = bounds
        CATransaction.commit()
    }

    @objc private func handleChromeTap() {
        onToggleChrome?()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !HardwareKeyboard.forward(presses, isDown: true, to: session) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !HardwareKeyboard.forward(presses, isDown: false, to: session) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !HardwareKeyboard.forward(presses, isDown: false, to: session) { super.pressesCancelled(presses, with: event) }
    }
}

// MARK: - Keyboard

/// Bluetooth / USB keyboard presses → Mac key events, whichever view is first responder.
@MainActor
private enum HardwareKeyboard {
    /// Returns true when every press mapped to a Mac key and was sent. Modifiers latched on the
    /// accessory bar join the hardware ones and release with the key.
    static func forward(_ presses: Set<UIPress>, isDown: Bool, to session: ClientSession?) -> Bool {
        guard let session else { return false }
        var handled = true
        var sent = false
        for press in presses {
            guard let key = press.key, let code = MacKeyCode.forHIDUsage[key.keyCode.rawValue] else {
                handled = false
                continue
            }
            let mods = modifiers(key.modifierFlags).union(session.latchedModifiers)
            session.sendInput(.key(keyCode: code, isDown: isDown, modifiers: mods))
            sent = true
        }
        if sent, !isDown, !session.latchedModifiers.isEmpty {
            session.latchedModifiers = []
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
    private var dictationFlush: Task<Void, Never>?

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
        NotificationCenter.default.addObserver(
            self, selector: #selector(inputModeChanged),
            name: UITextInputMode.currentInputModeDidChangeNotification, object: nil
        )
    }

    required init?(coder: NSCoder) { fatalError() }

    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    private var isDictating: Bool { textInputMode?.primaryLanguage == "dictation" }

    func textViewDidChange(_ textView: UITextView) {
        guard let session = session(), !text.isEmpty else { return }
        // Dictation keeps revising the words it has already inserted; send them once they settle.
        if isDictating {
            dictationFlush?.cancel()
            dictationFlush = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.flush()
            }
            return
        }
        // With ⌘/⌥/⌃ latched, a composing letter is a shortcut, not Pinyin input.
        if markedTextRange != nil {
            guard !session.latchedModifiers.isEmpty, text.count == 1 else { return }
            unmarkText()
        }
        flush()
    }

    private func flush() {
        dictationFlush?.cancel()
        dictationFlush = nil
        guard markedTextRange == nil, let committed = text, !committed.isEmpty else { return }
        text = ""
        session()?.sendText(committed)
    }

    @objc private func inputModeChanged() {
        if !isDictating { flush() }
    }

    override func resignFirstResponder() -> Bool {
        flush()
        return super.resignFirstResponder()
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText: String) -> Bool {
        guard replacementText == "\n", markedTextRange == nil else { return true }
        flush()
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
        if !HardwareKeyboard.forward(presses, isDown: true, to: session()) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !HardwareKeyboard.forward(presses, isDown: false, to: session()) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !HardwareKeyboard.forward(presses, isDown: false, to: session()) { super.pressesCancelled(presses, with: event) }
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
