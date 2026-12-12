#if os(iOS)
import SharedCore
import SwiftUI

/// Collapsible glass key row for the stream: sticky modifiers, the keys a phone keyboard lacks,
/// and the keyboard / pointer-mode toggles. Collapses to a small pill.
struct KeyboardAccessoryBar: View {
    let session: ClientSession
    @Binding var mode: PointerMode
    @Binding var keyboardActive: Bool
    @Binding var expanded: Bool

    @Namespace private var glass

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            if expanded {
                bar
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID("accessory", in: glass)
            } else {
                Image(systemName: "chevron.compact.up")
                    .font(.body.weight(.semibold))
                    .frame(width: 52, height: 28)
                    .contentShape(.capsule)
                    .onTapGesture(perform: toggleExpanded)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID("accessory", in: glass)
                    .accessibilityLabel("Keys")
                    .accessibilityAddTraits(.isButton)
            }
        }
    }

    private func toggleExpanded() {
        withAnimation(.spring(duration: 0.35, bounce: 0.2)) { expanded.toggle() }
    }

    private var bar: some View {
        HStack(spacing: 2) {
            Button("Hide", systemImage: "chevron.compact.down", action: toggleExpanded)
            // Hugs the keys when they fit (landscape, iPad); scrolls them on a narrow iPhone.
            ViewThatFits(in: .horizontal) {
                AccessoryKeys(session: session)
                ScrollingAccessoryKeys(session: session)
            }
            KeyboardToggle(isActive: $keyboardActive)
            Button(
                mode == .touch ? "Touch" : "Trackpad",
                systemImage: mode == .touch ? "hand.point.up.left" : "rectangle.and.hand.point.up.left"
            ) {
                mode = mode == .touch ? .trackpad : .touch
            }
            .foregroundStyle(mode == .trackpad ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            .contentTransition(.symbolEffect(.replace))
        }
        .labelStyle(.iconOnly)
        .buttonStyle(AccessoryKeyStyle(size: 36))
        .font(.body.weight(.medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }
}

/// iPhone Portrait Split's one bar, docked between the Mac screen and the trackpad: session
/// controls pinned left, keys scrolling in the middle, keyboard and menus pinned right.
struct PortraitSplitBar: View {
    let session: ClientSession
    @Binding var mode: PointerMode
    @Binding var keyboardActive: Bool
    let isZoomed: Bool
    let onResetZoom: () -> Void
    let onRotateToLandscape: () -> Void
    let onDisconnect: () -> Void

    private static let buttonSize: CGFloat = 34

    var body: some View {
        HStack(spacing: 2) {
            Button("Disconnect", systemImage: "xmark", action: onDisconnect)
            Button("Landscape", systemImage: "rectangle.portrait.rotate", action: onRotateToLandscape)
            divider
            ScrollingAccessoryKeys(session: session)
            divider
            KeyboardToggle(isActive: $keyboardActive)
            menu("Power", systemImage: "power") { PowerMenuItems(session: session) }
            menu("More", systemImage: "ellipsis") { moreItems }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(AccessoryKeyStyle(size: Self.buttonSize))
        .font(.body.weight(.medium))
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var divider: some View {
        Rectangle()
            .fill(.white.opacity(0.14))
            .frame(width: 1, height: 18)
    }

    @ViewBuilder
    private var moreItems: some View {
        Button(
            session.isMuted ? "Unmute" : "Mute",
            systemImage: session.isMuted ? "speaker.wave.2" : "speaker.slash"
        ) {
            session.isMuted.toggle()
        }
        Button("Display Scale (\(displayScale)×)", systemImage: "textformat.size", action: session.cycleDisplayScale)
        Picker("Top Screen", selection: $mode) {
            Label("Touch", systemImage: "hand.point.up.left").tag(PointerMode.touch)
            Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(PointerMode.trackpad)
        }
        .pickerStyle(.inline)
        if isZoomed {
            Button("Reset Zoom", systemImage: "arrow.down.right.and.arrow.up.left", action: onResetZoom)
        }
        Button("Refresh Stream", systemImage: "arrow.triangle.2.circlepath") { session.requestIDR() }
    }

    private var displayScale: String {
        session.displayScaleFactor.formatted(.number.precision(.fractionLength(0...2)))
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

/// Sticky modifiers and the keys a phone keyboard lacks.
private struct AccessoryKeys: View {
    let session: ClientSession

    var body: some View {
        HStack(spacing: 2) {
            modifier(.command, "command")
            modifier(.option, "option")
            modifier(.control, "control")
            modifier(.shift, "shift")
            key("Escape", "escape", MacKeyCode.escape)
            key("Tab", "arrow.right.to.line", MacKeyCode.tab)
            key("Return", "return", MacKeyCode.returnKey)
            key("Left", "arrow.left", MacKeyCode.leftArrow)
            key("Up", "arrow.up", MacKeyCode.upArrow)
            key("Down", "arrow.down", MacKeyCode.downArrow)
            key("Right", "arrow.right", MacKeyCode.rightArrow)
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

    var body: some View {
        ScrollView(.horizontal) { AccessoryKeys(session: session).padding(.horizontal, 4) }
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

private struct KeyboardToggle: View {
    @Binding var isActive: Bool

    var body: some View {
        Button("Keyboard", systemImage: isActive ? "keyboard.chevron.compact.down" : "keyboard") {
            withAnimation(.spring(duration: 0.3)) { isActive.toggle() }
        }
        .foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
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
