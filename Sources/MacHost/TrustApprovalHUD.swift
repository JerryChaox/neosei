import AppKit
import Observation
import SwiftUI

/// Floating Yosei-style bottom Liquid Glass HUD pill for one-tap Host approval when an untrusted
/// device requests connection (`[Logo] iPhone  [Deny]  [Trust]`).
@MainActor
final class TrustApprovalHUD {
    @Observable
    final class Model {
        var visible = false
        var clientName = ""
    }

    private let model = Model()
    private var panel: NSPanel?
    private var activeID: ObjectIdentifier?
    private var onTrust: (() -> Void)?
    private var onDeny: (() -> Void)?

    private static let panelSize = CGSize(width: 520, height: 96)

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

        let panel = panel ?? makePanel()
        self.panel = panel
        position(panel)
        panel.orderFrontRegardless()
        withAnimation(.spring(duration: 0.45, bounce: 0.25)) {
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
        withAnimation(.spring(duration: 0.35)) {
            model.visible = false
        }
        let panel = panel
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            if !model.visible { panel?.orderOut(nil) }
        }
    }

    private func approve() {
        let action = onTrust
        hide()
        action?()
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
        panel.contentView = NSHostingView(rootView: TrustApprovalPillView(
            model: model,
            onTrust: { [weak self] in self?.approve() },
            onDeny: { [weak self] in self?.deny() }
        ))
        return panel
    }

    private func position(_ panel: NSPanel) {
        guard let frame = NSScreen.main?.visibleFrame else { return }
        panel.setFrameOrigin(CGPoint(x: frame.midX - Self.panelSize.width / 2, y: frame.minY + 28))
    }
}

private struct TrustApprovalPillView: View {
    let model: TrustApprovalHUD.Model
    let onTrust: () -> Void
    let onDeny: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            if model.visible {
                GlassEffectContainer {
                    HStack(spacing: 12) {
                        Image(nsImage: NSApplication.shared.applicationIconImage)
                            .resizable()
                            .frame(width: 26, height: 26)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        Text(model.clientName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Button("Deny", action: onDeny)
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                        Button("Trust", action: onTrust)
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 12)
                    .padding(.vertical, 8)
                    .fixedSize()
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 8)
        .environment(\.controlActiveState, .key)
    }
}
