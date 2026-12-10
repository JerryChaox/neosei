import SharedCore
import SwiftUI

struct StreamView: View {
    let mac: MacEntry
    let onExit: () -> Void

    @State private var session: ClientSession
    @State private var mode: PointerMode = .touch
    @State private var keyboardActive = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale

    init(mac: MacEntry, onExit: @escaping () -> Void) {
        self.mac = mac
        self.onExit = onExit
        _session = State(initialValue: ClientSession(target: mac.target))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                VideoDecoderView(decoder: session.decoder) { session.updateViewport($0) }
                #if os(iOS)
                InputSurface(session: session, mode: mode, softKeyboard: keyboardActive)
                #else
                InputSurface(session: session)
                #endif
            }
            .onAppear {
                if geo.size.width > 0, geo.size.height > 0 {
                    session.updateViewport(ViewportMetrics(pointSize: geo.size, scale: displayScale, maximumFramesPerSecond: 60))
                }
            }
            .onChange(of: geo.size) { _, newSize in
                if newSize.width > 0, newSize.height > 0 {
                    session.updateViewport(ViewportMetrics(pointSize: newSize, scale: displayScale, maximumFramesPerSecond: 60))
                }
            }
        }
        .ignoresSafeArea(edges: Self.fullBleedEdges)
        .background(.black)
        .overlay { status }
        .overlay {
            StreamChrome(session: session, mode: $mode, keyboardActive: $keyboardActive, onDisconnect: exit)
        }
        #if os(iOS)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        #else
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        #endif
        .task { session.connect() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { session.resumeFromBackground() }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch session.connectionState {
        case .idle, .connecting:
            ProgressView()
                .controlSize(.large)
                .tint(.white)
        case .failed, .closed:
            HStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                Button("Retry", systemImage: "arrow.clockwise") { session.connect() }
                Button("Close", systemImage: "xmark", action: exit)
            }
            .labelStyle(.iconOnly)
            .font(.title3)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .glassEffect(.regular.interactive(), in: .capsule)
            .help(failureReason ?? "")
        case .streaming:
            EmptyView()
        }
    }

    private var failureReason: String? {
        if case let .failed(reason) = session.connectionState { return reason }
        return nil
    }

    private func exit() {
        session.disconnect()
        onExit()
    }

    /// iPhone keeps the remote desktop inside the safe area so the menu bar sits below the
    /// Dynamic Island and the Dock above the Home Indicator; iPad and Mac go edge to edge.
    private static var fullBleedEdges: Edge.Set {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone ? [] : .all
        #else
        .all
        #endif
    }
}

// MARK: - Floating Liquid Glass chrome

private enum ChromeDock: Equatable {
    case top
    case leading
    case trailing
    case floating(CGSize)

    var isSide: Bool { self == .leading || self == .trailing }

    var alignment: Alignment {
        switch self {
        case .top: .top
        case .leading: .leading
        case .trailing: .trailing
        case .floating: .center
        }
    }
}

private struct StreamChrome: View {
    let session: ClientSession
    @Binding var mode: PointerMode
    @Binding var keyboardActive: Bool
    let onDisconnect: () -> Void

    @State private var expanded = false
    @State private var dock: ChromeDock = .top
    @State private var drag: CGSize = .zero
    @Namespace private var glass

    private static let edgeInset: CGFloat = 8
    private static let snapDistance: CGFloat = 90

    var body: some View {
        GeometryReader { geo in
            GlassEffectContainer(spacing: 10) {
                (stack(spacing: 10)) {
                    if expanded {
                        controlBar
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .glassEffectID("chrome", in: glass)
                        #if os(iOS)
                        if keyboardActive {
                            modifierRow
                                .glassEffect(.regular.interactive(), in: .capsule)
                                .glassEffectID("modifiers", in: glass)
                        }
                        #endif
                    } else {
                        handle(in: geo.size)
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .glassEffectID("chrome", in: glass)
                    }
                }
            }
            .padding(Self.edgeInset)
            .offset(floatingOffset)
            .offset(drag)
            .frame(width: geo.size.width, height: geo.size.height, alignment: dock.alignment)
        }
    }

    private var floatingOffset: CGSize {
        if case let .floating(offset) = dock { return offset }
        return .zero
    }

    private func stack(spacing: CGFloat) -> AnyLayout {
        dock.isSide ? AnyLayout(VStackLayout(spacing: spacing)) : AnyLayout(HStackLayout(spacing: spacing))
    }

    private func toggleExpanded() {
        withAnimation(.spring(duration: 0.35, bounce: 0.2)) { expanded.toggle() }
    }

    // MARK: Handle

    private func handle(in container: CGSize) -> some View {
        Image(systemName: "ellipsis")
            .font(.body.weight(.semibold))
            .rotationEffect(dock.isSide ? .degrees(90) : .zero)
            .frame(width: dock.isSide ? 28 : 52, height: dock.isSide ? 52 : 28)
            .contentShape(.capsule)
            .onTapGesture(perform: toggleExpanded)
            .gesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .global)
                    .onChanged { drag = $0.translation }
                    .onEnded { value in
                        withAnimation(.spring(duration: 0.35, bounce: 0.2)) {
                            dock = snappedDock(after: value.translation, in: container)
                            drag = .zero
                        }
                    }
            )
            .accessibilityLabel("Controls")
            .accessibilityAddTraits(.isButton)
    }

    /// Docks to the nearest edge when released close to it, otherwise floats where dropped.
    private func snappedDock(after translation: CGSize, in container: CGSize) -> ChromeDock {
        let w = container.width, h = container.height
        let base: CGPoint = switch dock {
        case .top: CGPoint(x: w / 2, y: 30)
        case .leading: CGPoint(x: 30, y: h / 2)
        case .trailing: CGPoint(x: w - 30, y: h / 2)
        case let .floating(o): CGPoint(x: w / 2 + o.width, y: h / 2 + o.height)
        }
        let p = CGPoint(x: base.x + translation.width, y: base.y + translation.height)
        if p.y < Self.snapDistance { return .top }
        if p.x < Self.snapDistance { return .leading }
        if p.x > w - Self.snapDistance { return .trailing }
        let clampedY = min(p.y, h - Self.snapDistance)
        return .floating(CGSize(width: p.x - w / 2, height: clampedY - h / 2))
    }

    // MARK: Expanded bar

    private var controlBar: some View {
        (stack(spacing: 18)) {
            Button("Controls", systemImage: "ellipsis", action: toggleExpanded)
                .rotationEffect(dock.isSide ? .degrees(90) : .zero)
            #if os(iOS)
            Button(
                mode == .touch ? "Touch" : "Trackpad",
                systemImage: mode == .touch ? "hand.tap" : "rectangle.and.hand.point.up.left"
            ) {
                mode = mode == .touch ? .trackpad : .touch
            }
            .foregroundStyle(mode == .trackpad ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            Button("Keyboard", systemImage: keyboardActive ? "keyboard.chevron.compact.down" : "keyboard") {
                withAnimation(.spring(duration: 0.3)) { keyboardActive.toggle() }
            }
            #endif
            Button(
                session.isMuted ? "Unmute" : "Mute",
                systemImage: session.isMuted ? "speaker.slash" : "speaker.wave.2"
            ) {
                session.isMuted.toggle()
            }
            .contentTransition(.symbolEffect(.replace))
            Button("Refresh", systemImage: "arrow.triangle.2.circlepath") { session.requestIDR() }
            telemetry
            Button("Disconnect", systemImage: "xmark", action: onDisconnect)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .font(.body.weight(.medium))
        .padding(.horizontal, dock.isSide ? 10 : 18)
        .padding(.vertical, dock.isSide ? 18 : 10)
    }

    private var telemetry: some View {
        let rtt = session.rttMs.map { "\($0)ms" } ?? "–"
        return Group {
            if dock.isSide {
                VStack(spacing: 0) {
                    Text("\(session.fps)fps")
                    Text(rtt)
                }
            } else {
                Text("\(session.fps)fps · \(rtt)")
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .fixedSize()
    }

    #if os(iOS)
    private var modifierRow: some View {
        (stack(spacing: 16)) {
            modifierToggle(.command, "command")
            modifierToggle(.option, "option")
            modifierToggle(.control, "control")
            modifierToggle(.shift, "shift")
            Button("Escape", systemImage: "escape") { session.sendKey(MacKeyCode.escape) }
            Button("Tab", systemImage: "arrow.right.to.line") { session.sendKey(MacKeyCode.tab) }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .font(.body.weight(.medium))
        .padding(.horizontal, dock.isSide ? 10 : 18)
        .padding(.vertical, dock.isSide ? 18 : 10)
    }

    private func modifierToggle(_ modifier: KeyModifiers, _ symbol: String) -> some View {
        let latched = session.latchedModifiers.contains(modifier)
        return Button(symbol.capitalized, systemImage: symbol) {
            if latched {
                session.latchedModifiers.remove(modifier)
            } else {
                session.latchedModifiers.insert(modifier)
            }
        }
        .foregroundStyle(latched ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
    }
    #endif
}
