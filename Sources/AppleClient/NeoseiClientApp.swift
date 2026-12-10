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
    @UIApplicationDelegateAdaptor(NeoseiIOSAppDelegate.self) private var appDelegate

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
#else
@MainActor
final class OrientationController {
    static let shared = OrientationController()

    private(set) var mask: UIInterfaceOrientationMask =
        UIDevice.current.userInterfaceIdiom == .phone ? .portrait : .all

    var isLandscapeLocked: Bool { mask == .landscape }

    func set(_ newMask: UIInterfaceOrientationMask, preferred: UIInterfaceOrientationMask? = nil) {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        mask = newMask
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: preferred ?? newMask)) { _ in }
        }
    }

    func toggleStreamOrientation() {
        if mask == .portrait {
            set(.landscape, preferred: .landscapeRight)
        } else {
            set(.portrait)
        }
    }
}

final class NeoseiIOSAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationController.shared.mask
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
