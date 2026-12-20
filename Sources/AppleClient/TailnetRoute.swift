import Foundation
import TransportKit

/// Where to dial a host: straight to it, or through a `127.0.0.1` forwarder over iroh (an `<id>.iroh` host) or
/// over the embedded WireGuard tunnel when the in-app Tailscale node is running and the host is a Tailscale
/// address. Both keep working next to Clash / Surge / Shadowrocket holding the system VPN slot.
struct TailnetRoute: Sendable {
    let host: String
    let port: UInt16
    /// Loopback forwarder to close once the connection is done.
    let proxyPort: UInt16?
    var viaIroh = false

    @MainActor
    static func resolve(host: String, port: UInt16) -> TailnetRoute {
        if let endpointID = IrohTunnel.endpointID(fromHost: host),
           let local = IrohTunnel.shared.openProxy(endpointID: endpointID, port: port) {
            return TailnetRoute(host: "127.0.0.1", port: local, proxyPort: local, viaIroh: true)
        }
        guard EmbeddedTailscale.shared.isRunning, EmbeddedTailscale.isTailscaleAddress(host),
              let local = EmbeddedTailscale.openProxy(targetIP: host, targetPort: port) else {
            return TailnetRoute(host: host, port: port, proxyPort: nil)
        }
        return TailnetRoute(host: "127.0.0.1", port: local, proxyPort: local)
    }

    func close() {
        guard let proxyPort else { return }
        if viaIroh {
            IrohTunnel.shared.closeProxy(proxyPort)
        } else {
            EmbeddedTailscale.closeProxy(proxyPort)
        }
    }
}

/// Forwarders owned by a session; closable from `deinit` as a last resort.
final class TailnetProxies: @unchecked Sendable {
    private let lock = NSLock()
    private var routes: [TailnetRoute] = []

    func track(_ route: TailnetRoute) {
        guard route.proxyPort != nil else { return }
        lock.withLock { routes.append(route) }
    }

    func closeAll() {
        let closing = lock.withLock {
            defer { routes = [] }
            return routes
        }
        closing.forEach { $0.close() }
    }

    deinit { closeAll() }
}
