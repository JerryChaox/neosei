import Foundation
import Network
import Observation
import SharedCore
import SwiftUI
import TransportKit

struct MacEntry: Identifiable, Hashable {
    let id: String
    let name: String
    let route: ConnectionRoute
    let target: MacTarget
}

private struct SavedMac: Codable, Identifiable {
    var id = UUID()
    var name: String
    var host: String
    var port: UInt16 = NeoseiProtocol.defaultControlPort
}

@MainActor
@Observable
final class MacDirectory {
    private(set) var discovered: [MacEntry] = []
    private var saved: [SavedMac]
    @ObservationIgnored private let browser = BonjourHostBrowser()
    @ObservationIgnored private static let defaultsKey = "savedMacs"

    var savedEntries: [MacEntry] {
        saved.map {
            MacEntry(id: $0.id.uuidString, name: $0.name, route: .tailscale, target: .address(host: $0.host, port: $0.port))
        }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([SavedMac].self, from: data) {
            saved = decoded
        } else {
            #if os(macOS)
            let isMacMini = (Host.current().localizedName ?? "").lowercased().contains("mac mini")
            saved = isMacMini ? [] : [SavedMac(name: "Mac mini", host: "100.75.204.89")]
            #else
            saved = [SavedMac(name: "Mac mini", host: "100.75.204.89")]
            #endif
        }
    }

    func startBrowsing() {
        browser.start { [weak self] results in
            let endpoints = results.map(\.endpoint)
            Task { @MainActor in self?.updateDiscovered(endpoints) }
        }
    }

    func stopBrowsing() {
        browser.stop()
    }

    func add(name: String, host: String) {
        saved.append(SavedMac(name: name.isEmpty ? host : name, host: host))
        persist()
    }

    var allEntries: [MacEntry] { discovered + savedEntries + tailnetEntries }

    /// Online Macs on the embedded tailnet that aren't already listed via Bonjour or saved by hand.
    /// A Mac running Neosei's own `neosei-*` node wins over its system Tailscale node.
    var tailnetEntries: [MacEntry] {
        let tailscale = EmbeddedTailscale.shared
        guard tailscale.isRunning else { return [] }
        var seenNames = Set(discovered.map { Self.nameKey($0.name) } + saved.map { Self.nameKey($0.name) })
        var seenHosts = Set(saved.map { $0.host.lowercased() })
        var entries: [MacEntry] = []
        for peer in tailscale.neoseiMacPeers + tailscale.onlineMacPeers {
            let name = Self.nameKey(peer.displayName)
            let hosts = [peer.ip.lowercased(), peer.dnsName.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))]
            guard !seenNames.contains(name), seenHosts.isDisjoint(with: hosts) else { continue }
            seenNames.insert(name)
            seenHosts.formUnion(hosts)
            entries.append(MacEntry(
                id: "tailnet:\(peer.ip)",
                name: peer.displayName,
                route: .tailscale,
                target: .address(host: peer.ip, port: NeoseiProtocol.defaultControlPort)
            ))
        }
        return entries
    }

    /// "Mac mini", "mac-mini" and "jiawei’s MacBook Pro" / "jiaweis-macbook-pro" compare equal.
    private static func nameKey(_ name: String) -> String {
        String(name.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    func isSaved(_ mac: MacEntry) -> Bool {
        saved.contains { $0.id.uuidString == mac.id }
    }

    func remove(_ mac: MacEntry) {
        saved.removeAll { $0.id.uuidString == mac.id }
        persist()
    }

    private func updateDiscovered(_ endpoints: [NWEndpoint]) {
        #if os(macOS)
        let localHostName = Host.current().localizedName
        #else
        let localHostName: String? = nil
        #endif
        discovered = endpoints.compactMap { endpoint in
            guard case let .service(name, _, _, _) = endpoint, name != localHostName else { return nil }
            return MacEntry(id: "bonjour:\(name)", name: name, route: .lan, target: .service(endpoint))
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var onlineTailnetMacCount: Int {
        let tailscale = EmbeddedTailscale.shared
        return Set((tailscale.neoseiMacPeers + tailscale.onlineMacPeers).map(\.id)).count
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

struct DeviceListView: View {
    let directory: MacDirectory
    let previews: PreviewFetcher
    let onConnect: (MacEntry) -> Void

    @State private var showAddSheet = false
    @State private var showTailscale = false
    @State private var dismissedTailscalePrompt = false
    @State private var showTailscaleConnectedToast = false
    @State private var sawNeedsLogin = false
    @State private var focusedID: MacEntry.ID?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    private var tailscale: EmbeddedTailscale { .shared }
    private var macs: [MacEntry] { directory.allEntries.filter { !previews.isSelf($0) } }

    private var focusedMac: MacEntry? {
        macs.first { $0.id == focusedID } ?? macs.first
    }

    var body: some View {
        stage
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { AmbientBackdrop(image: focusedMac.flatMap(previews.image(for:))) }
            .overlay(alignment: .top) { topChrome }
            .overlay(alignment: .bottom) { tailscalePromptPill }
            .sheet(isPresented: $showTailscale) {
                TailscaleSheet(onlineMacCount: directory.onlineTailnetMacCount)
            }
            .sheet(isPresented: $showAddSheet) {
                AddMacSheet { name, host in
                    directory.add(name: name, host: host)
                    previews.refresh(directory.allEntries)
                }
            }
            .onAppear {
                directory.startBrowsing()
                previews.refresh(macs)
                if case .needsLogin = tailscale.state { sawNeedsLogin = true }
            }
            .onDisappear(perform: directory.stopBrowsing)
            .onChange(of: macs.map(\.id)) { previews.refresh(macs) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await tailscale.refreshNow() }
                }
            }
            .onChange(of: tailscale.state) { _, newState in
                switch newState {
                case .needsLogin:
                    sawNeedsLogin = true
                    dismissedTailscalePrompt = false
                case .running:
                    guard sawNeedsLogin else { break }
                    sawNeedsLogin = false
                    withAnimation(.spring(duration: 0.35)) { showTailscaleConnectedToast = true }
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        withAnimation(.spring(duration: 0.35)) { showTailscaleConnectedToast = false }
                    }
                default:
                    break
                }
            }
            .animation(.spring(duration: 0.4, bounce: 0.2), value: tailscale.state)
            .animation(.spring(duration: 0.35, bounce: 0.15), value: dismissedTailscalePrompt)
            #if os(macOS)
            .toolbar(removing: .title)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            #endif
    }

    // MARK: Layout

    @ViewBuilder
    private var stage: some View {
        #if os(iOS)
        if sizeClass == .compact {
            carousel
        } else {
            gallery
        }
        #else
        gallery
        #endif
    }

    private var carousel: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 16) {
                ForEach(macs) { mac in
                    card(mac)
                        .containerRelativeFrame(.horizontal) { width, _ in width - 48 }
                }
            }
            .frame(maxHeight: .infinity)
            .scrollTargetLayout()
        }
        .contentMargins(.horizontal, 24, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $focusedID)
        .scrollIndicators(.hidden)
    }

    private var gallery: some View {
        ScrollView {
            if macs.count == 1, let mac = macs.first {
                card(mac)
                    .frame(maxWidth: 640)
                    .containerRelativeFrame(.vertical)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 560), spacing: 32)], spacing: 32) {
                    ForEach(macs, content: card)
                }
                .padding(.top, 88)
            }
        }
        .contentMargins(.horizontal, 32, for: .scrollContent)
        .scrollIndicators(.hidden)
    }

    private func card(_ mac: MacEntry) -> some View {
        PreviewCard(
            name: displayName(mac),
            route: mac.route,
            isOnline: previews.isOnline(mac),
            needsPairing: previews.needsPairing[mac.id] == true,
            image: previews.image(for: mac)
        ) {
            onConnect(mac)
        }
        .contextMenu {
            Button("Refresh", systemImage: "arrow.clockwise") { previews.refresh(mac) }
            if directory.isSaved(mac) {
                Button("Remove", systemImage: "trash", role: .destructive) {
                    previews.forget(mac.id)
                    directory.remove(mac)
                }
            }
        }
        .onHover { if $0 { focusedID = mac.id } }
    }

    /// Macs saved without a name carry their host string; prefer the host's own name once known.
    private func displayName(_ mac: MacEntry) -> String {
        guard case let .address(host, _) = mac.target, mac.name == host else { return mac.name }
        return previews.hostNames[mac.id] ?? mac.name
    }

    // MARK: Chrome

    private var topChrome: some View {
        GlassEffectContainer(spacing: 12) {
            HStack {
                #if os(iOS)
                Text("Neosei")
                    .font(.title2.weight(.semibold))
                #endif
                Spacer()
                Button("Tailscale", systemImage: "network") { showTailscale = true }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .font(.title3.weight(.medium))
                    .frame(width: 44, height: 44)
                    .overlay(alignment: .topTrailing) {
                        Circle()
                            .fill(TailscaleSheet.statusColor(EmbeddedTailscale.shared.state))
                            .frame(width: 7, height: 7)
                            .offset(x: -9, y: 9)
                    }
                    .contentShape(.circle)
                    .glassEffect(.regular.interactive(), in: .circle)
                Button("Add Mac", systemImage: "plus") { showAddSheet = true }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .font(.title3.weight(.medium))
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }

    @ViewBuilder
    private var tailscalePromptPill: some View {
        if case let .needsLogin(url) = tailscale.state, !dismissedTailscalePrompt {
            HStack(spacing: 10) {
                Image(systemName: "network")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("Tailscale")
                    .font(.subheadline.weight(.medium))
                Button("Sign in") {
                    openURL(url)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                Button("Dismiss", systemImage: "xmark") {
                    dismissedTailscalePrompt = true
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .contentShape(.circle)
            }
            .padding(.leading, 16)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
            .fixedSize()
            .glassEffect(.regular.interactive(), in: .capsule)
            .shadow(color: .black.opacity(0.28), radius: 20, y: 10)
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if showTailscaleConnectedToast {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.green)
                Text("Tailscale")
                    .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .fixedSize()
            .glassEffect(.regular, in: .capsule)
            .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

// MARK: - Preview card

private struct PreviewCard: View {
    let name: String
    let route: ConnectionRoute
    let isOnline: Bool
    let needsPairing: Bool
    let image: PlatformImage?
    let action: () -> Void

    private static let screenShape = RoundedRectangle(cornerRadius: 28, style: .continuous)

    var body: some View {
        Button(action: action) {
            screen
                .aspectRatio(16 / 10, contentMode: .fit)
                .clipShape(Self.screenShape)
                .overlay(alignment: .bottomLeading) { caption.padding(12) }
                .padding(6)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 34, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 24, y: 12)
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(name)
    }

    @ViewBuilder
    private var screen: some View {
        if let image {
            Color.clear.overlay {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
            }
            .opacity(isOnline ? 1 : 0.55)
            .saturation(isOnline ? 1 : 0.6)
        } else {
            Color(white: 0.1).overlay {
                Image(systemName: route == .lan ? "desktopcomputer" : "macmini")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.white.opacity(0.25))
            }
        }
    }

    private var caption: some View {
        HStack(spacing: 8) {
            Image(systemName: "macmini")
            Text(name)
                .lineLimit(1)
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
            if needsPairing && image == nil {
                Image(systemName: "lock.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
    }

    private var dotColor: Color {
        guard isOnline else { return .gray }
        return route == .lan ? .green : .blue
    }
}

private struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(duration: 0.3, bounce: 0.3), value: configuration.isPressed)
    }
}

private struct AmbientBackdrop: View {
    let image: PlatformImage?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            colorScheme == .dark ? Color.black : Color(white: 0.94)
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 80)
                    .opacity(0.18)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.6), value: image)
        .ignoresSafeArea()
    }
}

private struct AddMacSheet: View {
    let onAdd: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var host = ""

    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                TextField("Tailscale IP / Host", text: $host)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
            }
            .formStyle(.grouped)
            .navigationTitle("Add Mac")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        onAdd(name.trimmingCharacters(in: .whitespacesAndNewlines), trimmedHost)
                        dismiss()
                    }
                    .disabled(trimmedHost.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
        #if os(macOS)
        .frame(minWidth: 320, minHeight: 180)
        #endif
    }
}

// MARK: - Tailscale

private struct TailscaleSheet: View {
    let onlineMacCount: Int

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var copied = false

    private var tailscale: EmbeddedTailscale { .shared }

    static func statusColor(_ state: EmbeddedTailscale.State) -> Color {
        switch state {
        case .running: .green
        case .starting, .needsLogin, .error: .orange
        case .stopped: .gray
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Toggle("Tailscale", systemImage: "network", isOn: enabled)
                switch tailscale.state {
                case .stopped:
                    EmptyView()
                case .starting:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Starting")
                    }
                case let .needsLogin(url):
                    Button("Sign in", systemImage: "person.crop.circle") { openURL(url) }
                        .bold()
                case let .running(ip, loginName):
                    Label(loginName, systemImage: "person.crop.circle")
                    Button {
                        copy(ip)
                    } label: {
                        Label(ip, systemImage: copied ? "checkmark" : "doc.on.doc")
                            .monospaced()
                    }
                    Label("\(onlineMacCount) Macs", systemImage: "desktopcomputer")
                    Button("Sign out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                        tailscale.logout()
                    }
                case let .error(message):
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Tailscale")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
        #if os(macOS)
        .frame(minWidth: 340, minHeight: 260)
        #endif
    }

    private var enabled: Binding<Bool> {
        Binding(
            get: { tailscale.isEnabled || tailscale.state != .stopped },
            set: { on in
                if on {
                    #if os(macOS)
                    tailscale.start(hostname: Host.current().localizedName ?? "mac", hostMode: true)
                    #else
                    tailscale.start(hostname: UIDevice.current.name, hostMode: false)
                    #endif
                } else {
                    tailscale.stop()
                }
            }
        )
    }

    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        withAnimation { copied = true }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation { copied = false }
        }
    }
}
