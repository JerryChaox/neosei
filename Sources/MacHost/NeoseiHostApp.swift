import Darwin
import ServiceManagement
import SwiftUI
import SharedCore
import TransportKit

struct HostPopover: View {
    let host: HostServer
    let permissions: Permissions
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HostSettings(host: host, permissions: permissions)

            Divider()

            HStack {
                Button("Open Neosei") {
                    openWindow(id: "main")
                    NSApplication.shared.activate()
                }
                Spacer()
                UpdateButton(updates: host.updates)
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
            }
        }
        .padding(14)
        .frame(width: 240)
    }
}

/// This Mac as a host, shared by the menu bar popover and the main window's side panel.
struct HostSettings: View {
    let host: HostServer
    let permissions: Permissions
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var relayEnabled = IrohTunnel.isEnabled
    @State private var address = HostAddress.displayPreferred()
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

            if host.connectedClientID != nil {
                Button("Disconnect", action: host.disconnect)
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }

            if permissions.needsAttention {
                Divider()
                if !permissions.screen {
                    attentionRow("Screen", systemImage: "rectangle.dashed", button: "Allow", action: permissions.requestScreen)
                }
                if !permissions.accessibility {
                    attentionRow("Control", systemImage: "cursorarrow", button: "Allow", action: permissions.requestAccessibility)
                }
                if permissions.allGranted, permissions.needsRelaunch {
                    attentionRow("Screen", systemImage: "rectangle.dashed", button: "Relaunch", action: permissions.relaunch)
                }
            }

            Divider()

            pairingRow
            if !host.trust.trustedClients.isEmpty {
                DeviceList(host: host)
                    .padding(.top, 4)
            }

            Divider()

            if host.microphoneReady {
                VoiceKeyRow(host: host)
            } else {
                HStack {
                    Label("Voice Input", systemImage: "microphone")
                    Spacer()
                    Button("Install", action: host.installMicrophone)
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
            }

            Divider()

            switchRow(Binding(
                get: { tailscale.isEnabled },
                set: { $0 ? host.startEmbeddedTailscale() : tailscale.stop() }
            )) {
                HStack(spacing: 4) {
                    Text("Tailscale")
                    InfoButton("About Tailscale", "Neosei reaches this Mac from anywhere without it. Turn it on to also take connections through your [Tailscale](https://tailscale.com) network. With **Auto-Detect**, your devices on **the same Tailscale account** as this Mac connect without a code or your approval, here or through the Tailscale app. Each still shows under Devices.")
                }
            }
            if tailscale.isEnabled {
                tailscaleStatus
                switchRow(Binding(
                    get: { host.trust.trustSameTailscaleAccount },
                    set: { host.trust.trustSameTailscaleAccount = $0 }
                )) { Text("Auto-Detect") }
            }
            switchRow(Binding(
                get: { relayEnabled },
                set: { enabled in
                    relayEnabled = enabled
                    IrohTunnel.shared.setEnabled(enabled)
                }
            )) {
                HStack(spacing: 4) {
                    Text("Relay")
                    InfoButton("About Relay", "Lets your devices reach this Mac from any network, moving to a direct path when they can. Turn it off to allow only LAN or Tailscale.")
                }
            }

            Divider()

            if host.curtain.hasPhysicalDisplay {
                switchRow(Binding(
                    get: { host.curtain.isEnabled },
                    set: { host.setCurtainMode($0) }
                )) {
                    HStack(spacing: 4) {
                        Text("Curtain Mode")
                        InfoButton("About Curtain Mode", "Blacks out this Mac's display while streaming. Press **⌃⌥⌘C** or **Esc** five times on this Mac to lift it.")
                    }
                }
            }
            switchRow(Binding(
                get: { host.power.keepAwakeEnabled },
                set: { host.power.keepAwakeEnabled = $0 }
            )) { Text("Keep Awake") }
            switchRow(Binding(get: { launchAtLogin }, set: setLaunchAtLogin)) { Text("Open at Login") }
        }
        .onAppear { host.updates.checkIfDue() }
        .onReceive(NotificationCenter.default.publisher(for: IrohTunnel.enabledDidChangeNotification)) { _ in
            relayEnabled = IrohTunnel.isEnabled
        }
        .task {
            // The main window's panel stays open for as long as the user likes: what changes outside
            // Neosei (System Settings, the network) shows up here without reopening it.
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(2))
            }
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

    /// What a new device needs, copied in one go: a copy here pastes on a nearby iPhone through Universal Clipboard.
    private var pairingRow: some View {
        let code = host.trust.pairingCode
        return HStack(spacing: 8) {
            Image(systemName: "key")
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(code.prefix(3)) \(code.suffix(3))")
                    .font(.title3.monospacedDigit().bold())
                    .contentTransition(.numericText())
                if let address {
                    Text(address)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(codeCopied ? "Copied" : "Copy", systemImage: codeCopied ? "checkmark" : "doc.on.doc") {
                let invite = HostAddress.inviteRoutes()
                PairingInvite.copy(addresses: invite.addresses, irohRelayURL: invite.irohRelayURL, code: code)
                flash($codeCopied)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .contentTransition(.symbolEffect(.replace))
            .help("Copy")
            Button("New Code", systemImage: "arrow.clockwise") {
                withAnimation { host.trust.rotatePairingCode() }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("New Code")
        }
    }

    private func copy(_ text: String, flag: Binding<Bool>) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flash(flag)
    }

    private func flash(_ flag: Binding<Bool>) {
        flag.wrappedValue = true
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            flag.wrappedValue = false
        }
    }

    private func refresh() {
        permissions.refresh()
        host.refreshMicrophone()
        host.curtain.refreshPhysicalDisplays()
        relayEnabled = IrohTunnel.isEnabled
        launchAtLogin = SMAppService.mainApp.status == .enabled
        address = HostAddress.displayPreferred()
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
        return .green
    }

    private func attentionRow(_ title: LocalizedStringKey, systemImage: String, button: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
                .foregroundStyle(.orange)
            Spacer()
            Button(button, action: action)
                .buttonStyle(.glassProminent)
                .tint(.orange)
                .controlSize(.small)
        }
    }

    private func switchRow<Label: View>(_ isOn: Binding<Bool>, @ViewBuilder label: () -> Label) -> some View {
        HStack {
            label()
            Spacer()
            Toggle(isOn: isOn, label: label)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
    }
}

/// A corner of its own: the running version, which checks when clicked, and a green Update once there is one.
struct UpdateButton: View {
    let updates: UpdateChecker

    var body: some View {
        switch updates.state {
        case let .available(version):
            Button("Update to \(version)", systemImage: "arrow.down.circle.fill", action: updates.openDownload)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(.green)
                .controlSize(.small)
        case .checking:
            ProgressView()
                .controlSize(.small)
        case .idle, .upToDate:
            let upToDate = updates.state == .upToDate
            Button("v\(UpdateChecker.currentVersion)", systemImage: upToDate ? "checkmark" : "arrow.triangle.2.circlepath", action: updates.checkForUpdates)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(.secondary)
                .help(upToDate ? "Up to Date" : "Check for Updates")
        }
    }
}

/// Reachable addresses for this Mac: System Tailscale, Embedded Tailscale, physical LAN (`en*`), and iroh.
/// Filters out VM bridges and Fake-IP TUN interfaces (`198.18.0.0/15`).
private enum HostAddress {
    @MainActor
    static func inviteRoutes() -> (addresses: [String], irohRelayURL: String?) {
        var result: [String] = []
        func appendUnique(_ raw: String?) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
            if !result.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                result.append(trimmed)
            }
        }

        for ip in EmbeddedTailscale.systemTailscaleIPv4s() {
            appendUnique(ip)
        }
        appendUnique(EmbeddedTailscale.shared.selfIP)
        appendUnique(primaryLANIPv4())

        let irohRelayURL: String?
        if IrohTunnel.isEnabled, let endpointID = IrohTunnel.localEndpointID, !endpointID.isEmpty {
            appendUnique(IrohTunnel.host(for: endpointID))
            irohRelayURL = IrohTunnel.shared.homeRelayURL
        } else {
            irohRelayURL = nil
        }
        return (result, irohRelayURL)
    }

    /// Compact single-line address shown under the pairing code in HostSettings.
    @MainActor
    static func displayPreferred() -> String? {
        guard let first = inviteRoutes().addresses.first else { return nil }
        if let endpointID = IrohTunnel.endpointID(fromHost: first), endpointID.count > 12 {
            return "\(endpointID.prefix(10))….iroh"
        }
        return first
    }

    private static func primaryLANIPv4() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return nil }
        defer { freeifaddrs(head) }

        var candidates: [(iface: String, ip: String)] = []
        for entry in sequence(first: head, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0
            else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let text = "\(ip >> 24).\(ip >> 16 & 0xFF).\(ip >> 8 & 0xFF).\(ip & 0xFF)"
            guard ip >> 16 != 0xA9FE,
                  !EmbeddedTailscale.isTailscaleAddress(text),
                  !IrohRelayPolicy.isFakeIP(text)
            else { continue }
            candidates.append((name, text))
        }
        return candidates.min { $0.iface.compare($1.iface, options: .numeric) == .orderedAscending }?.ip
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
