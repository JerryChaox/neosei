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
    @State private var previews = PreviewFetcher()
    @State private var activeMac: MacEntry?

    var body: some View {
        ZStack {
            if let mac = activeMac {
                StreamView(mac: mac) { exit(mac) }
                    .id(mac.id)
                    .transition(.scale(scale: 0.94).combined(with: .opacity))
            } else {
                DeviceListView(directory: directory, previews: previews) { mac in
                    withAnimation(.spring(duration: 0.4)) { activeMac = mac }
                }
                .transition(.opacity)
            }
        }
    }

    private func exit(_ mac: MacEntry) {
        withAnimation(.spring(duration: 0.4)) { activeMac = nil }
        previews.refresh(mac)
    }
}
