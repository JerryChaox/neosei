import Foundation
import TransportKit

/// Where to dial a host: straight to it (LAN, direct IP, or OS system Tailscale `utun`), or through a
/// `127.0.0.1` forwarder over iroh (`<id>.iroh`) or over the embedded WireGuard tunnel (`tsnet`).
/// Never lets an active embedded `tsnet` node shadow an active OS system Tailscale interface.
struct TailnetRoute: Sendable {
    enum Transport: Hashable, Sendable {
        case direct
        case systemTailscale
        case embeddedTailscale
        case iroh
    }

    let host: String
    let port: UInt16
    let transport: Transport
    /// Loopback forwarder to close once the connection is done.
    let proxyPort: UInt16?

    @MainActor
    static func resolve(host: String, port: UInt16, using preferredTransport: Transport? = nil) -> TailnetRoute {
        if let preferredTransport, let opened = open(host: host, port: port, using: preferredTransport) {
            return opened
        }
        return resolveAll(host: host, port: port).first
            ?? TailnetRoute(host: host, port: port, transport: .direct, proxyPort: nil)
    }

    /// Opens a single concrete transport for `host:port`, returning `nil` if the requested proxy cannot be started.
    @MainActor
    static func open(host: String, port: UInt16, using transport: Transport) -> TailnetRoute? {
        switch transport {
        case .iroh:
            guard let endpointID = IrohTunnel.endpointID(fromHost: host),
                  let local = IrohTunnel.shared.openProxy(endpointID: endpointID, port: port) else {
                return nil
            }
            return TailnetRoute(host: "127.0.0.1", port: local, transport: .iroh, proxyPort: local)
        case .embeddedTailscale:
            guard EmbeddedTailscale.shared.isRunning,
                  let local = EmbeddedTailscale.openProxy(targetIP: host, targetPort: port) else {
                return nil
            }
            return TailnetRoute(host: "127.0.0.1", port: local, transport: .embeddedTailscale, proxyPort: local)
        case .systemTailscale:
            return TailnetRoute(host: host, port: port, transport: .systemTailscale, proxyPort: nil)
        case .direct:
            return TailnetRoute(host: host, port: port, transport: .direct, proxyPort: nil)
        }
    }

    /// Returns all concrete transports to try for `host:port`, in priority order.
    @MainActor
    static func resolveAll(host: String, port: UInt16) -> [TailnetRoute] {
        if IrohTunnel.endpointID(fromHost: host) != nil {
            return open(host: host, port: port, using: .iroh).map { [$0] } ?? []
        }
        guard EmbeddedTailscale.isTailscaleAddress(host) else {
            return [TailnetRoute(host: host, port: port, transport: .direct, proxyPort: nil)]
        }
        let embedded = EmbeddedTailscale.shared
        let modes = RouteDialPolicy.tailscaleTransports(
            hasSystemInterface: EmbeddedTailscale.hasSystemTailscaleInterface(),
            embeddedRunning: embedded.isRunning,
            embeddedHasPeer: embedded.hasPeer(forHost: host),
            embeddedPeersLoaded: !embedded.peers.isEmpty
        )
        let routes = modes.compactMap { mode in
            open(host: host, port: port, using: mode == .system ? .systemTailscale : .embeddedTailscale)
        }
        return routes.isEmpty ? [TailnetRoute(host: host, port: port, transport: .systemTailscale, proxyPort: nil)] : routes
    }

    /// Lazy dial specification produced by expanding `MacRouteCandidate`s into ordered transport tiers
    /// without opening loopback forwarders for later tiers until they are actually needed.
    struct DialSpec: Sendable {
        enum Tier: Int, Sendable, Comparable {
            /// Direct physical routes (USB, LAN / Bonjour).
            case lan = 0
            /// System Tailscale (`utun`), direct WAN IP, or `iroh` already confirmed Direct (or when no local Tailscale stack is active).
            case directOverlay = 1
            /// Embedded `tsnet` userspace WireGuard (yields briefly to System Tailscale when both are active, starts immediately otherwise).
            case embeddedOverlay = 2
            /// Unverified or relayed `iroh` yielding briefly to an active Tailscale path.
            case relayFallback = 3

            static func < (lhs: Tier, rhs: Tier) -> Bool { lhs.rawValue < rhs.rawValue }
        }

        let candidate: MacRouteCandidate
        let transport: Transport?
        let tier: Tier

        static func delayMs(from previous: Tier, to next: Tier, tailscaleHeadStartMs: Int = 450) -> Int {
            if previous == .lan { return 350 }
            if next == .relayFallback { return tailscaleHeadStartMs }
            if previous == .directOverlay && next == .embeddedOverlay { return 200 }
            return 350
        }

        /// Computes per-spec start delays (in ms) across non-empty tiers, with a 40ms stagger within each tier.
        static func scheduled(_ specs: [DialSpec], tailscaleHeadStartMs: Int = 450) -> [(spec: DialSpec, delayMs: Int)] {
            let orderedTiers: [Tier] = [.lan, .directOverlay, .embeddedOverlay, .relayFallback]
                .filter { tier in specs.contains { $0.tier == tier } }
            var delayByTier: [Tier: Int] = [:]
            var elapsedMs = 0
            for (idx, tier) in orderedTiers.enumerated() {
                if idx > 0 {
                    elapsedMs += delayMs(from: orderedTiers[idx - 1], to: tier, tailscaleHeadStartMs: tailscaleHeadStartMs)
                }
                delayByTier[tier] = elapsedMs
            }
            var perTierIndex: [Tier: Int] = [:]
            return specs.map { spec in
                let offset = perTierIndex[spec.tier, default: 0]
                perTierIndex[spec.tier] = offset + 1
                return (spec, (delayByTier[spec.tier] ?? 0) + offset * 40)
            }
        }
    }

    /// Expands `candidates` into tiered `DialSpec`s, respecting System Tailscale > Embedded `tsnet` > relayed `iroh`.
    @MainActor
    static func planDialSpecs(for candidates: [MacRouteCandidate]) -> [DialSpec] {
        let hasSystemTS = EmbeddedTailscale.hasSystemTailscaleInterface()
        let embedded = EmbeddedTailscale.shared
        let embeddedRunning = embedded.isRunning
        let embeddedPeersLoaded = !embedded.peers.isEmpty
        let hasLocalTS = hasSystemTS || embeddedRunning
        let hasTSCandidate = candidates.contains { $0.route == .tailscale }

        var specs: [DialSpec] = []
        for candidate in candidates {
            switch candidate.target {
            case .service:
                specs.append(DialSpec(candidate: candidate, transport: nil, tier: .lan))
            case let .address(host, _):
                if let endpointID = IrohTunnel.endpointID(fromHost: host) {
                    guard IrohTunnel.isEnabled else { continue }
                    let yieldsToTS = RouteDialPolicy.shouldYieldIrohToTailscale(
                        hasTailscaleCandidate: hasTSCandidate,
                        hasLocalTailscaleStack: hasLocalTS,
                        cachedIrohPath: IrohTunnel.shared.cachedPath(to: endpointID)
                    )
                    specs.append(DialSpec(
                        candidate: candidate,
                        transport: .iroh,
                        tier: yieldsToTS ? .relayFallback : .directOverlay
                    ))
                } else if EmbeddedTailscale.isTailscaleAddress(host) {
                    let modes = RouteDialPolicy.tailscaleTransports(
                        hasSystemInterface: hasSystemTS,
                        embeddedRunning: embeddedRunning,
                        embeddedHasPeer: embedded.hasPeer(forHost: host),
                        embeddedPeersLoaded: embeddedPeersLoaded
                    )
                    for mode in modes {
                        switch mode {
                        case .system:
                            specs.append(DialSpec(candidate: candidate, transport: .systemTailscale, tier: .directOverlay))
                        case .embedded:
                            specs.append(DialSpec(
                                candidate: candidate,
                                transport: .embeddedTailscale,
                                tier: hasSystemTS ? .embeddedOverlay : .directOverlay
                            ))
                        }
                    }
                } else {
                    let tier: DialSpec.Tier = (candidate.route == .lan || candidate.route == .usb) ? .lan : .directOverlay
                    specs.append(DialSpec(candidate: candidate, transport: .direct, tier: tier))
                }
            }
        }
        return specs
    }

    func close() {
        guard let proxyPort else { return }
        switch transport {
        case .iroh:
            IrohTunnel.shared.closeProxy(proxyPort)
        case .embeddedTailscale:
            EmbeddedTailscale.closeProxy(proxyPort)
        case .direct, .systemTailscale:
            break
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
