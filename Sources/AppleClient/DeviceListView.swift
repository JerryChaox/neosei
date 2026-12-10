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
            saved = [SavedMac(name: "Mac mini", host: "100.75.204.89")]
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

    func removeSaved(at offsets: IndexSet) {
        saved.remove(atOffsets: offsets)
        persist()
    }

    private func updateDiscovered(_ endpoints: [NWEndpoint]) {
        discovered = endpoints.compactMap { endpoint in
            guard case let .service(name, _, _, _) = endpoint else { return nil }
            return MacEntry(id: "bonjour:\(name)", name: name, route: .lan, target: .service(endpoint))
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

struct DeviceListView: View {
    let directory: MacDirectory
    let onConnect: (MacEntry) -> Void

    @State private var showAddSheet = false

    var body: some View {
        NavigationStack {
            List {
                if !directory.discovered.isEmpty {
                    Section {
                        ForEach(directory.discovered, content: row)
                    }
                }
                Section {
                    ForEach(directory.savedEntries, content: row)
                        .onDelete(perform: directory.removeSaved)
                }
            }
            .navigationTitle("Neosei")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add Mac", systemImage: "plus") { showAddSheet = true }
                }
            }
            .sheet(isPresented: $showAddSheet) {
                AddMacSheet { name, host in directory.add(name: name, host: host) }
            }
        }
        .onAppear(perform: directory.startBrowsing)
        .onDisappear(perform: directory.stopBrowsing)
    }

    private func row(_ mac: MacEntry) -> some View {
        Button { onConnect(mac) } label: {
            HStack(spacing: 12) {
                Image(systemName: "macmini")
                    .font(.title2)
                    .frame(width: 32)
                Text(mac.name)
                    .font(.body.weight(.medium))
                Spacer()
                RouteDot(route: mac.route)
            }
            .padding(.vertical, 6)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

private struct RouteDot: View {
    let route: ConnectionRoute

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(route == .lan ? Color.green : Color.blue)
                .frame(width: 7, height: 7)
            Text(route == .lan ? "LAN" : "Tailscale")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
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
