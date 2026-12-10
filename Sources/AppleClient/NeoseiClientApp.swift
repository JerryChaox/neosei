import SwiftUI
import SharedCore
import TransportKit

@main
struct NeoseiClientApp: App {
    var body: some Scene {
        WindowGroup {
            DeviceListView()
        }
    }
}

struct DeviceListView: View {
    @State private var hosts: [DiscoveredHost] = [
        DiscoveredHost(id: "macmini", name: "Mac mini", host: "100.75.204.89", route: .tailscale)
    ]
    @State private var showAddSheet = false
    @State private var manualAddress = ""

    var body: some View {
        NavigationStack {
            List(hosts) { host in
                HStack(spacing: 12) {
                    Image(systemName: "macmini")
                        .font(.title2)
                        .foregroundStyle(.primary)
                        .frame(width: 32)
                    Text(host.name)
                        .font(.body.weight(.medium))
                    Spacer()
                    routeBadge(host.route)
                }
                .padding(.vertical, 6)
            }
            .navigationTitle("Neosei")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showAddSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showAddSheet) {
                NavigationStack {
                    Form {
                        TextField("Tailscale IP / Hostname", text: $manualAddress)
                            .autocorrectionDisabled()
                    }
                    .navigationTitle("Add Mac")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showAddSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Add") {
                                let addr = manualAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !addr.isEmpty {
                                    hosts.append(DiscoveredHost(id: addr, name: addr, host: addr, route: .tailscale))
                                    manualAddress = ""
                                }
                                showAddSheet = false
                            }
                            .disabled(manualAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
                .presentationDetents([.height(220)])
            }
        }
    }

    @ViewBuilder
    private func routeBadge(_ route: ConnectionRoute) -> some View {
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
