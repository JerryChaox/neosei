import AppKit
import Observation
import SwiftUI

/// Floating centered Liquid Glass approval card (positioned comfortably above the Dock)
/// with an interactive Slide-to-Trust capsule when an untrusted device requests access.
@MainActor
final class TrustApprovalHUD {
    @Observable
    final class Model {
        var visible = false
        var clientName = ""
        var approved = false
        var generation = 0
    }

    private let model = Model()
    private var panel: NSPanel?
    private var activeID: ObjectIdentifier?
    private var onTrust: (() -> Void)?
    private var onDeny: (() -> Void)?

    private static let panelSize = CGSize(width: 420, height: 240)

    func show(
        id: ObjectIdentifier,
        clientName: String,
        onTrust: @escaping () -> Void,
        onDeny: @escaping () -> Void
    ) {
        if let previous = activeID, previous != id {
            self.onDeny?()
        }
        activeID = id
        self.onTrust = onTrust
        self.onDeny = onDeny
        model.clientName = clientName
        model.approved = false
        model.generation &+= 1

        let panel = panel ?? makePanel()
        self.panel = panel
        position(panel)
        panel.orderFrontRegardless()
        NSSound(named: "Tink")?.play()
        withAnimation(.spring(duration: 0.45, bounce: 0.22)) {
            model.visible = true
        }
    }

    func dismiss(ifMatching id: ObjectIdentifier) {
        guard activeID == id else { return }
        hide()
    }

    func hide() {
        activeID = nil
        onTrust = nil
        onDeny = nil
        withAnimation(.spring(duration: 0.32)) {
            model.visible = false
        }
        let panel = panel
        Task {
            try? await Task.sleep(for: .milliseconds(380))
            if !model.visible { panel?.orderOut(nil) }
        }
    }

    private func approve() {
        guard !model.approved else { return }
        let action = onTrust
        activeID = nil
        onTrust = nil
        onDeny = nil
        NSSound(named: "Glass")?.play()
        withAnimation(.spring(duration: 0.3)) {
            model.approved = true
        }
        action?()
        let generation = model.generation
        Task {
            try? await Task.sleep(for: .milliseconds(650))
            // Another device may have asked meanwhile; that request owns the card now.
            guard model.generation == generation else { return }
            self.hide()
        }
    }

    private func deny() {
        let action = onDeny
        hide()
        action?()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = NSHostingView(rootView: TrustApprovalCardView(
            model: model,
            onTrust: { [weak self] in self?.approve() },
            onDeny: { [weak self] in self?.deny() }
        ))
        return panel
    }

    /// Centered horizontally and lifted ~22% up from the bottom of the active screen (clearly above the Dock).
    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let x = frame.midX - Self.panelSize.width / 2
        let y = frame.minY + max(140, frame.height * 0.20)
        panel.setFrameOrigin(CGPoint(x: x, y: y))
    }
}

private struct TrustApprovalCardView: View {
    let model: TrustApprovalHUD.Model
    let onTrust: () -> Void
    let onDeny: () -> Void

    private var deviceSymbol: String {
        let lower = model.clientName.lowercased()
        if lower.contains("iphone") { return "iphone" }
        if lower.contains("ipad") { return "ipad" }
        if lower.contains("macbook") { return "laptopcomputer" }
        return "display"
    }

    var body: some View {
        ZStack {
            if model.visible {
                VStack(spacing: 18) {
                    HStack(spacing: 12) {
                        Image(nsImage: NSApplication.shared.applicationIconImage)
                            .resizable()
                            .frame(width: 40, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Label(model.clientName, systemImage: deviceSymbol)
                                .font(.headline)
                                .lineLimit(1)
                            Text(model.approved ? "Trusted" : "Neosei")
                                .font(.caption)
                                .foregroundStyle(model.approved ? .green : .secondary)
                        }
                        Spacer(minLength: 8)
                        if !model.approved {
                            Button("Deny", systemImage: "xmark", action: onDeny)
                                .labelStyle(.iconOnly)
                                .buttonStyle(.plain)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .background(.primary.opacity(0.08), in: .circle)
                                .contentShape(.circle)
                        }
                    }

                    SlideToTrustControl(approved: model.approved, onComplete: onTrust)
                        .id(model.generation)
                }
                .padding(22)
                .frame(width: 344)
                .glassEffect(.regular, in: .rect(cornerRadius: 28, style: .continuous))
                .shadow(color: .black.opacity(0.28), radius: 28, y: 14)
                .transition(.scale(scale: 0.92).combined(with: .move(edge: .bottom)).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.controlActiveState, .key)
    }
}

private struct SlideToTrustControl: View {
    let approved: Bool
    let onComplete: () -> Void

    @State private var dragX: CGFloat = 0
    @State private var isDragging = false

    private let trackHeight: CGFloat = 52
    private let inset: CGFloat = 4
    private var knobSize: CGFloat { trackHeight - inset * 2 }

    var body: some View {
        GeometryReader { geo in
            let maxDrag = max(1, geo.size.width - knobSize - inset * 2)
            let progress = approved ? 1.0 : min(max(dragX / maxDrag, 0), 1)
            let offset = approved ? maxDrag : min(max(dragX, 0), maxDrag)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.primary.opacity(0.09))

                Capsule()
                    .fill(Color.green.opacity(approved ? 0.34 : 0.22 * progress))
                    .frame(width: max(trackHeight, offset + knobSize + inset * 2))

                HStack(spacing: 6) {
                    Text(approved ? "Trusted" : "Slide to Trust")
                        .font(.subheadline.weight(.semibold))
                    if !approved {
                        Image(systemName: "chevron.right.2")
                            .font(.caption.weight(.semibold))
                    }
                }
                .foregroundStyle(approved ? Color.green : Color.primary.opacity(max(0, 0.72 - progress * 1.35)))
                .frame(maxWidth: .infinity)
                .padding(.leading, approved ? 0 : 20)

                ZStack {
                    Circle()
                        .fill(approved ? Color.green : Color.white.opacity(0.92))
                        .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                    Image(systemName: approved ? "checkmark" : (progress > 0.7 ? "lock.open.fill" : "lock.fill"))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(approved ? Color.white : Color.black.opacity(0.85))
                        .contentTransition(.symbolEffect(.replace))
                }
                .frame(width: knobSize, height: knobSize)
                .scaleEffect(isDragging ? 1.04 : 1.0)
                .offset(x: inset + offset)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard !approved else { return }
                            isDragging = true
                            dragX = min(max(value.translation.width, 0), maxDrag)
                        }
                        .onEnded { value in
                            guard !approved else { return }
                            isDragging = false
                            let finalX = min(max(value.translation.width, 0), maxDrag)
                            if finalX >= maxDrag * 0.80 {
                                withAnimation(.spring(duration: 0.25)) {
                                    dragX = maxDrag
                                }
                                onComplete()
                            } else {
                                withAnimation(.spring(duration: 0.35, bounce: 0.2)) {
                                    dragX = 0
                                }
                            }
                        }
                )
            }
            .frame(height: trackHeight)
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
        }
        .frame(height: trackHeight)
    }
}
