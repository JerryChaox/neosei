import Darwin
import ServiceManagement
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
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var address = HostAddress.preferred()
    @State private var copied = false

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

            if let address {
                addressChip(address)
            }

            Divider()

            permissionRow("Screen", systemImage: "rectangle.dashed", granted: permissions.screen, action: permissions.requestScreen)
            permissionRow("Control", systemImage: "cursorarrow", granted: permissions.accessibility, action: permissions.requestAccessibility)

            Toggle("Launch at Login", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
                .toggleStyle(.switch)
                .controlSize(.mini)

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
        .onAppear {
            permissions.refresh()
            launchAtLogin = SMAppService.mainApp.status == .enabled
            address = HostAddress.preferred()
        }
    }

    private func addressChip(_ address: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(address, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.2))
                copied = false
            }
        } label: {
            Label(address, systemImage: copied ? "checkmark" : "doc.on.doc")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary, in: .capsule)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            hostLog.error("Launch at Login update failed: \(error.localizedDescription, privacy: .public)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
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

/// The address clients dial: Tailscale (100.64.0.0/10) first, else a LAN IPv4.
private enum HostAddress {
    static func preferred() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return nil }
        defer { freeifaddrs(head) }

        var lan: String?
        for entry in sequence(first: head, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0
            else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let text = "\(ip >> 24).\(ip >> 16 & 0xFF).\(ip >> 8 & 0xFF).\(ip & 0xFF)"
            if ip & 0xFFC0_0000 == 0x6440_0000 { return text }
            if lan == nil, ip >> 16 != 0xA9FE { lan = text }
        }
        return lan
    }
}
