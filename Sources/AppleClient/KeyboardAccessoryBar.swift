#if os(iOS)
import SharedCore
import SwiftUI

/// Glass key row riding the landscape keyboard: sticky modifiers and the keys a phone keyboard lacks.
/// Its keyboard button, the one Portrait Split shows, dismisses the keyboard and the row with it.
struct KeyboardAccessoryBar: View {
    let session: ClientSession
    @Binding var keyboardActive: Bool

    var body: some View {
        HStack(spacing: 2) {
            ViewThatFits(in: .horizontal) {
                AccessoryKeys(session: session)
                ScrollingAccessoryKeys(session: session)
            }
            Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") {
                withAnimation(.spring(duration: 0.3)) { keyboardActive = false }
            }
            .foregroundStyle(.tint)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(AccessoryKeyStyle(size: 36))
        .font(.body.weight(.medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

/// iPhone Portrait Split's one bar, docked between the Mac screen and the trackpad. With the room of an
/// unfolded screen everything is out; otherwise the keys scroll between the pinned ends, and what is used least
/// moves into the menu.
struct PortraitSplitBar: View {
    let session: ClientSession
    @Binding var mode: PointerMode
    @Binding var keyboardActive: Bool
    let isZoomed: Bool
    let onResetZoom: () -> Void
    /// Nil where the screen rotates freely.
    let onRotateToLandscape: (() -> Void)?
    let onDisconnect: () -> Void

    private static let buttonSize: CGFloat = 34

    var body: some View {
        ViewThatFits(in: .horizontal) {
            content(roomy: true)
            content(roomy: false)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(AccessoryKeyStyle(size: Self.buttonSize))
        .font(.body.weight(.medium))
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private func content(roomy: Bool) -> some View {
        HStack(spacing: 2) {
            Button("Disconnect", systemImage: "xmark", action: onDisconnect)
            if let onRotateToLandscape {
                Button("Landscape", systemImage: "rectangle.portrait.rotate", action: onRotateToLandscape)
            }
            divider
            if roomy {
                AccessoryKeys(session: session, includesReturn: !keyboardActive)
                Spacer(minLength: 0)
            } else {
                ScrollingAccessoryKeys(session: session, includesReturn: !keyboardActive)
            }
            divider
            if roomy {
                Button(
                    mode == .touch ? "Touch" : "Trackpad",
                    systemImage: mode == .touch ? "hand.point.up.left" : "rectangle.and.hand.point.up.left"
                ) {
                    mode = mode == .touch ? .trackpad : .touch
                }
                .foregroundStyle(mode == .trackpad ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            }
            MicrophoneButton(session: session, size: Self.buttonSize)
            Button("Keyboard", systemImage: keyboardActive ? "keyboard.chevron.compact.down" : "keyboard") {
                withAnimation(.spring(duration: 0.3)) { keyboardActive.toggle() }
            }
            .foregroundStyle(keyboardActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            if roomy { menu("Power", systemImage: "power") { PowerMenuItems(session: session) } }
            menu("More", systemImage: "ellipsis") { moreItems(roomy: roomy) }
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(.white.opacity(0.14))
            .frame(width: 1, height: 18)
    }

    @ViewBuilder
    private func moreItems(roomy: Bool) -> some View {
        Button(
            session.isMuted ? "Unmute" : "Mute",
            systemImage: session.isMuted ? "speaker.wave.2" : "speaker.slash"
        ) {
            session.isMuted.toggle()
        }
        DisplayScalePicker(session: session)
        if !roomy {
            Picker("Top Screen", selection: $mode) {
                Label("Touch", systemImage: "hand.point.up.left").tag(PointerMode.touch)
                Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(PointerMode.trackpad)
            }
            .pickerStyle(.inline)
        }
        if isZoomed {
            Button("Reset Zoom", systemImage: "arrow.down.right.and.arrow.up.left", action: onResetZoom)
        }
        Button("Refresh Stream", systemImage: "arrow.triangle.2.circlepath") { session.requestIDR() }
        if !roomy { Menu("Power", systemImage: "power") { PowerMenuItems(session: session) } }
    }

    private func menu(
        _ title: String,
        systemImage: String,
        @ViewBuilder items: () -> some View
    ) -> some View {
        Menu(content: items) {
            Image(systemName: systemImage)
                .frame(width: Self.buttonSize, height: Self.buttonSize)
                .contentShape(.circle)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(title)
    }
}

/// Sticky modifiers and the keys a phone keyboard lacks. The arrows take the modifiers' place on demand,
/// where a latched modifier still applies to them.
private struct AccessoryKeys: View {
    let session: ClientSession
    /// For where the software keyboard, and its own Return, is down.
    var includesReturn = false

    @State private var showsArrows = false

    var body: some View {
        HStack(spacing: 2) {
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
            if includesReturn { key("Return", "return", MacKeyCode.returnKey) }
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
    let session: ClientSession
    var includesReturn = false

    var body: some View {
        ScrollView(.horizontal) { AccessoryKeys(session: session, includesReturn: includesReturn).padding(.horizontal, 4) }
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

private struct AccessoryKeyStyle: ButtonStyle {
    let size: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: size, height: size)
            .background(.primary.opacity(configuration.isPressed ? 0.16 : 0), in: .circle)
            .contentShape(.circle)
    }
}
#endif
