import SwiftUI
import CoreGraphics
import ApplicationServices

@main
struct NeoseiHostApp: App {
    @State private var isHosting = true
    @State private var hasScreenPermission = CGPreflightScreenCaptureAccess()
    @State private var hasAccessibilityPermission = AXIsProcessTrusted()

    var body: some Scene {
        MenuBarExtra("Neosei", systemImage: isHosting ? "display.2" : "display") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(isHosting ? Color.green : Color.secondary)
                        .frame(width: 8, height: 8)
                    Text(isHosting ? "Ready" : "Paused")
                        .font(.headline)
                    Spacer()
                    Toggle("", isOn: $isHosting)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                if !hasScreenPermission || !hasAccessibilityPermission {
                    Divider()
                    permissionRow("Screen", granted: hasScreenPermission) {
                        CGRequestScreenCaptureAccess()
                        hasScreenPermission = CGPreflightScreenCaptureAccess()
                    }
                    permissionRow("Control", granted: hasAccessibilityPermission) {
                        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                        hasAccessibilityPermission = AXIsProcessTrustedWithOptions(opts)
                    }
                }

                Divider()

                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut("q")
            }
            .padding(14)
            .frame(width: 220)
        }
        .menuBarExtraStyle(.window)
    }

    @ViewBuilder
    private func permissionRow(_ title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(granted ? .green : .orange)
            Text(title)
            Spacer()
            if !granted {
                Button("Allow", action: action)
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
        }
    }
}
