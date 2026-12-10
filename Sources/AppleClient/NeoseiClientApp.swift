import SwiftUI

@main
struct NeoseiClientApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
        #if os(macOS)
        .defaultSize(width: 1280, height: 800)
        #endif
    }
}

private struct RootView: View {
    @State private var directory = MacDirectory()
    @State private var activeMac: MacEntry?

    var body: some View {
        if let mac = activeMac {
            StreamView(mac: mac) { activeMac = nil }
                .id(mac.id)
        } else {
            DeviceListView(directory: directory) { activeMac = $0 }
        }
    }
}
