import Darwin
import ServiceManagement
import SwiftUI
import SharedCore
import TransportKit

struct HostPopover: View {
    let host: HostServer
    let permissions: Permissions
    @Environment(\.openWindow) private var openWindow
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var address = HostAddress.preferred()
    @State private var copied = false
    @State private var codeCopied = false
    @State private var tailnetIPCopied = false
    private let tailscale = EmbeddedTailscale.shared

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
                        let stats = Text("\(host.currentFPS) fps · \(host.currentMbps, format: .number.precision(.fractionLength(1))) Mbps")
                        (host.connectedSince.map { Text($0, style: .timer) + Text(" · ") + stats } ?? stats)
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

            HStack {
                if let address {
                    addressChip(address)
                }
                Spacer()
                if host.connectedClientID != nil {
                    Button("Disconnect", action: host.disconnect)
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
            }

            Divider()

            pairingRow
            if !host.trust.trustedClients.isEmpty {
                DeviceList(host: host)
            }

            Divider()

            permissionRow("Screen", systemImage: "rectangle.dashed", granted: permissions.screen, action: permissions.requestScreen)
            permissionRow("Control", systemImage: "cursorarrow", granted: permissions.accessibility, action: permissions.requestAccessibility)
            permissionRow("Microphone", systemImage: "microphone", granted: host.microphoneReady, title: "Install", action: host.installMicrophone)
            if host.microphoneReady {
                VoiceKeyRow(host: host)
            }

            Divider()

            HStack {
                Toggle(isOn: Binding(
                    get: { tailscale.isEnabled },
                    set: { $0 ? host.startEmbeddedTailscale() : tailscale.stop() }
                )) {
                    HStack(spacing: 4) {
                        Text("Tailscale")
                        InfoButton("About Tailscale", "Neosei reaches this Mac from anywhere without it. Turn it on to also take connections through your [Tailscale](https://tailscale.com) network. With **Auto-Accept**, your devices on **the same Tailscale account** as this Mac connect without a code or your approval, here or through the Tailscale app. Each still shows under Devices.")
                    }
                }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .fixedSize()
                Spacer(minLength: 4)
                Toggle("Auto-Accept", isOn: Binding(
                    get: { host.trust.trustSameTailscaleAccount },
                    set: { host.trust.trustSameTailscaleAccount = $0 }
                ))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.callout)
                    .fixedSize()
            }
            tailscaleStatus

            Toggle("Keep Awake", isOn: Binding(
                get: { host.power.keepAwakeEnabled },
                set: { host.power.keepAwakeEnabled = $0 }
            ))
                .toggleStyle(.switch)
                .controlSize(.mini)

            Toggle("Open at Login", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
                .toggleStyle(.switch)
                .controlSize(.mini)

            updateButton

            Divider()

            HStack {
                Button("Open Neosei") {
                    openWindow(id: "main")
                    NSApplication.shared.activate()
                }
                Spacer()
                if !permissions.allGranted || permissions.needsRelaunch {
                    Button("Setup…") {
                        openWindow(id: OnboardingView.windowID)
                        NSApplication.shared.activate()
                    }
                }
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
            }
        }
        .padding(14)
        .frame(width: 240)
        .onAppear {
            permissions.refresh()
            host.refreshMicrophone()
            launchAtLogin = SMAppService.mainApp.status == .enabled
            address = HostAddress.preferred()
            host.updates.checkIfDue()
        }
    }

    @ViewBuilder
    private var updateButton: some View {
        switch host.updates.state {
        case let .available(version):
            Button("Update v\(version)", action: host.updates.openDownload)
                .buttonStyle(.glass)
                .controlSize(.small)
        case .upToDate:
            Text("Up to Date")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .idle, .checking:
            Button("Check for Updates", action: host.updates.checkForUpdates)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(host.updates.state == .checking)
        }
    }

    @ViewBuilder
    private var tailscaleStatus: some View {
        switch tailscale.state {
        case .stopped:
            EmptyView()
        case .starting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Starting")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        case let .needsLogin(url):
            HStack(spacing: 6) {
                statusDot(.orange)
                Spacer()
                Button("Sign In") { NSWorkspace.shared.open(url) }
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
        case let .running(ip, login):
            HStack(spacing: 6) {
                statusDot(.green)
                Button {
                    copy(ip, flag: $tailnetIPCopied)
                } label: {
                    Text(tailnetIPCopied ? "Copied" : [login, ip].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help("Copy \(ip)")
                Spacer()
                Button("Sign Out") { tailscale.logout() }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
        case let .error(message):
            HStack(spacing: 6) {
                statusDot(.red)
                Text(message)
                    .lineLimit(1)
                    .help(message)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func statusDot(_ color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
    }

    private var pairingRow: some View {
        let code = host.trust.pairingCode
        return HStack(spacing: 8) {
            Image(systemName: codeCopied ? "checkmark" : "key")
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .contentTransition(.symbolEffect(.replace))
            Button {
                copy(code, flag: $codeCopied)
            } label: {
                Text("\(code.prefix(3)) \(code.suffix(3))")
                    .font(.title3.monospacedDigit().bold())
                    .contentTransition(.numericText())
            }
            .buttonStyle(.plain)
            Spacer()
            Button("Rotate", systemImage: "arrow.clockwise") {
                withAnimation { host.trust.rotatePairingCode() }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
    }

    private func copy(_ text: String, flag: Binding<Bool>) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flag.wrappedValue = true
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            flag.wrappedValue = false
        }
    }

    private func addressChip(_ address: String) -> some View {
        Button {
            copy(address, flag: $copied)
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
        .fixedSize()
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

    private func permissionRow(_ title: String, systemImage: String, granted: Bool, title buttonTitle: String = "Allow", action: @escaping () -> Void) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Button(buttonTitle, action: action)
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

/// Every device that may control this Mac, most recent first, with when it last connected and how it was let in.
private struct DeviceList: View {
    let host: HostServer
    @State private var showsAll = false

    private static let shownByDefault = 3

    var body: some View {
        let clients = host.trust.trustedClients.sorted { rank($0) > rank($1) }
        VStack(alignment: .leading, spacing: 6) {
            Text("Devices")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(showsAll ? clients : Array(clients.prefix(Self.shownByDefault))) { client in
                DeviceRow(client: client, isConnected: client.id == host.connectedClientID) {
                    host.revoke(clientID: client.id)
                }
            }
            if clients.count > Self.shownByDefault {
                Button(showsAll ? "Show Less" : "Show All (\(clients.count))") { showsAll.toggle() }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
        }
    }

    private func rank(_ client: TrustedClient) -> Date {
        client.id == host.connectedClientID ? .distantFuture : client.lastConnectedAt ?? client.pairedAt
    }
}

private struct DeviceRow: View {
    let client: TrustedClient
    let isConnected: Bool
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(isConnected ? .green : .secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(client.name)
                    .lineLimit(1)
                detail
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("Remove", systemImage: "xmark.circle.fill", action: remove)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Remove \(client.name)")
                .opacity(hovering ? 1 : 0)
                .accessibilityLabel("Remove \(client.name)")
        }
        .font(.caption)
        .contentShape(.rect)
        .onHover { hovering = $0 }
    }

    private var symbol: String {
        switch client.platform {
        case .iPhone: "iphone"
        case .iPad: "ipad"
        case .mac: "laptopcomputer"
        case nil: "display"
        }
    }

    private var detail: Text {
        let when = isConnected
            ? Text("Connected")
            : Text(client.lastConnectedAt ?? client.pairedAt, format: .relative(presentation: .named))
        guard let grant = grantName else { return when }
        return when + Text(" · ") + Text(grant)
    }

    private var grantName: LocalizedStringKey? {
        switch client.grant {
        case .appleID: "Apple ID"
        case .pairingCode: "Code"
        case .tailscale: "Tailscale"
        case .approvedOnMac: "Approved"
        case nil: nil
        }
    }
}
