import SharedCore
import SwiftUI
#if os(iOS)
import UIKit.UIGestureRecognizerSubclass
#endif

enum PointerMode: String {
    case touch
    case trackpad
}

/// Maps a point in the stream surface to normalized display coordinates under aspect-fill.
private func normalizedPoint(_ point: CGPoint, bounds: CGSize, picture: CGSize?) -> (x: Double, y: Double) {
    guard bounds.width > 0, bounds.height > 0 else { return (0, 0) }
    var content = bounds
    if let picture, picture.width > 0, picture.height > 0 {
        let fill = max(bounds.width / picture.width, bounds.height / picture.height)
        content = CGSize(width: picture.width * fill, height: picture.height * fill)
    }
    let x = (point.x - (bounds.width - content.width) / 2) / content.width
    let y = (point.y - (bounds.height - content.height) / 2) / content.height
    return (min(max(x, 0), 1), min(max(y, 0), 1))
}

private extension ClientSession {
    /// Size of the picture on screen. The decoder knows it the moment a resize lands; the display
    /// from `welcome` only describes the first one.
    var pictureSize: CGSize? {
        decoder.pixelSize ?? activeDisplay.map { CGSize(width: $0.pixelWidth, height: $0.pixelHeight) }
    }
}

#if os(iOS)
/// Fingers and Apple Pencil. A mouse or trackpad pointer has recognizers of its own.
private let fingerTouchTypes = [UITouch.TouchType.direct, .pencil].map { NSNumber(value: $0.rawValue) }

/// Unified iOS stream canvas hosting `AVSampleBufferDisplayLayer` inside a native `UIScrollView`.
/// Because touch gestures convert directly via `gesture.location(in: videoView)`, finger coordinates
/// stay sub-pixel aligned with rendered video at any zoom (1x–4x), pan offset, or rotation.
struct IOSStreamCanvas: UIViewRepresentable {
    let session: ClientSession
    let mode: PointerMode
    let shortcutMap: HardwareShortcutMap
    let softKeyboard: Bool
    /// False while an overlay (pairing card) needs the keyboard.
    let capturesKeyboard: Bool
    /// True over a live stream, where the Mac draws its own cursor.
    let hidesPointer: Bool
    let obscuredBottom: CGFloat
    let resetZoomToken: Int
    let onMetrics: (ViewportMetrics) -> Void
    let onZoomStateChanged: (Bool) -> Void
    let onSoftKeyboardChanged: (Bool) -> Void
    let onToggleChrome: () -> Void

    func makeUIView(context: Context) -> StreamCanvasView {
        let view = StreamCanvasView(decoder: session.decoder)
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: StreamCanvasView, context: Context) {
        view.session = session
        view.mode = mode
        view.shortcutMap = shortcutMap
        view.softKeyboard = softKeyboard
        view.capturesKeyboard = capturesKeyboard
        view.hidesPointer = hidesPointer
        view.obscuredBottom = obscuredBottom
        view.onMetrics = onMetrics
        view.onZoomStateChanged = onZoomStateChanged
        view.onSoftKeyboardChanged = onSoftKeyboardChanged
        view.onToggleChrome = onToggleChrome
        view.applyResetToken(resetZoomToken)
    }
}

final class StreamCanvasView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    weak var session: ClientSession? {
        didSet {
            if session !== oldValue {
                HardwareKeyboard.syncMap(shortcutMap, to: session)
            }
        }
    }
    var mode: PointerMode = .touch {
        didSet { if mode != oldValue { updateGestureRouting() } }
    }
    var shortcutMap: HardwareShortcutMap = .option {
        didSet { HardwareKeyboard.syncMap(shortcutMap, to: session) }
    }
    var onMetrics: ((ViewportMetrics) -> Void)?
    var onZoomStateChanged: ((Bool) -> Void)?
    var onSoftKeyboardChanged: ((Bool) -> Void)?
    var onToggleChrome: (() -> Void)?
    var softKeyboard = false {
        didSet {
            guard softKeyboard != oldValue else { return }
            // Take the keyboard back only from our own proxy, never from a field that took it over.
            if softKeyboard || keyboardProxy.isFirstResponder { claimKeyboard() }
        }
    }

    /// The pairing card's code field gives the keyboard up to no one: take it back, or a hardware
    /// keyboard stays dead until the software one is toggled.
    var capturesKeyboard = true {
        didSet {
            guard capturesKeyboard != oldValue else { return }
            if capturesKeyboard {
                claimKeyboard()
            } else {
                HardwareKeyboard.releaseAll(to: session)
            }
        }
    }

    var hidesPointer = false {
        didSet { if hidesPointer != oldValue { pointerInteraction.invalidate() } }
    }

    /// Height at the bottom covered by the keyboard and its key bar. The Mac screen slides up from
    /// under them instead of being resized, so typing never reflows the remote desktop.
    var obscuredBottom: CGFloat = 0 {
        didSet { if obscuredBottom != oldValue { slideClearOfKeyboard(animated: true) } }
    }

    private let scrollView = ZoomScrollView()
    private let videoView = VideoDecoderView.SampleBufferView()
    private let keyboardProxy = KeyboardProxyView()
    private let trackpad = TrackpadGestures()
    private let remoteScroll = UIPanGestureRecognizer()
    /// Tells a pinch from a two-finger scroll, in either pointer mode.
    private let fingers = TouchClusterTracker()
    /// Resets the zoom, so it only competes with the two-finger right click while zoomed.
    private let twoFingerDoubleTap = UITapGestureRecognizer()
    private let touchPan = UIPanGestureRecognizer()
    /// Direct Touch recognizers; Trackpad mode swaps them for `trackpad`'s.
    private var touchRecognizers: [UIGestureRecognizer] = []
    /// Set while a Direct Touch drag holds the left button down: the last point sent.
    private var touchDragPoint: CGPoint?
    private let pointerScroll = UIPanGestureRecognizer()
    private lazy var pointerInteraction = UIPointerInteraction(delegate: self)
    /// Set while a mouse or trackpad button is held: the last point sent, and which button.
    private var pointerPress: (point: CGPoint, secondary: Bool)?
    /// Where the pointer last hovered: a scroll happens there.
    private var pointerLocation: CGPoint?
    /// Where Direct Touch last pressed: the row to keep in view when the keyboard comes up.
    private var lastPress: (y: CGFloat, time: TimeInterval)?
    private let rightClickHaptic = UIImpactFeedbackGenerator(style: .light)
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
        twoFingerDoubleTap.addTarget(self, action: #selector(resetZoom))
        twoFingerDoubleTap.numberOfTouchesRequired = 2
        twoFingerDoubleTap.numberOfTapsRequired = 2
        twoFingerTap.require(toFail: twoFingerDoubleTap)
        let threeFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap))
        threeFingerTap.numberOfTouchesRequired = 3
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
        longPress.minimumPressDuration = 0.45
        touchPan.addTarget(self, action: #selector(handlePan))
        touchPan.maximumNumberOfTouches = 1
        remoteScroll.addTarget(self, action: #selector(handleScroll))
        remoteScroll.minimumNumberOfTouches = 2
        remoteScroll.maximumNumberOfTouches = 2
        remoteScroll.delegate = self
        // Fingers land a few milliseconds apart: a tap waits for every gesture with more fingers to fail.
        tap.require(toFail: twoFingerTap)
        tap.require(toFail: threeFingerTap)
        tap.require(toFail: remoteScroll)
        twoFingerTap.require(toFail: threeFingerTap)
        twoFingerTap.require(toFail: remoteScroll)
        touchRecognizers = [tap, twoFingerTap, longPress, touchPan]
        let fingerRecognizers = [tap, twoFingerTap, twoFingerDoubleTap, threeFingerTap, longPress, touchPan, remoteScroll, fingers]
        fingerRecognizers.forEach { $0.allowedTouchTypes = fingerTouchTypes }
        fingerRecognizers.forEach(addGestureRecognizer)
        installPointer()

        trackpad.session = { [weak self] in self?.session }
        trackpad.isAvailable = { [weak self] in
            guard let self else { return false }
            return !self.isPinching() && !self.scrollView.isDragging && !self.scrollView.panGestureRecognizer.isActive
        }
        trackpad.install(on: self)
        trackpad.secondaryTap.require(toFail: twoFingerDoubleTap)
        trackpad.attachThreeFingerTap(threeFingerTap)
        // Pinch and scroll each begin only on their own kind of movement. Neither may wait for the other to
        // fail: a pinch doesn't fail until the fingers lift.
        scrollView.canPinch = { [weak self] in
            guard let self else { return false }
            return self.scrollView.zoomScale > 1.01 || self.fingers.isPairSpreading() != false
        }
        trackpad.canBeginScroll = { [weak self] in self?.fingers.isPairSpreading() != true }

        keyboardProxy.session = { [weak self] in self?.session }
        keyboardProxy.isCapturing = { [weak self] in self?.capturesKeyboard ?? false }
        keyboardProxy.onEndEditing = { [weak self] in self?.softKeyboardEnded() }
        addSubview(keyboardProxy)
        updateGestureRouting()
        NotificationCenter.default.addObserver(
            self, selector: #selector(releasePointer),
            name: UIApplication.willResignActiveNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(sceneWillDeactivate),
            name: UIScene.willDeactivateNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(sceneDidActivate),
            name: UIScene.didActivateNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowResignedKey),
            name: UIWindow.didResignKeyNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowBecameKey),
            name: UIWindow.didBecomeKeyNotification, object: nil
        )
    }

    required init?(coder: NSCoder) { fatalError() }

    private lazy var interceptedKeyCommands: [UIKeyCommand] = HardwareKeyboard.makeInterceptedKeyCommands(
        action: #selector(handleInterceptedKeyCommand(_:))
    )

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        capturesKeyboard ? interceptedKeyCommands : nil
    }

    /// Three-finger swipes belong to the remote Mac, not to iOS undo/redo.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        claimKeyboard()
        reportMetrics()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { releasePointer() }
    }

    /// The remote mouse button and hardware keys must never stay down once our gestures or presses
    /// can no longer end them.
    @objc private func releasePointer() {
        endTouchDrag()
        endPointerPress()
        trackpad.cancel()
        HardwareKeyboard.releaseAll(to: session)
    }

    /// Stage Manager / Split View / iPadOS multi-window focus moved to another scene.
    @objc private func sceneWillDeactivate(_ note: Notification) {
        if note.object as? UIScene === window?.windowScene { releasePointer() }
    }

    @objc private func sceneDidActivate(_ note: Notification) {
        if note.object as? UIScene === window?.windowScene { reclaimKeyboardIfNeeded() }
    }

    /// Another window beside ours took the keyboard: a modifier's release would go there.
    @objc private func windowResignedKey(_ note: Notification) {
        if note.object as? UIWindow === window { releasePointer() }
    }

    @objc private func windowBecameKey(_ note: Notification) {
        if note.object as? UIWindow === window { reclaimKeyboardIfNeeded() }
    }

    private func reclaimKeyboardIfNeeded() {
        guard capturesKeyboard, window != nil else { return }
        let target: UIResponder = softKeyboard ? keyboardProxy : self
        if !target.isFirstResponder { target.becomeFirstResponder() }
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
            slideClearOfKeyboard(animated: false)
            updateGestureRouting()
        }
        reportMetrics()
    }

    private static let pressAnchorWindow: TimeInterval = 10
    private static let pressAnchorMargin: CGFloat = 56

    /// Keeps a row just pressed clear of the key bar; with none to go by, the bottom of the Mac
    /// screen, where a composer or a prompt sits. Zoomed in, the picture stays where it was put.
    private func slideClearOfKeyboard(animated: Bool) {
        var offset = scrollView.contentOffset
        if scrollView.zoomScale <= 1.01 {
            offset.y = obscuredBottom
            if let lastPress, ProcessInfo.processInfo.systemUptime - lastPress.time < Self.pressAnchorWindow {
                let visibleHeight = bounds.height - obscuredBottom
                offset.y = min(max(lastPress.y + Self.pressAnchorMargin - visibleHeight, 0), obscuredBottom)
            }
        }
        let apply = { [scrollView, obscuredBottom] in
            scrollView.contentInset.bottom = obscuredBottom
            scrollView.contentOffset = offset
        }
        if animated {
            UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .curveEaseOut], animations: apply)
        } else {
            apply()
        }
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

    /// The system took the keyboard away while we still wanted it (iPad's dismiss key, another
    /// field taking focus). A hardware keyboard hiding it leaves the proxy editing, so is not this.
    private func softKeyboardEnded() {
        Task { @MainActor [weak self] in
            guard let self, self.softKeyboard, self.window != nil, !self.keyboardProxy.isFirstResponder else { return }
            self.softKeyboard = false
            self.onSoftKeyboardChanged?(false)
        }
    }

    private func reportMetrics() {
        guard let screen = window?.windowScene?.screen, bounds.width > 0, bounds.height > 0 else { return }
        let metrics = ViewportMetrics(
            pointSize: bounds.size,
            scale: screen.scale,
            maximumFramesPerSecond: screen.maximumFramesPerSecond,
            screenShortSide: window.map { min($0.bounds.width, $0.bounds.height) } ?? 0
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
        if !touch { endTouchDrag() }
        trackpad.isEnabled = !touch
        trackpad.isScrollEnabled = !zoomed
        remoteScroll.isEnabled = touch && !zoomed
        pointerScroll.isEnabled = !zoomed
        twoFingerDoubleTap.isEnabled = zoomed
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
        if action == .down || action == .rightDown { lastPress = (pt.y, ProcessInfo.processInfo.systemUptime) }
        let p = normalizedPoint(pt, bounds: videoView.bounds.size, picture: session?.pictureSize)
        session?.sendInput(.absolutePointer(action: action, x: p.x, y: p.y, deltaX: dx, deltaY: dy))
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard !isPinching() else { return }
        reclaimKeyboardIfNeeded()
        let p = g.location(in: videoView)
        absolute(.move, inVideoPoint: p)
        absolute(.down, inVideoPoint: p)
        absolute(.up, inVideoPoint: p)
    }

    @objc private func handleTwoFingerTap(_ g: UITapGestureRecognizer) {
        guard !isPinching() else { return }
        let p = g.location(in: videoView)
        absolute(.rightDown, inVideoPoint: p)
        absolute(.rightUp, inVideoPoint: p)
    }

    /// Press-and-hold is a right click, unless the finger is the first of a pinch or a scroll.
    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, g.numberOfTouches == 1, !isPinching(), !remoteScroll.isActive else { return }
        let p = g.location(in: videoView)
        rightClickHaptic.impactOccurred()
        absolute(.move, inVideoPoint: p)
        absolute(.rightDown, inVideoPoint: p)
        absolute(.rightUp, inVideoPoint: p)
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        if isPinching() || scrollView.isDragging || scrollView.panGestureRecognizer.isActive || remoteScroll.isActive || g.numberOfTouches > 1 {
            endTouchDrag()
            return
        }
        let p = g.location(in: videoView)
        switch g.state {
        case .began:
            let t = g.translation(in: self)
            let start = CGPoint(x: p.x - t.x / scrollView.zoomScale, y: p.y - t.y / scrollView.zoomScale)
            absolute(.move, inVideoPoint: start)
            absolute(.down, inVideoPoint: start)
            absolute(.move, inVideoPoint: p)
            touchDragPoint = p
        case .changed:
            guard touchDragPoint != nil else { return }
            absolute(.move, inVideoPoint: p)
            touchDragPoint = p
        default:
            endTouchDrag()
        }
    }

    private func endTouchDrag() {
        guard let point = touchDragPoint else { return }
        touchDragPoint = nil
        absolute(.up, inVideoPoint: point)
    }

    @objc private func resetZoom() {
        scrollView.setZoomScale(1.0, animated: true)
        updateGestureRouting()
    }

    @objc private func handleThreeFingerTap() {
        onToggleChrome?()
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // A finger that moved before the second one landed is already dragging: the scroll takes over.
        g === remoteScroll && other === touchPan
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        g !== remoteScroll || fingers.isPairSpreading() != true
    }

    /// `pointerScroll` is for scroll wheels and trackpad scrolling only; touches have recognizers of their own.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        g !== pointerScroll
    }

    /// Two-finger drag scrolls the remote Mac at 1x (at > 1x, scrollView's built-in 2-finger pan takes over).
    @objc private func handleScroll(_ g: UIPanGestureRecognizer) {
        guard g.state == .began || g.state == .changed, !isPinching(), scrollView.zoomScale <= 1.01 else { return }
        if g.state == .began { endTouchDrag() }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        absolute(.scroll, inVideoPoint: g.location(in: videoView), dx: t.x, dy: t.y)
    }

    // MARK: Mouse and trackpad

    /// A mouse or trackpad drives the Mac's own cursor in either pointer mode: its position,
    /// buttons and scrolling go to the Mac as they are, and the local pointer hides over the stream.
    private func installPointer() {
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover))
        // Not a hovering Apple Pencil: it is a finger here, not a mouse.
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        addGestureRecognizer(hover)
        addGestureRecognizer(PointerButtonRecognizer(target: self, action: #selector(handlePointerButton)))
        pointerScroll.addTarget(self, action: #selector(handlePointerScroll))
        pointerScroll.allowedScrollTypesMask = .all
        pointerScroll.delegate = self
        addGestureRecognizer(pointerScroll)
        addInteraction(pointerInteraction)
    }

    @objc private func handleHover(_ g: UIHoverGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let p = g.location(in: videoView)
        pointerLocation = p
        absolute(.move, inVideoPoint: p)
    }

    @objc private func handlePointerButton(_ g: PointerButtonRecognizer) {
        let p = g.location(in: videoView)
        switch g.state {
        case .began:
            reclaimKeyboardIfNeeded()
            absolute(.move, inVideoPoint: p)
            absolute(g.isSecondary ? .rightDown : .down, inVideoPoint: p)
            pointerPress = (p, g.isSecondary)
            pointerLocation = p
        case .changed:
            guard pointerPress != nil else { return }
            absolute(.move, inVideoPoint: p)
            pointerPress?.point = p
            pointerLocation = p
        case .ended:
            if pointerPress != nil {
                pointerPress?.point = p
                pointerLocation = p
            }
            endPointerPress()
        default:
            endPointerPress()
        }
    }

    private func endPointerPress() {
        guard let press = pointerPress else { return }
        pointerPress = nil
        absolute(press.secondary ? .rightUp : .up, inVideoPoint: press.point)
    }

    @objc private func handlePointerScroll(_ g: UIPanGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        absolute(.scroll, inVideoPoint: pointerLocation ?? g.location(in: videoView), dx: t.x, dy: t.y)
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        hidesPointer ? .hidden() : nil
    }

    // MARK: Hardware keyboard

    @objc private func handleInterceptedKeyCommand(_ command: UIKeyCommand) {
        HardwareKeyboard.handle(command, to: session)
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

private final class ZoomScrollView: UIScrollView {
    var canPinch: () -> Bool = { true }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === pinchGestureRecognizer, !canPinch() { return false }
        return super.gestureRecognizerShouldBegin(g)
    }
}

/// A mouse or trackpad button, down for exactly as long as it is held, so a click, a double click
/// and a drag reach the Mac as they are made.
private final class PointerButtonRecognizer: UIGestureRecognizer {
    private(set) var isSecondary = false

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard state == .possible else { return }
        isSecondary = event.buttonMask.contains(.secondary)
        // The Mac has no use for a middle button as a left click.
        state = isSecondary || event.buttonMask.contains(.primary) ? .began : .failed
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .began || state == .changed { state = .changed }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .cancelled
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
    /// False while two fingers are pinching the hosting view.
    var canBeginScroll: () -> Bool = { true }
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
    /// Tells a lone finger from the trailing finger of a two- or three-finger gesture: fingers
    /// land and lift tens of milliseconds apart, and that stray must not click, move or drag.
    private let tracker = TouchClusterTracker()

    private var lastTapUp: (time: TimeInterval, location: CGPoint)?
    /// A finger landed right after a tap, on the same spot: if it moves, it drags.
    private var dragArmed = false
    private var isDragging = false
    private var holdSample: (time: TimeInterval, location: CGPoint)?
    private var scrollRemainder: CGPoint = .zero
    private var swipeFired = false
    private var lastRightClickTime: TimeInterval = 0
    private var lastScrollOrSwipeEndTime: TimeInterval = 0
    private let dragHaptic = UIImpactFeedbackGenerator(style: .light)

    private static let tapDragInterval: TimeInterval = 0.30
    private static let tapDragRadius: CGFloat = 44
    private static let swipeDistance: CGFloat = 44
    // Quiet periods after a multi-finger gesture before one finger may act again.
    private static let leftClickAfterMultiTouch: TimeInterval = 0.14
    private static let leftClickAfterRightClick: TimeInterval = 0.18
    private static let rightClickAfterScroll: TimeInterval = 0.12
    private static let dragAfterMultiTouch: TimeInterval = 0.25

    override init() {
        super.init()
        tap.addTarget(self, action: #selector(handleTap))
        secondaryTap.numberOfTouchesRequired = 2
        secondaryTap.addTarget(self, action: #selector(handleSecondaryTap))
        hold.minimumPressDuration = 0.45
        hold.numberOfTouchesRequired = 1
        hold.addTarget(self, action: #selector(handleHold))
        pan.maximumNumberOfTouches = 1
        pan.addTarget(self, action: #selector(handlePan))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        scroll.addTarget(self, action: #selector(handleScroll))
        swipe.minimumNumberOfTouches = 3
        swipe.maximumNumberOfTouches = 3
        swipe.addTarget(self, action: #selector(handleSwipe))
        recognizers.forEach {
            $0.delegate = self
            $0.allowedTouchTypes = fingerTouchTypes
        }

        // A tap waits for every gesture with more fingers to fail; each fails as its touches lift,
        // so a plain tap is not delayed.
        tap.require(toFail: secondaryTap)
        tap.require(toFail: scroll)
        tap.require(toFail: swipe)
        secondaryTap.require(toFail: scroll)
        secondaryTap.require(toFail: swipe)
        tracker.onMultiTouchDetected = { [weak self] in self?.resetDrag() }
    }

    func install(on view: UIView) {
        recognizers.forEach(view.addGestureRecognizer)
    }

    /// The host's three-finger tap yields to a swipe and outranks the one- and two-finger taps.
    func attachThreeFingerTap(_ chromeTap: UITapGestureRecognizer) {
        chromeTap.require(toFail: swipe)
        tap.require(toFail: chromeTap)
        secondaryTap.require(toFail: chromeTap)
    }

    private var recognizers: [UIGestureRecognizer] { [tracker, tap, secondaryTap, hold, pan, scroll, swipe] }

    private func applyEnabled() {
        recognizers.forEach { $0.isEnabled = isEnabled }
        scroll.isEnabled = isEnabled && isScrollEnabled
        if !isEnabled {
            lastRightClickTime = 0
            lastScrollOrSwipeEndTime = 0
            resetDrag()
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

    /// Releases the left button and forgets any tap-and-drag in the making.
    private func resetDrag() {
        dragArmed = false
        lastTapUp = nil
        endDrag()
    }

    /// For the host view when its gestures can no longer finish: it is leaving the window, or the
    /// app is leaving the foreground.
    func cancel() {
        holdSample = nil
        resetDrag()
    }

    // MARK: Guards

    private var isMultiFingerGestureActive: Bool { scroll.isActive || swipe.isActive }

    /// One finger, alone in its touch cluster, with no multi-finger gesture running.
    private var isSingleFinger: Bool {
        tracker.activeTouchCount <= 1 && tracker.peakTouchesInCluster <= 1
            && !isMultiFingerGestureActive && isAvailable()
    }

    private var canLeftClick: Bool {
        let now = Self.now
        return isAvailable() && tracker.activeTouchCount == 0 && tracker.effectivePeakTouches == 1
            && !isMultiFingerGestureActive
            && now - tracker.lastMultiTouchEndTime >= Self.leftClickAfterMultiTouch
            && now - lastRightClickTime >= Self.leftClickAfterRightClick
    }

    private var canRightClick: Bool {
        isAvailable() && tracker.effectivePeakTouches == 2 && !isMultiFingerGestureActive
            && Self.now - lastScrollOrSwipeEndTime >= Self.rightClickAfterScroll
    }

    private var canScroll: Bool {
        tracker.peakTouchesInCluster <= 2 && !swipe.isActive && isAvailable() && scroll.numberOfTouches == 2
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === tap { return canLeftClick }
        if g === secondaryTap { return canRightClick }
        if g === scroll { return canScroll && canBeginScroll() }
        if g === pan, !(pan.numberOfTouches == 1 && isSingleFinger) {
            dragArmed = false
            endDrag()
            return false
        }
        if g === hold, !(hold.numberOfTouches == 1 && isSingleFinger) {
            holdSample = nil
            endDrag()
            return false
        }
        return true
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard g === pan || g === hold else { return true }
        // A finger joining others is never the cursor finger. Asked of the touch itself, because
        // the tracker may not have counted it yet.
        guard tracker.isAlone(touch), !isMultiFingerGestureActive else {
            cancel()
            return false
        }
        if g === pan { armDrag(for: touch) }
        return true
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g === tracker || other === tracker
    }

    // MARK: One finger

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard canLeftClick else { return }
        send(.down)
        send(.up)
        dragArmed = false
        lastTapUp = (Self.now, g.location(in: g.view))
    }

    /// Arms tap-and-drag from the touch-down time, so a slow start to the drag still counts.
    private func armDrag(for touch: UITouch) {
        guard let last = lastTapUp else {
            dragArmed = false
            return
        }
        let now = Self.now
        let location = touch.location(in: pan.view)
        dragArmed = now - last.time <= Self.tapDragInterval
            && hypot(location.x - last.location.x, location.y - last.location.y) <= Self.tapDragRadius
            && now - tracker.lastMultiTouchEndTime >= Self.dragAfterMultiTouch
            && now - lastRightClickTime >= Self.dragAfterMultiTouch
        lastTapUp = nil
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began, .changed:
            let t = g.translation(in: g.view)
            g.setTranslation(.zero, in: g.view)
            guard g.numberOfTouches == 1, isSingleFinger else {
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
        case .began, .changed:
            guard g.numberOfTouches == 1, isSingleFinger else {
                holdSample = nil
                endDrag()
                return
            }
            if g.state == .began {
                dragHaptic.impactOccurred()
                beginDrag()
            } else if isDragging, let last = holdSample {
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
        guard canRightClick else { return }
        resetDrag()
        lastRightClickTime = Self.now
        send(.rightDown)
        send(.rightUp)
    }

    /// Natural scrolling; the host scrolls in whole pixels, so fractions carry over to the next event.
    @objc private func handleScroll(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            resetDrag()
            scrollRemainder = .zero
            fallthrough
        case .changed:
            let t = g.translation(in: g.view)
            g.setTranslation(.zero, in: g.view)
            guard canScroll else { return }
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
        default:
            lastScrollOrSwipeEndTime = Self.now
        }
    }

    // MARK: Three fingers

    /// Fires once per swipe, as soon as the fingers have travelled far enough along one axis.
    @objc private func handleSwipe(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            resetDrag()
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
            if swipeFired { lastScrollOrSwipeEndTime = Self.now }
        }
    }
}

/// Passive observer of every finger on a trackpad surface. It never blocks or delays another
/// recognizer; it only knows how many fingers are down and how many the current touch cluster
/// (first finger down until the last one lifts) peaked at.
private final class TouchClusterTracker: UIGestureRecognizer {
    var onMultiTouchDetected: (() -> Void)?
    private(set) var peakTouchesInCluster = 0
    private(set) var lastCompletedClusterPeak = 0
    /// Uptime at which the last cluster of two or more fingers lifted.
    private(set) var lastMultiTouchEndTime: TimeInterval = 0
    private var activeTouches: Set<UITouch> = []
    /// Where the first two fingers were when the second one landed.
    private var pairStart: [(touch: UITouch, point: CGPoint)] = [] {
        didSet { pairSpreads = nil }
    }
    private var pairSpreads: Bool?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    var activeTouchCount: Int {
        prune()
        return activeTouches.count
    }

    /// The peak of the cluster in progress, or of the one that just ended.
    var effectivePeakTouches: Int {
        activeTouchCount > 0 ? peakTouchesInCluster : lastCompletedClusterPeak
    }

    /// Whether the first two fingers changed their distance more than they travelled together. Settled the first
    /// time it is asked, so pinch and scroll can't both be refused. Nil without two fingers, as for a pinch on
    /// an iPad's trackpad.
    func isPairSpreading() -> Bool? {
        guard pairSpreads == nil, pairStart.count == 2 else { return pairSpreads }
        let (a, b) = (pairStart[0].point, pairStart[1].point)
        let (c, d) = (pairStart[0].touch.location(in: view), pairStart[1].touch.location(in: view))
        let spread = abs(hypot(c.x - d.x, c.y - d.y) - hypot(a.x - b.x, a.y - b.y))
        let travel = hypot(c.x + d.x - a.x - b.x, c.y + d.y - a.y - b.y) / 2
        pairSpreads = spread > travel
        return pairSpreads
    }

    func isAlone(_ touch: UITouch) -> Bool {
        prune()
        return activeTouches.subtracting([touch]).isEmpty
    }

    /// Recognizers hear about a lifted finger in no guaranteed order; the touch's own phase is
    /// already final, so a query made before our callback still sees the truth.
    private func prune() {
        guard !activeTouches.isEmpty else { return }
        activeTouches = activeTouches.filter { $0.phase != .ended && $0.phase != .cancelled }
        if activeTouches.isEmpty { completeCluster() }
    }

    private func completeCluster() {
        guard peakTouchesInCluster > 0 else { return }
        lastCompletedClusterPeak = peakTouchesInCluster
        if peakTouchesInCluster >= 2 { lastMultiTouchEndTime = ProcessInfo.processInfo.systemUptime }
        peakTouchesInCluster = 0
        pairStart = []
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        prune()
        activeTouches.formUnion(touches)
        let wasMultiTouch = peakTouchesInCluster >= 2
        peakTouchesInCluster = max(peakTouchesInCluster, activeTouches.count)
        if activeTouches.count == 2 { pairStart = activeTouches.map { ($0, $0.location(in: view)) } }
        if !wasMultiTouch, peakTouchesInCluster >= 2 { onMultiTouchDetected?() }
        state = state == .possible ? .began : .changed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(touches, as: .ended)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(touches, as: .cancelled)
    }

    private func finish(_ touches: Set<UITouch>, as finalState: UIGestureRecognizer.State) {
        activeTouches.subtract(touches)
        prune()
        guard activeTouches.isEmpty else { return }
        completeCluster()
        state = finalState
    }

    override func reset() {
        super.reset()
        activeTouches.removeAll()
        completeCluster()
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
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

    init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        isMultipleTouchEnabled = true

        trackpad.session = { [weak self] in self?.session }
        trackpad.install(on: self)
        let chromeTap = UITapGestureRecognizer(target: self, action: #selector(handleChromeTap))
        chromeTap.numberOfTouchesRequired = 3
        trackpad.attachThreeFingerTap(chromeTap)
        addGestureRecognizer(chromeTap)
        NotificationCenter.default.addObserver(
            self, selector: #selector(releasePointer),
            name: UIApplication.willResignActiveNotification, object: nil
        )
    }

    required init?(coder: NSCoder) { fatalError() }

    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { releasePointer() }
    }

    /// Rotating out of Portrait Split mid-drag removes this view; the button must not stay down.
    @objc private func releasePointer() {
        trackpad.cancel()
    }

    @objc private func handleChromeTap() {
        onToggleChrome?()
    }
}

// MARK: - Keyboard

/// Bluetooth / USB keyboard presses and preempted `UIKeyCommand`s → Mac key events, whichever view
/// is first responder.
@MainActor
private enum HardwareKeyboard {
    private struct CommandLookupKey: Hashable {
        let input: String
        let modifiers: Int
    }

    private struct PreemptedShortcut {
        let input: String
        let modifiers: UIKeyModifierFlags
        let hidUsage: Int
    }

    /// Shortcuts that iPadOS 26's menu bar, focus engine, text system, or input-source switcher
    /// would otherwise steal before `pressesBegan`. Registered with `wantsPriorityOverSystemBehavior`
    /// so they route straight through `HardwareKeyboardState` to the Mac.
    ///
    /// Note: SpringBoard still hard-intercepts ⌘Tab, ⌘Space, ⌘⇧3/4, and fullscreen ⌘H globally;
    /// ⌘Space / ⌘H / ⌘⇧3/4 are still listed here on a best-effort basis while `HardwareShortcutMap`
    /// provides the hardware substitute remap (default ⌥Tab / ⌥Space).
    private static let preemptedShortcuts: [PreemptedShortcut] = [
        // Window & app lifecycle (iPadOS 26 menu bar + multi-scene commands)
        PreemptedShortcut(input: "h", modifiers: .command, hidUsage: 0x0B),
        PreemptedShortcut(input: "h", modifiers: [.command, .alternate], hidUsage: 0x0B),
        PreemptedShortcut(input: "m", modifiers: .command, hidUsage: 0x10),
        PreemptedShortcut(input: "m", modifiers: [.command, .alternate], hidUsage: 0x10),
        PreemptedShortcut(input: "q", modifiers: .command, hidUsage: 0x14),
        PreemptedShortcut(input: "w", modifiers: .command, hidUsage: 0x1A),
        PreemptedShortcut(input: "w", modifiers: [.command, .shift], hidUsage: 0x1A),
        PreemptedShortcut(input: "w", modifiers: [.command, .alternate], hidUsage: 0x1A),
        PreemptedShortcut(input: "n", modifiers: .command, hidUsage: 0x11),
        PreemptedShortcut(input: "n", modifiers: [.command, .shift], hidUsage: 0x11),
        PreemptedShortcut(input: "n", modifiers: [.command, .alternate], hidUsage: 0x11),
        PreemptedShortcut(input: "t", modifiers: .command, hidUsage: 0x17),
        PreemptedShortcut(input: "t", modifiers: [.command, .shift], hidUsage: 0x17),
        PreemptedShortcut(input: ",", modifiers: .command, hidUsage: 0x36),
        PreemptedShortcut(input: "f", modifiers: [.command, .control], hidUsage: 0x09),
        // System, Spotlight, input source, cancel, screenshots
        PreemptedShortcut(input: " ", modifiers: .command, hidUsage: 0x2C),
        PreemptedShortcut(input: " ", modifiers: [.command, .alternate], hidUsage: 0x2C),
        PreemptedShortcut(input: " ", modifiers: .control, hidUsage: 0x2C),
        PreemptedShortcut(input: " ", modifiers: [.control, .shift], hidUsage: 0x2C),
        PreemptedShortcut(input: " ", modifiers: .alternate, hidUsage: 0x2C),
        PreemptedShortcut(input: ".", modifiers: .command, hidUsage: 0x37),
        PreemptedShortcut(input: "3", modifiers: [.command, .shift], hidUsage: 0x20),
        PreemptedShortcut(input: "4", modifiers: [.command, .shift], hidUsage: 0x21),
        PreemptedShortcut(input: "5", modifiers: [.command, .shift], hidUsage: 0x22),
        // Focus & tab navigation (preempts Full Keyboard Access and UITextView focus)
        PreemptedShortcut(input: "\t", modifiers: [], hidUsage: 0x2B),
        PreemptedShortcut(input: "\t", modifiers: .shift, hidUsage: 0x2B),
        PreemptedShortcut(input: "\t", modifiers: .alternate, hidUsage: 0x2B),
        PreemptedShortcut(input: "\t", modifiers: [.alternate, .shift], hidUsage: 0x2B),
        PreemptedShortcut(input: "\t", modifiers: .control, hidUsage: 0x2B),
        PreemptedShortcut(input: "\t", modifiers: [.control, .shift], hidUsage: 0x2B),
        PreemptedShortcut(input: UIKeyCommand.inputEscape, modifiers: [], hidUsage: 0x29),
        // Standard Edit / Document / Find menu (iPadOS 26 menu bar + UITextView proxy)
        PreemptedShortcut(input: "z", modifiers: .command, hidUsage: 0x1D),
        PreemptedShortcut(input: "z", modifiers: [.command, .shift], hidUsage: 0x1D),
        PreemptedShortcut(input: "x", modifiers: .command, hidUsage: 0x1B),
        PreemptedShortcut(input: "c", modifiers: .command, hidUsage: 0x06),
        PreemptedShortcut(input: "v", modifiers: .command, hidUsage: 0x19),
        PreemptedShortcut(input: "a", modifiers: .command, hidUsage: 0x04),
        PreemptedShortcut(input: "f", modifiers: .command, hidUsage: 0x09),
        PreemptedShortcut(input: "f", modifiers: [.command, .alternate], hidUsage: 0x09),
        PreemptedShortcut(input: "g", modifiers: .command, hidUsage: 0x0A),
        PreemptedShortcut(input: "g", modifiers: [.command, .shift], hidUsage: 0x0A),
        PreemptedShortcut(input: "s", modifiers: .command, hidUsage: 0x16),
        PreemptedShortcut(input: "s", modifiers: [.command, .shift], hidUsage: 0x16),
        PreemptedShortcut(input: "o", modifiers: .command, hidUsage: 0x12),
        PreemptedShortcut(input: "p", modifiers: .command, hidUsage: 0x13),
        PreemptedShortcut(input: "b", modifiers: .command, hidUsage: 0x05),
        PreemptedShortcut(input: "i", modifiers: .command, hidUsage: 0x0C),
        PreemptedShortcut(input: "u", modifiers: .command, hidUsage: 0x18),
    ]

    private static let relevantModifiers: UIKeyModifierFlags = [.shift, .control, .alternate, .command]

    private static let hidUsageByCommand: [CommandLookupKey: Int] = {
        var table: [CommandLookupKey: Int] = [:]
        for item in preemptedShortcuts {
            let key = CommandLookupKey(
                input: item.input,
                modifiers: item.modifiers.intersection(relevantModifiers).rawValue
            )
            table[key] = item.hidUsage
        }
        return table
    }()

    static func makeInterceptedKeyCommands(action: Selector) -> [UIKeyCommand] {
        preemptedShortcuts.map { item in
            let command = UIKeyCommand(input: item.input, modifierFlags: item.modifiers, action: action)
            command.wantsPriorityOverSystemBehavior = true
            command.allowsAutomaticLocalization = false
            command.allowsAutomaticMirroring = false
            return command
        }
    }

    static func syncMap(_ map: HardwareShortcutMap, to session: ClientSession?) {
        guard let session else { return }
        for event in session.hardwareKeyboard.setMap(map) {
            session.sendInput(event)
        }
    }

    static func handle(_ command: UIKeyCommand, to session: ClientSession?) {
        guard let session, let input = command.input else { return }
        let lookup = CommandLookupKey(
            input: input,
            modifiers: command.modifierFlags.intersection(relevantModifiers).rawValue
        )
        guard let hidUsage = hidUsageByCommand[lookup] else { return }
        let result = session.hardwareKeyboard.handleInterceptedCommand(
            hidUsage: hidUsage,
            physicalModifiers: modifiers(command.modifierFlags),
            latchedModifiers: session.latchedModifiers
        )
        for event in result.events {
            session.sendInput(event)
        }
        if result.consumedLatched {
            session.latchedModifiers = []
        }
    }

    /// Returns true when every press mapped to a Mac key and was sent. Modifiers latched on the
    /// accessory bar join the hardware ones and release with the key.
    static func forward(_ presses: Set<UIPress>, isDown: Bool, to session: ClientSession?) -> Bool {
        guard let session else { return false }
        var handled = true
        var consumedLatched = false
        for press in presses {
            guard let key = press.key else {
                handled = false
                continue
            }
            let result = session.hardwareKeyboard.handlePress(
                hidUsage: key.keyCode.rawValue,
                isDown: isDown,
                physicalModifiers: modifiers(key.modifierFlags),
                latchedModifiers: consumedLatched ? [] : session.latchedModifiers
            )
            if !result.recognized {
                handled = false
                continue
            }
            for event in result.events {
                session.sendInput(event)
            }
            if result.consumedLatched { consumedLatched = true }
        }
        if consumedLatched {
            session.latchedModifiers = []
        }
        return handled
    }

    /// Lets go of every held key and modifier whose release will never arrive (⌘Tab away, Spotlight,
    /// Stage Manager focus switch, or overlay takeover).
    static func releaseAll(to session: ClientSession?) {
        guard let session else { return }
        for event in session.hardwareKeyboard.releaseAll() {
            session.sendInput(event)
        }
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
    var isCapturing: () -> Bool = { true }
    var onEndEditing: (() -> Void)?
    private var dictationFlush: Task<Void, Never>?
    private lazy var interceptedKeyCommands: [UIKeyCommand] = HardwareKeyboard.makeInterceptedKeyCommands(
        action: #selector(handleInterceptedKeyCommand(_:))
    )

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

    override var keyCommands: [UIKeyCommand]? {
        isCapturing() ? interceptedKeyCommands : nil
    }

    @objc private func handleInterceptedKeyCommand(_ command: UIKeyCommand) {
        HardwareKeyboard.handle(command, to: session())
    }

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

    func textViewDidEndEditing(_ textView: UITextView) {
        onEndEditing?()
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

    static func dismantleNSView(_ nsView: PointerSurfaceView, coordinator: ()) {
        nsView.tearDown()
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
                installEventTapIfNeeded()
            } else {
                releaseHeldKeyboardInputs()
                if window?.firstResponder === self {
                    window?.makeFirstResponder(nil)
                }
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
    /// Modifier and regular keys the remote Mac currently holds down on our behalf.
    private var heldModifierKeys: Set<UInt16> = []
    private var heldRegularKeys: Set<UInt16> = []
    /// Intercepts system-level shortcuts (`⌘Tab`, `⌘Space`, `⌃←/→`, etc.) before local macOS steals them
    /// whenever this stream window is focused, with zero UI switches required.
    private var eventTap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var tapRetained: Unmanaged<PointerSurfaceView>?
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

    func tearDown() {
        windowDidResignKey()
        removeEventTap()
    }

    isolated deinit {
        removeEventTap()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didResignActiveNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: nil)
        // Leaving with the pointer hidden would strand an invisible cursor over the next screen.
        if newWindow == nil {
            windowDidResignKey()
            removeEventTap()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        window.acceptsMouseMovedEvents = true
        if capturesKeyboard {
            window.makeFirstResponder(self)
            installEventTapIfNeeded()
        }
        window.invalidateCursorRects(for: self)
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidResignKey), name: NSWindow.didResignKeyNotification, object: window
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: window
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidResignKey), name: NSApplication.didResignActiveNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidBecomeKey), name: NSApplication.didBecomeActiveNotification, object: nil
        )
    }

    private func releaseHeldKeyboardInputs() {
        for keyCode in heldRegularKeys {
            session?.sendInput(.key(keyCode: keyCode, isDown: false, modifiers: []))
        }
        heldRegularKeys = []
        for keyCode in heldModifierKeys {
            session?.sendInput(.key(keyCode: keyCode, isDown: false, modifiers: []))
        }
        heldModifierKeys = []
    }

    /// A window that is not key hears no mouse moves and no modifier releases: bring the local
    /// cursor back, and let go of any keys/modifiers whose release will never arrive.
    @objc private func windowDidResignKey() {
        releaseHeldKeyboardInputs()
        if mouseInsideView {
            mouseInsideView = false
            syncCursorState()
        }
    }

    @objc private func windowDidBecomeKey() {
        guard let window else { return }
        if capturesKeyboard {
            installEventTapIfNeeded()
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        mouseInsideView = bounds.contains(point)
        inLocalEdgeZone = isLocalExclusionZone(point)
        syncCursorState()
    }

    // MARK: - System Shortcut Passthrough (CGEventTap)

    private var isTapIntercepting: Bool {
        guard capturesKeyboard,
              NSApp.isActive,
              let window,
              window.isKeyWindow,
              window.attachedSheet == nil,
              !(window.firstResponder is NSText)
        else { return false }
        return true
    }

    private func installEventTapIfNeeded() {
        guard eventTap == nil else { return }
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let retained = Unmanaged.passRetained(self)
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let view = Unmanaged<PointerSurfaceView>.fromOpaque(info).takeUnretainedValue()
            let swallow = MainActor.assumeIsolated { view.handleTapEvent(type, event) }
            return swallow ? nil : Unmanaged.passUnretained(event)
        }
        let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: retained.toOpaque()
        ) ?? CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: retained.toOpaque()
        )
        guard let tap else {
            retained.release()
            return
        }
        eventTap = tap
        tapRetained = retained
        tapSource = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func removeEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let source = tapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            tapSource = nil
        }
        if let retained = tapRetained {
            retained.release()
            tapRetained = nil
        }
    }

    /// Returns `true` to swallow the event locally, `false` to pass it through to macOS.
    private func handleTapEvent(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        let kind: MacKeyPassthrough.KeyKind
        switch type {
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flagsChanged
        default: return false
        }
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let userData = event.getIntegerValueField(.eventSourceUserData)

        let decision = MacKeyPassthrough.classify(
            kind: kind,
            keyCode: keyCode,
            rawFlags: event.flags.rawValue,
            isAutorepeat: isAutorepeat,
            isIntercepting: isTapIntercepting,
            eventSourceUserData: userData
        )
        switch decision {
        case .passThrough:
            return false
        case let .toggleChrome(fireAction):
            if fireAction { onToggleChrome?() }
            return true
        case let .forward(code, isDown, modifiers):
            if kind == .flagsChanged {
                if code != 57 {
                    if isDown { heldModifierKeys.insert(code) } else { heldModifierKeys.remove(code) }
                }
            } else {
                if isDown { heldRegularKeys.insert(code) } else { heldRegularKeys.remove(code) }
            }
            session?.sendInput(.key(keyCode: code, isDown: isDown, modifiers: modifiers))
            return true
        }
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
        let p = normalizedPoint(convert(event.locationInWindow, from: nil), bounds: bounds.size, picture: session?.pictureSize)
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
        let isDown = event.modifierFlags.contains(flag)
        if flag != .capsLock {
            if isDown { heldModifierKeys.insert(event.keyCode) } else { heldModifierKeys.remove(event.keyCode) }
        }
        key(event, isDown: isDown)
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
