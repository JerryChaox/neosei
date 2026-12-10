import SwiftUI
import TransportKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@main
struct NeoseiApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(NeoseiAppDelegate.self) private var appDelegate
    @State private var host: HostServer
    @State private var permissions = Permissions()

    init() {
        let host = HostServer()
        host.setHosting(true)
        _host = State(initialValue: host)
    }
    #else
    init() {
        // On macOS the host side starts the embedded node in host mode.
        if EmbeddedTailscale.shared.isEnabled {
            EmbeddedTailscale.shared.start(hostname: UIDevice.current.name, hostMode: false)
        }
    }
    #endif

    var body: some Scene {
        WindowGroup("Neosei", id: "main") {
            RootView()
        }
        #if os(macOS)
        .defaultSize(width: 1280, height: 800)
        #endif

        #if os(macOS)
        MenuBarExtra("Neosei", systemImage: host.isStreaming ? "display.2" : "display") {
            HostPopover(host: host, permissions: permissions)
        }
        .menuBarExtraStyle(.window)

        Window("Neosei Setup", id: OnboardingView.windowID) {
            OnboardingView(permissions: permissions)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        #endif
    }
}

#if os(macOS)
final class NeoseiAppDelegate: NSObject, NSApplicationDelegate {
    /// Keep Neosei hosting quietly in the menu bar after the user closes the client window.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
#endif

private struct RootView: View {
    @State private var directory = MacDirectory()
    @State private var previews = PreviewFetcher()
    @State private var activeMac: MacEntry?

    var body: some View {
        ZStack {
            if let mac = activeMac {
                StreamView(mac: mac, directory: directory) { exit(mac) }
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
