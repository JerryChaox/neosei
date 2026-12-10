import ApplicationServices
import CoreGraphics
import SwiftUI

@main
struct NeoseiHostApp: App {
    @State private var host: HostServer

    init() {
        let host = HostServer()
        host.setHosting(true)
        _host = State(initialValue: host)
    }

    var body: some Scene {
        MenuBarExtra("Neosei", systemImage: host.isStreaming ? "display.2" : "display") {
            HostPopover(host: host)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct HostPopover: View {
    let host: HostServer
    @State private var hasScreenPermission = CGPreflightScreenCaptureAccess()
    @State private var hasAccessibilityPermission = AXIsProcessTrusted()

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

            permissionRow("Screen", systemImage: "rectangle.dashed", granted: hasScreenPermission) {
                CGRequestScreenCaptureAccess()
                hasScreenPermission = CGPreflightScreenCaptureAccess()
            }
            permissionRow("Control", systemImage: "cursorarrow", granted: hasAccessibilityPermission) {
                let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                hasAccessibilityPermission = AXIsProcessTrustedWithOptions(options)
            }

            Divider()

            Button("Quit") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
        .padding(14)
        .frame(width: 240)
        .onAppear {
            hasScreenPermission = CGPreflightScreenCaptureAccess()
            hasAccessibilityPermission = AXIsProcessTrusted()
        }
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
