import SwiftUI

@main
struct NeoseiHostApp: App {
    @State private var host: HostServer
    @State private var permissions = Permissions()

    init() {
        let host = HostServer()
        host.setHosting(true)
        _host = State(initialValue: host)
    }

    var body: some Scene {
        MenuBarExtra("Neosei", systemImage: host.isStreaming ? "display.2" : "display") {
            HostPopover(host: host, permissions: permissions)
        }
        .menuBarExtraStyle(.window)

        Window("Neosei Setup", id: OnboardingView.windowID) {
            OnboardingView(permissions: permissions)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(permissions.allGranted ? .suppressed : .presented)
    }
}

private struct HostPopover: View {
    let host: HostServer
    let permissions: Permissions
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusText)
                        .font(.headline)
                        .lineLimit(1)
                    if host.isStreaming {
                        Text("\(host.currentFPS) fps · \(host.currentMbps, format: .number.precision(.fractionLength(1))) Mbps")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Toggle("Hosting", isOn: Binding(get: { host.isHosting }, set: { host.setHosting($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Divider()

            permissionRow("Screen", systemImage: "rectangle.dashed", granted: permissions.screen, action: permissions.requestScreen)
            permissionRow("Control", systemImage: "cursorarrow", granted: permissions.accessibility, action: permissions.requestAccessibility)

            Divider()

            HStack {
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
                Spacer()
                if !permissions.allGranted || permissions.needsRelaunch {
                    Button("Setup…") {
                        openWindow(id: OnboardingView.windowID)
                        NSApplication.shared.activate()
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 240)
        .onAppear { permissions.refresh() }
    }

    private var statusText: String {
        guard host.isHosting else { return "Paused" }
        return host.connectedClientName ?? "Ready"
    }

    private var statusColor: Color {
        guard host.isHosting else { return .secondary }
        return host.connectedClientName == nil ? .orange : .green
    }

    private func permissionRow(_ title: String, systemImage: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Button("Allow", action: action)
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
        }
    }
}
