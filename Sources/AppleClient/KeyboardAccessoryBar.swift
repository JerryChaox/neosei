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
            // Hugs the keys when they fit (landscape, iPad); scrolls them on a narrow portrait iPhone.
            ViewThatFits(in: .horizontal) {
                keys
                ScrollView(.horizontal) { keys.padding(.horizontal, 4) }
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
            Button("Keyboard", systemImage: keyboardActive ? "keyboard.chevron.compact.down" : "keyboard") {
                withAnimation(.spring(duration: 0.3)) { keyboardActive.toggle() }
            }
            .foregroundStyle(keyboardActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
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
        .buttonStyle(AccessoryKeyStyle())
        .font(.body.weight(.medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var keys: some View {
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

private struct AccessoryKeyStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 36, height: 36)
            .background(.primary.opacity(configuration.isPressed ? 0.16 : 0), in: .circle)
            .contentShape(.circle)
    }
}
#endif
