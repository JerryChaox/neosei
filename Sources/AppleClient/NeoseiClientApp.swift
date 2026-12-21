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
            #if os(macOS)
            RootView()
                .environment(host)
                .environment(permissions)
            #else
            RootView()
            #endif
        }
        #if os(macOS)
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .appSettings) { HostSettingsCommand() }
        }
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
/// Steers the orientation of phone-sized windows only. A roomier one (iPad, an unfolded iPhone Duo)
/// rotates freely, the way its user is holding it.
@MainActor
final class OrientationController {
    static let shared = OrientationController()

    private var phoneMask: UIInterfaceOrientationMask = .portrait

    static func isCompactPhone(_ window: UIWindow?) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
        guard let size = window?.bounds.size else { return true }
        return min(size.width, size.height) < ViewportMetrics.roomyShortSide
    }

    func mask(for window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.isCompactPhone(window) ? phoneMask : .all
    }

    func set(_ newMask: UIInterfaceOrientationMask, preferred: UIInterfaceOrientationMask? = nil) {
        phoneMask = newMask
        refresh()
        for windowScene in windowScenes where Self.isCompactPhone(windowScene.keyWindow) {
            windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: preferred ?? newMask)) { _ in }
        }
    }

    /// A stream turns the phone to landscape only where an upright one cannot show a landscape Mac
    /// screen: a short, wide cover screen stays the way it is held.
    func enterStream() {
        let upright = windowScenes.compactMap(\.keyWindow).contains { window in
            let size = window.bounds.size
            return StreamLayout.uprightCanvasIsLandscape(
                short: min(size.width, size.height),
                long: max(size.width, size.height),
                topInset: window.safeAreaInsets.top
            )
        }
        set(.allButUpsideDown, preferred: upright ? nil : .landscapeRight)
    }

    /// Asks again what a window may rotate to: a fold or unfold changes the answer.
    func refresh() {
        for windowScene in windowScenes {
            for window in windowScene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }

    private var windowScenes: [UIWindowScene] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    }
}

final class NeoseiIOSAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationController.shared.mask(for: window)
    }
}
#endif

private struct RootView: View {
    @State private var directory = MacDirectory()
    @State private var previews = PreviewFetcher()
    @State private var activeMac: MacEntry?
    @State private var pairingCode: String?

    var body: some View {
        ZStack {
            if let mac = activeMac {
                StreamView(mac: mac, directory: directory, pairingCode: pairingCode) { exit(mac) }
                    .id(mac.id)
                    .transition(.scale(scale: 0.94).combined(with: .opacity))
            } else {
                DeviceListView(directory: directory, previews: previews) { mac, code in
                    pairingCode = code
                    withAnimation(.spring(duration: 0.4)) { activeMac = mac }
                }
                .transition(.opacity)
            }
        }
        #if os(iOS)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
            OrientationController.shared.refresh()
        }
        #endif
    }

    private func exit(_ mac: MacEntry) {
        withAnimation(.spring(duration: 0.4)) { activeMac = nil }
        previews.refresh(mac)
    }
}
