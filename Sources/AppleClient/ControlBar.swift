#if os(iOS)
import SharedCore
import SwiftUI

/// Every control of a session in one row. Where it fits, three glass groups fill the width: the session, the keys,
/// the ways to point, show, talk and type. A phone held upright gets one capsule whose keys scroll between the
/// pinned ends, and what is used least moves into the menu.
struct ControlBar: View {
    let session: ClientSession
    let width: CGFloat
    @Binding var mode: PointerMode
    @Binding var keyboardActive: Bool
    let isZoomed: Bool
    /// Over the Mac rather than beside it, where a busy Dock would show through the glass.
    let floats: Bool
    let onResetZoom: () -> Void
    /// Nil where the screen rotates freely.
    let onRotate: (() -> Void)?
    /// Nil where the bar has a place of its own.
    let onHide: (() -> Void)?
    /// The bar runs along the head of the screen, so it hides upward.
    var hidesUpward = false
    let onDisconnect: () -> Void

    private static let buttonHeight: CGFloat = 36
    private static let minimumButtonWidth: CGFloat = 34
    private static let groupInset: CGFloat = 4
    private static let groupSpacing: CGFloat = 8

    var body: some View {
        let sessionCount = onRotate == nil ? 3 : 4
        let inputCount = 3 + (session.hostMicrophoneReady == nil ? 0 : 1) + (onHide == nil ? 0 : 1)
        let count = CGFloat(sessionCount + AccessoryKeys.count + inputCount)
        let spread = (width - Self.groupInset * 6 - Self.groupSpacing * 2) / count
        Group {
            if spread >= Self.minimumButtonWidth {
                groups(CGSize(width: spread, height: Self.buttonHeight))
            } else {
                compact(CGSize(width: Self.minimumButtonWidth, height: Self.buttonHeight))
            }
        }
        .labelStyle(.iconOnly)
        .font(.body.weight(.medium))
    }

    private func groups(_ size: CGSize) -> some View {
        HStack(spacing: Self.groupSpacing) {
            group {
                disconnectButton
                rotateButton
                menu("Power", systemImage: "power", size: size) { PowerMenuItems(session: session) }
                moreMenu(size, includesAll: false)
            }
            group { AccessoryKeys(session: session) }
            group {
                Button(
                    mode == .touch ? "Touch" : "Trackpad",
                    systemImage: mode == .touch ? "hand.point.up.left" : "rectangle.and.hand.point.up.left"
                ) {
                    mode = mode == .touch ? .trackpad : .touch
                }
                .foregroundStyle(mode == .trackpad ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                ScreenshotButton(session: session)
                MicrophoneButton(session: session, size: size)
                keyboardButton
                if let onHide { Button("Hide Controls", systemImage: hidesUpward ? "chevron.up" : "chevron.down", action: onHide) }
            }
        }
        .buttonStyle(ControlBarButtonStyle(size: size))
    }

    private func group(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 0, content: content)
            .padding(Self.groupInset)
            .glassEffect(.regular.tint(floats ? .black.opacity(0.7) : nil).interactive(), in: .capsule)
    }

    private func compact(_ size: CGSize) -> some View {
        let pinned = CGFloat(4 + (onRotate == nil ? 0 : 1) + (session.hostMicrophoneReady == nil ? 0 : 1))
        let keyRoom = width - pinned * (size.width + 2) - 12 - 2 * 3 - ScrollingAccessoryKeys.inset * 2
        // All of them where they fit. Otherwise the last one in view is cut in half, which says the row scrolls.
        let visible = keyRoom / size.width
        let shown = visible >= CGFloat(AccessoryKeys.count)
            ? CGFloat(AccessoryKeys.count) : max((visible - 0.5).rounded(.down) + 0.5, 0.5)
        let keyWidth = keyRoom / shown
        return HStack(spacing: 2) {
            disconnectButton
            rotateButton
            divider
            ScrollingAccessoryKeys(session: session)
                .buttonStyle(ControlBarButtonStyle(size: CGSize(width: keyWidth, height: size.height)))
            divider
            ScreenshotButton(session: session)
            MicrophoneButton(session: session, size: size)
            keyboardButton
            moreMenu(size, includesAll: true)
        }
        .buttonStyle(ControlBarButtonStyle(size: size))
        .padding(.horizontal, 6)
        .padding(.vertical, Self.groupInset)
        .glassEffect(.regular.tint(floats ? .black.opacity(0.7) : nil).interactive(), in: .capsule)
    }

    private var divider: some View {
        Rectangle()
            .fill(.white.opacity(0.14))
            .frame(width: 1, height: 18)
    }

    private var disconnectButton: some View {
        Button("Disconnect", systemImage: "xmark", action: onDisconnect)
    }

    @ViewBuilder
    private var rotateButton: some View {
        if let onRotate { Button("Rotate", systemImage: "rectangle.portrait.rotate", action: onRotate) }
    }

    private var keyboardButton: some View {
        Button("Keyboard", systemImage: keyboardActive ? "keyboard.chevron.compact.down" : "keyboard") {
            withAnimation(.spring(duration: 0.3)) { keyboardActive.toggle() }
        }
        .foregroundStyle(keyboardActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
    }

    private func moreMenu(_ size: CGSize, includesAll: Bool) -> some View {
        menu("More", systemImage: "ellipsis", size: size) {
            Button(
                session.isMuted ? "Unmute" : "Mute",
                systemImage: session.isMuted ? "speaker.wave.2" : "speaker.slash"
            ) {
                session.isMuted.toggle()
            }
            VoiceKeyMenu(session: session)
            DisplayScalePicker(session: session)
            if includesAll {
                Picker("Pointer", selection: $mode) {
                    Label("Touch", systemImage: "hand.point.up.left").tag(PointerMode.touch)
                    Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(PointerMode.trackpad)
                }
                .pickerStyle(.inline)
            }
            if isZoomed {
                Button("Reset Zoom", systemImage: "arrow.down.right.and.arrow.up.left", action: onResetZoom)
            }
            Button("Refresh Stream", systemImage: "arrow.triangle.2.circlepath") { session.requestIDR() }
            if includesAll {
                Menu("Power", systemImage: "power") { PowerMenuItems(session: session) }
                if let onHide { Button("Hide Controls", systemImage: hidesUpward ? "chevron.up" : "chevron.down", action: onHide) }
            }
            Divider()
            Text(["\(session.fps)fps", session.rttMs.map { "\($0)ms" } ?? "–", session.irohPath].compactMap(\.self).joined(separator: " · "))
        }
    }

    private func menu(
        _ title: String,
        systemImage: String,
        size: CGSize,
        @ViewBuilder items: () -> some View
    ) -> some View {
        Menu(content: items) {
            Image(systemName: systemImage)
                .frame(width: size.width, height: size.height)
                .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(title)
    }
}

/// Takes the picture on screen at the moment of the tap and hands it to the share sheet.
private struct ScreenshotButton: View {
    let session: ClientSession

    @State private var anchor = UIView()
    @State private var shots = 0

    var body: some View {
        Button("Screenshot", systemImage: "camera.viewfinder", action: take)
            .background { Anchor(view: anchor) }
            .sensoryFeedback(.success, trigger: shots)
    }

    private func take() {
        guard let image = session.decoder.currentImage(),
              let data = UIImage(cgImage: image).pngData(),
              var presenter = anchor.window?.rootViewController
        else { return }
        while let presented = presenter.presentedViewController { presenter = presented }

        let time = Date.now.formatted(.verbatim(
            "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
            timeZone: .current, calendar: .init(identifier: .gregorian)
        ))
        // Whatever it is shared with may read the file after the sheet is gone, so it stays until the next one.
        let folder = URL.temporaryDirectory.appending(path: "Screenshots", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Screenshot \(time).png")
        guard (try? data.write(to: file)) != nil else { return }
        shots += 1

        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = anchor
        sheet.popoverPresentationController?.sourceRect = anchor.bounds
        presenter.present(sheet, animated: true)
    }

    /// Where on screen, and in which window, the share sheet belongs.
    private struct Anchor: UIViewRepresentable {
        let view: UIView

        func makeUIView(context: Context) -> UIView { view }
        func updateUIView(_ uiView: UIView, context: Context) {}
    }
}

/// Sticky modifiers and the keys a phone keyboard lacks. The arrows take the modifiers' place on demand,
/// where a latched modifier still applies to them.
private struct AccessoryKeys: View {
    static let count = 8

    let session: ClientSession

    @State private var showsArrows = false

    var body: some View {
        HStack(spacing: 0) {
            if showsArrows {
                key("Left", "arrow.left", MacKeyCode.leftArrow)
                key("Up", "arrow.up", MacKeyCode.upArrow)
                key("Down", "arrow.down", MacKeyCode.downArrow)
                key("Right", "arrow.right", MacKeyCode.rightArrow)
            } else {
                modifier(.command, "command")
                modifier(.option, "option")
                modifier(.control, "control")
                modifier(.shift, "shift")
            }
            Button("Arrow Keys", systemImage: "arrow.up.and.down.and.arrow.left.and.right") {
                withAnimation(.spring(duration: 0.25)) { showsArrows.toggle() }
            }
            .foregroundStyle(showsArrows ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            key("Escape", "escape", MacKeyCode.escape)
            key("Tab", "arrow.right.to.line", MacKeyCode.tab)
            key("Return", "return", MacKeyCode.returnKey)
        }
    }

    private func key(_ title: String, _ symbol: String, _ keyCode: UInt16) -> some View {
        Button(title, systemImage: symbol) { session.sendKey(keyCode) }
    }

    /// Latches for the next key, then releases; tap again to release early.
    private func modifier(_ modifier: KeyModifiers, _ symbol: String) -> some View {
        let latched = session.latchedModifiers.contains(modifier)
        return Button(symbol.capitalized, systemImage: symbol) {
            if latched {
                session.latchedModifiers.remove(modifier)
            } else {
                session.latchedModifiers.insert(modifier)
            }
        }
        .foregroundStyle(latched ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        .background(.tint.opacity(latched ? 0.18 : 0), in: .circle)
    }
}

/// The key row scrolling under faded edges, for where it does not fit.
private struct ScrollingAccessoryKeys: View {
    static let inset: CGFloat = 4

    let session: ClientSession

    var body: some View {
        ScrollView(.horizontal) { AccessoryKeys(session: session).padding(.horizontal, Self.inset) }
            .scrollIndicators(.hidden)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.03),
                        .init(color: .black, location: 0.97),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
    }
}

private struct ControlBarButtonStyle: ButtonStyle {
    let size: CGSize

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: size.width, height: size.height)
            .background { Circle().fill(.primary.opacity(configuration.isPressed ? 0.16 : 0)) }
            .contentShape(.rect)
    }
}
/// The key the Mac presses for its own voice app (Voxt, Superwhisper…) while the microphone is on.
struct VoiceKeyMenu: View {
    let session: ClientSession

    var body: some View {
        if session.hostMicrophoneReady == true, let current = session.hostVoiceKey {
            Menu {
                Picker("Key", selection: Binding(
                    get: { current.key },
                    set: { session.setVoiceKey(VoiceKey(key: $0, trigger: current.trigger)) }
                )) {
                    Text("None").tag(VoiceKey.Key?.none)
                    ForEach(VoiceKey.Key.allCases, id: \.self) { key in
                        Label(key.title, systemImage: key.symbol).tag(Optional(key))
                    }
                }
                .pickerStyle(.inline)
                if current.key != nil {
                    Picker("Trigger", selection: Binding(
                        get: { current.trigger },
                        set: { session.setVoiceKey(VoiceKey(key: current.key, trigger: $0)) }
                    )) {
                        Text("Tap to Start and Stop").tag(VoiceKey.Trigger.tap)
                        Text("Hold While Talking").tag(VoiceKey.Trigger.hold)
                    }
                    .pickerStyle(.inline)
                }
            } label: {
                Label("Voice Key", systemImage: "waveform")
                Text(current.key?.title ?? "None")
            }
        }
    }
}

extension VoiceKey.Key {
    var title: String {
        switch self {
        case .fn: "Fn"
        case .rightOption: "Right Option"
        case .leftOption: "Left Option"
        case .rightCommand: "Right Command"
        case .rightControl: "Right Control"
        }
    }

    var symbol: String {
        switch self {
        case .fn: "globe"
        case .rightOption, .leftOption: "option"
        case .rightCommand: "command"
        case .rightControl: "control"
        }
    }
}
#endif
