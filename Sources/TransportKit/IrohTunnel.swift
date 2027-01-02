import Darwin
import Foundation
import IrohLib
import Network
import OSLog
import SharedCore

private let irohLog = Logger(subsystem: "com.jerrychaox.neosei.iroh", category: "tunnel")

/// Which relay set an iroh endpoint binds to.
public enum IrohRelaySelection: Equatable, Sendable {
    /// User configured a self-hosted relay: strictly use only that relay.
    case customOnly(URL)
    /// Use iroh's official n0 global production relay map only (zero traffic to Neosei's HK relay).
    case n0Only
    /// All n0 relays are unreachable while HK is reachable (e.g. mainland China): bind HK directly for fast online.
    case hkOnly(URL)
    /// n0 relays are reachable but slow while HK is markedly faster (or offline fallback): combine n0 + HK so iroh picks lowest RTT with failover.
    case n0WithHK(URL)
}

/// Pure, privacy-free relay selection and cross-relay dialling policy based solely on measured reachability and RTT.
public enum IrohRelayPolicy {
    /// Neosei's Hong Kong relay, reserved for networks where n0's global relays are unreachable or much slower.
    public static let hkRelayURL = URL(string: "https://relay-hk.neosei.app")!
    /// If any n0 relay responds within this RTT, stay purely on n0 and never touch HK.
    public static let n0FastThresholdMs: Double = 90
    /// Minimum absolute RTT advantage (ms) HK must have over the fastest n0 relay to justify using HK.
    public static let hkAbsoluteAdvantageMs: Double = 45
    /// Maximum relative RTT ratio (`hk / bestN0`) required for HK to be preferred when n0 is reachable.
    public static let hkRelativeRatio: Double = 0.65

    /// Chooses the endpoint's relay set from measured HTTP `/ping` RTTs (in ms).
    /// When `isFakeIPProxied` is true (e.g. Clash/Surge/Shadowrocket Fake-IP TUN on `198.18.0.0/15`), measured RTTs
    /// reflect the user's proxy node rather than direct geography, so HK is preserved alongside n0 (`.n0WithHK`)
    /// whenever HK is reachable or both probes fail.
    public static func select(
        customRelayURL: URL?,
        n0RTTsMs: [Double],
        hkRTTMs: Double?,
        hkRelayURL: URL = Self.hkRelayURL,
        isFakeIPProxied: Bool = false
    ) -> IrohRelaySelection {
        if let customRelayURL { return .customOnly(customRelayURL) }

        let bestN0 = n0RTTsMs.filter { $0.isFinite && $0 >= 0 }.min()
        let hk = hkRTTMs.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }

        switch (bestN0, hk) {
        case (nil, .some):
            return .hkOnly(hkRelayURL)
        case (nil, nil):
            // Offline at startup: include both so iroh's net_report recovers whichever becomes reachable first.
            return .n0WithHK(hkRelayURL)
        case (.some, nil):
            return .n0Only
        case let (.some(n0), .some(h)):
            if isFakeIPProxied {
                return .n0WithHK(hkRelayURL)
            }
            if n0 <= n0FastThresholdMs {
                return .n0Only
            }
            if n0 - h >= hkAbsoluteAdvantageMs && h <= n0 * hkRelativeRatio {
                return .n0WithHK(hkRelayURL)
            }
            return .n0Only
        }
    }

    /// Returns true if `address` is in RFC 2544 `198.18.0.0/15` (the Fake-IP range used by Clash/mihomo,
    /// Surge, Shadowrocket, Sing-box, Stash, and Loon TUN proxies), including IPv4-mapped IPv6 (`::ffff:198.18.x.x`).
    public static func isFakeIP(_ address: String?) -> Bool {
        guard var raw = address?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return false }
        if raw.hasPrefix("["), let close = raw.firstIndex(of: "]") {
            raw = String(raw[raw.index(after: raw.startIndex)..<close])
        }
        if let pct = raw.firstIndex(of: "%") {
            raw = String(raw[..<pct])
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("::ffff:") {
            raw = String(raw.dropFirst("::ffff:".count))
        } else if raw.filter({ $0 == ":" }).count == 1, let colon = raw.lastIndex(of: ":") {
            // Strip optional IPv4 :port suffix.
            raw = String(raw[..<colon])
        }
        var addr = in_addr()
        guard inet_pton(AF_INET, raw, &addr) == 1 else { return false }
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        return (hostOrder & 0xFFFE_0000) == 0xC612_0000
    }

    /// True when the OS currently has an active non-loopback interface assigned an RFC 2544 `198.18.0.0/15`
    /// Fake-IP TUN address (e.g. Clash/mihomo `utun*` `198.18.0.1`).
    public static func hasFakeIPInterface() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0
            if isUp, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    if isFakeIP(ip) { return true }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return false
    }

    /// Initial `EndpointAddr.relayUrl` hint to use when dialling a peer.
    public static func dialRelayHint(
        customRelayURL: URL?,
        peerRelayHint: String?,
        localSelection: IrohRelaySelection
    ) -> String? {
        if let customRelayURL { return customRelayURL.absoluteString }
        if let hint = normalizedRelayURL(peerRelayHint) { return hint }
        // In mainland China (n0 unreachable), default-hint HK when no peer hint is known (e.g. legacy v1.5 Macs).
        if case let .hkOnly(hk) = localSelection { return hk.absoluteString }
        return nil
    }

    /// Whether a failed dial that used `initialRelayHint` should fall back once to pure n0 discovery (`relayUrl: nil`).
    public static func shouldFallbackToDiscovery(customRelayURL: URL?, initialRelayHint: String?) -> Bool {
        customRelayURL == nil && initialRelayHint != nil
    }

    /// Normalizes a relay URL string for storage/comparison, rejecting empty or non-HTTP(S) values.
    public static func normalizedRelayURL(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host()?.isEmpty == false else { return nil }
        return url.absoluteString
    }

    /// Builds the `GET /ping` probe URL for a relay, stripping any trailing FQDN dot from the host for Apple TLS SNI.
    public static func probeURL(for relayURL: String) -> URL? {
        guard var components = URLComponents(string: relayURL),
              let host = components.host, !host.isEmpty else { return nil }
        if host.hasSuffix(".") {
            components.host = String(host.dropLast())
        }
        components.path = "/ping"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// Authoritative n0 production relay configs read dynamically from the compiled `iroh-ffi` runtime.
    public static func n0ProductionRelayConfigs() -> [RelayConfig] {
        let map = RelayMode.defaultMode().relayMap()
        return map.urls().compactMap { try? map.get(url: $0) }
    }

    /// Filters raw `EndpointAddr.directAddresses()` (`ip:port` or `[ipv6]:port`) down to globally routable
    /// public IPv4 / global unicast IPv6 endpoints suitable for cross-network direct P2P probing.
    /// Excludes RFC 1918 LAN, loopback, link-local, CGNAT/Tailscale (`100.64.0.0/10`), Clash Fake-IP (`198.18.0.0/15`),
    /// and IPv6 ULA (`fc00::/7`) / link-local (`fe80::/10`).
    public static func filterDirectAddresses(_ raw: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for entry in raw {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let host = extractHost(fromSocketAddr: trimmed), isPublicRoutableIP(host) else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private static func extractHost(fromSocketAddr addr: String) -> String? {
        if addr.hasPrefix("[") {
            guard let close = addr.firstIndex(of: "]") else { return nil }
            let after = addr.index(after: close)
            guard after < addr.endIndex, addr[after] == ":" else { return nil }
            let portStr = addr[addr.index(after: after)...]
            guard let port = UInt16(portStr), port > 0 else { return nil }
            let host = String(addr[addr.index(after: addr.startIndex)..<close])
            return host.split(separator: "%", maxSplits: 1).first.map(String.init)
        }
        guard let colon = addr.lastIndex(of: ":") else { return nil }
        let portStr = addr[addr.index(after: colon)...]
        guard let port = UInt16(portStr), port > 0 else { return nil }
        return String(addr[..<colon])
    }

    private static func isPublicRoutableIP(_ ip: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 {
            let n = UInt32(bigEndian: v4.s_addr)
            let a = (n >> 24) & 0xFF
            let b = (n >> 16) & 0xFF
            if a == 0 || a == 10 || a == 127 { return false }
            if a == 100 && (64...127).contains(b) { return false } // CGNAT / Tailscale
            if a == 169 && b == 254 { return false } // Link-local
            if a == 172 && (16...31).contains(b) { return false } // RFC 1918
            if a == 192 && b == 168 { return false } // RFC 1918
            if a == 198 && (b == 18 || b == 19) { return false } // Clash/Surge Fake-IP
            if a >= 224 { return false } // Multicast / reserved
            return true
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, ip, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            guard bytes.count == 16 else { return false }
            // Global unicast IPv6 is 2000::/3 (top 3 bits == 001 -> first byte in 0x20...0x3f).
            return (bytes[0] & 0xE0) == 0x20
        }
        return false
    }
}

/// Snapshot of the selected QUIC path for an iroh connection.
public struct IrohPathInfo: Sendable, Equatable {
    public let isRelayed: Bool
    public let rttMs: UInt64?

    public init(isRelayed: Bool, rttMs: UInt64?) {
        self.isRelayed = isRelayed
        self.rttMs = rttMs
    }

    /// Direct only when a non-relay selected path is actually active; unknown/unselected defaults to relayed.
    static func classify(paths: [PathSnapshot]) -> IrohPathInfo {
        guard let selected = paths.first(where: \.isSelected) else {
            return IrohPathInfo(isRelayed: true, rttMs: nil)
        }
        return IrohPathInfo(isRelayed: selected.isRelay, rttMs: selected.rttMs)
    }
}

/// Handle to an active incoming-path observer; cancelling or dropping it stops the underlying iroh watcher.
public final class IrohPathWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: WatchHandle?

    init(handle: WatchHandle) {
        self.handle = handle
    }

    public func cancel() {
        let old = lock.withLock { () -> WatchHandle? in
            defer { handle = nil }
            return handle
        }
        if let old {
            Task.detached { await old.stop() }
        }
    }

    deinit {
        cancel()
    }
}

/// Carries the existing TCP control and media connections over iroh: QUIC dialled by public key, hole-punched to a
/// direct path where it can be, through a relay where it can't. Each loopback connection becomes one QUIC stream
/// that opens with the 2-byte big-endian port it is for, so the protocol above is the same as on a LAN.
public final class IrohTunnel: @unchecked Sendable {
    public static let shared = IrohTunnel()

    /// Macs reached through iroh are addressed as `<endpoint id>.iroh` wherever a host name goes.
    public static func host(for endpointID: String) -> String { endpointID + hostSuffix }

    public static func endpointID(fromHost host: String) -> String? {
        guard host.hasSuffix(hostSuffix) else { return nil }
        return String(host.dropLast(hostSuffix.count))
    }

    private static let hostSuffix = ".iroh"
    private static let alpn = Data("neosei/tunnel/1".utf8)
    /// Neosei's Hong Kong relay (used only when n0's global relays are unreachable or much slower).
    public static let hkRelayURL = IrohRelayPolicy.hkRelayURL
    public static let defaultRelayURL = hkRelayURL
    private static let relayQUICPort: UInt16 = 7842
    private static let relayURLKey = "neosei.iroh.relayURL"
    private static let enabledKey = "neosei.iroh.enabled"

    /// Posted whenever `isEnabled` changes so host, directory, and settings views stay synchronized.
    public static let enabledDidChangeNotification = Notification.Name("com.jerrychaox.neosei.iroh.enabledDidChange")

    public enum TunnelError: Error {
        case disabled
    }

    /// Whether iroh relay/P2P traversal is enabled (defaults to `true`). When `false`, no iroh endpoint or relay
    /// connection is opened and only LAN / USB / Tailscale / direct IP routes are used.
    public static var isEnabled: Bool {
        if UserDefaults.standard.object(forKey: enabledKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: enabledKey)
    }

    /// A relay the user runs themselves, in place of automatic global routing; nil for automatic.
    public static var customRelayURL: URL? { UserDefaults.standard.url(forKey: relayURLKey) }

    /// This Mac's persistent iroh endpoint ID, derived synchronously from its Keychain secret key.
    public static var localEndpointID: String? {
        #if os(macOS)
        guard let secret = try? SecretKey.fromBytes(bytes: DeviceIdentity.irohSecretKey()) else { return nil }
        return "\(secret.public())"
        #else
        return nil
        #endif
    }

    private struct IncomingPeerEntry {
        let token: UUID
        let connection: Connection
    }

    private let lock = NSLock()
    // Guarded by `lock`.
    private var endpointTask: Task<Endpoint, Error>?
    private var endpointWatches: [WatchHandle] = []
    private var pathMonitor: NWPathMonitor?
    private var lastPathSignature: String?
    private var reevaluateTask: Task<Void, Never>?
    private var activeSelection: IrohRelaySelection = .n0Only
    private var currentHomeRelayURL: String?
    private var currentDirectAddresses: [String] = []
    private var homeRelayChangedHandler: (@Sendable (String?) -> Void)?
    private var relayHintsByEndpointID: [String: String] = [:]
    private var directAddressesByEndpointID: [String: [String]] = [:]
    private var cachedPathByEndpointID: [String: IrohPathInfo] = [:]
    private var incomingByLoopback: [String: IncomingPeerEntry] = [:]
    private var servedPorts: Set<UInt16> = []
    private var proxies: [UInt16: DispatchSourceRead] = [:]
    private var streams = 0

    private let peers = IrohPeers()

    /// Live home relay URL this endpoint is currently connected to (nil until online).
    public var homeRelayURL: String? {
        lock.withLock { currentHomeRelayURL }
    }

    /// Routable public `ip:port` addresses discovered on this local endpoint (e.g. global IPv6 or UPnP-mapped IPv4).
    public var localDirectAddresses: [String] {
        lock.withLock { currentDirectAddresses }
    }

    /// The relay routing selection currently active on this endpoint.
    public var relaySelection: IrohRelaySelection {
        lock.withLock { activeSelection }
    }

    /// Invoked whenever this endpoint's home relay URL or public direct addresses change.
    public var onHomeRelayChanged: (@Sendable (String?) -> Void)? {
        get { lock.withLock { homeRelayChangedHandler } }
        set { lock.withLock { homeRelayChangedHandler = newValue } }
    }

    /// Remembers the last known home relay URL for a remote Mac's `endpointID` so dialling can reach it directly
    /// even across different relays or when n0 DNS is unreachable.
    public func rememberRelayHint(_ relayURL: String?, for endpointID: String) {
        guard !endpointID.isEmpty, let normalized = IrohRelayPolicy.normalizedRelayURL(relayURL) else { return }
        lock.withLock { relayHintsByEndpointID[endpointID] = normalized }
    }

    public func relayHint(for endpointID: String) -> String? {
        lock.withLock { relayHintsByEndpointID[endpointID] }
    }

    /// Remembers routable public `ip:port` direct addresses for a remote Mac's `endpointID` so dialling can
    /// attempt direct P2P UDP immediately on packet 1 alongside relay discovery.
    public func rememberDirectAddresses(_ addresses: [String]?, for endpointID: String) {
        guard !endpointID.isEmpty, let addresses else { return }
        let filtered = IrohRelayPolicy.filterDirectAddresses(addresses)
        guard !filtered.isEmpty else { return }
        lock.withLock { directAddressesByEndpointID[endpointID] = filtered }
    }

    public func directAddresses(for endpointID: String) -> [String] {
        lock.withLock { directAddressesByEndpointID[endpointID] ?? [] }
    }

    /// Binds the endpoint once and returns its id. A Mac keeps one key so it is always dialled at the same id; an
    /// iPhone or iPad only dials out and takes a fresh one each launch.
    @discardableResult
    public func start() async throws -> String {
        guard Self.isEnabled else { throw TunnelError.disabled }
        let task = lock.withLock {
            if let endpointTask { return endpointTask }
            let task = Task { try await self.bindEndpoint() }
            endpointTask = task
            return task
        }
        do {
            return try await "\(task.value.id())"
        } catch {
            lock.withLock { if endpointTask == task { endpointTask = nil } }
            throw error
        }
    }

    /// Enables or disables iroh relay/P2P connections. Disabling immediately tears down the active endpoint and
    /// stops all relay traffic.
    public func setEnabled(_ enabled: Bool) {
        guard enabled != Self.isEnabled else { return }
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        if !enabled {
            let (oldTask, oldWatches, oldMonitor, oldProxies) = lock.withLock { () -> (Task<Endpoint, Error>?, [WatchHandle], NWPathMonitor?, [DispatchSourceRead]) in
                reevaluateTask?.cancel()
                reevaluateTask = nil
                let t = endpointTask
                endpointTask = nil
                let w = endpointWatches
                endpointWatches = []
                let m = pathMonitor
                pathMonitor = nil
                lastPathSignature = nil
                let p = Array(proxies.values)
                proxies = [:]
                currentHomeRelayURL = nil
                currentDirectAddresses = []
                cachedPathByEndpointID = [:]
                incomingByLoopback = [:]
                return (t, w, m, p)
            }
            oldMonitor?.cancel()
            oldProxies.forEach { $0.cancel() }
            let handler = lock.withLock { homeRelayChangedHandler }
            handler?(nil)
            Task.detached { [peers] in
                await peers.reset()
                for watch in oldWatches { await watch.stop() }
                try? await oldTask?.value.close()
            }
            irohLog.info("iroh relay disabled")
        } else {
            irohLog.info("iroh relay enabled")
        }
        NotificationCenter.default.post(name: Self.enabledDidChangeNotification, object: nil)
    }

    private func bindEndpoint() async throws -> Endpoint {
        #if os(macOS)
        let secretKey: Data? = DeviceIdentity.irohSecretKey()
        #else
        let secretKey: Data? = nil
        #endif
        let custom = Self.customRelayURL
        let selection: IrohRelaySelection
        if let custom {
            selection = .customOnly(custom)
        } else {
            selection = await RelayProbe.selectRelays(hkRelayURL: Self.hkRelayURL)
        }
        let relayMode = try Self.makeRelayMode(for: selection)
        let endpoint = try await Endpoint.bind(options: EndpointOptions(
            preset: presetN0(),
            secretKey: secretKey,
            alpns: [Self.alpn],
            relayMode: relayMode
        ))
        let oldWatches = lock.withLock { () -> [WatchHandle] in
            activeSelection = selection
            currentHomeRelayURL = nil
            currentDirectAddresses = []
            defer { endpointWatches = [] }
            return endpointWatches
        }
        for watch in oldWatches { await watch.stop() }
        attachEndpointWatchers(to: endpoint)

        Task { await self.acceptLoop(endpoint) }
        irohLog.info("iroh endpoint \(endpoint.id(), privacy: .public) bound (relays: \(String(describing: selection), privacy: .public))")
        Task {
            await endpoint.online()
            self.updateLocalAddr(endpoint.addr())
        }
        return endpoint
    }

    private static func makeRelayMode(for selection: IrohRelaySelection) throws -> RelayMode {
        switch selection {
        case let .customOnly(url):
            let relays = RelayMap.empty()
            // Port 7842 is iroh-relay's default for address discovery: a relay without it only loses that.
            try relays.insert(config: RelayConfig(url: url.absoluteString, quicPort: Self.relayQUICPort))
            return RelayMode.custom(map: relays)
        case .n0Only:
            return RelayMode.defaultMode()
        case let .hkOnly(url):
            let relays = RelayMap.empty()
            try relays.insert(config: RelayConfig(url: url.absoluteString, quicPort: Self.relayQUICPort))
            return RelayMode.custom(map: relays)
        case let .n0WithHK(url):
            let relays = RelayMode.defaultMode().relayMap()
            try relays.insert(config: RelayConfig(url: url.absoluteString, quicPort: Self.relayQUICPort))
            return RelayMode.custom(map: relays)
        }
    }

    private func attachEndpointWatchers(to endpoint: Endpoint) {
        let addrWatch = endpoint.watchAddr(callback: AddrWatcherBridge { [weak self] addr in
            self?.updateLocalAddr(addr)
        })
        // Use Apple's event-driven NWPathMonitor instead of iroh-ffi's watchNetworkChange
        // (iroh-ffi 1.2.0's spawn_network_change_watch busy-loops and burns ~50-100% of a core while idle).
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self, weak endpoint] path in
            guard let self, let endpoint else { return }
            let ifaces = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            let sig = "\(path.status)|\(ifaces)|\(path.isExpensive)|\(path.isConstrained)"
            let changed: Bool = self.lock.withLock {
                defer { self.lastPathSignature = sig }
                // Ignore the initial path delivery right after bindEndpoint() already probed relays.
                guard let previous = self.lastPathSignature else { return false }
                return previous != sig
            }
            guard changed else { return }
            self.scheduleRelayReevaluation(for: endpoint)
        }
        let oldMonitor = lock.withLock { () -> NWPathMonitor? in
            endpointWatches = [addrWatch]
            let prev = pathMonitor
            pathMonitor = monitor
            lastPathSignature = nil
            return prev
        }
        oldMonitor?.cancel()
        monitor.start(queue: DispatchQueue(label: "com.jerrychaox.neosei.iroh.netpath", qos: .utility))
    }

    private func updateLocalAddr(_ addr: EndpointAddr) {
        let normalized = IrohRelayPolicy.normalizedRelayURL(addr.relayUrl())
        let direct = IrohRelayPolicy.filterDirectAddresses(addr.directAddresses()).sorted()
        let (relayChanged, handler): (Bool, (@Sendable (String?) -> Void)?) = lock.withLock {
            let rChanged = normalized != currentHomeRelayURL
            let dChanged = direct != currentDirectAddresses
            guard rChanged || dChanged else { return (false, nil) }
            currentHomeRelayURL = normalized
            currentDirectAddresses = direct
            return (rChanged, homeRelayChangedHandler)
        }
        if relayChanged, let normalized {
            irohLog.info("iroh home relay \(normalized, privacy: .public)")
        }
        handler?(normalized)
    }

    /// Re-probes n0 vs HK after a network/VPN transition and updates the live endpoint's RelayMap without dropping connections.
    private func scheduleRelayReevaluation(for endpoint: Endpoint) {
        guard Self.customRelayURL == nil else { return }
        lock.withLock {
            reevaluateTask?.cancel()
            reevaluateTask = Task { [weak self, weak endpoint] in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled, let self, let endpoint, Self.customRelayURL == nil, !endpoint.isClosed() else { return }
                let next = await RelayProbe.selectRelays(hkRelayURL: Self.hkRelayURL)
                guard !Task.isCancelled, Self.customRelayURL == nil, !endpoint.isClosed() else { return }
                let previous = self.lock.withLock { self.activeSelection }
                guard next != previous else { return }
                await self.applyLiveRelaySelection(next, previous: previous, on: endpoint)
            }
        }
    }

    private func applyLiveRelaySelection(_ next: IrohRelaySelection, previous: IrohRelaySelection, on endpoint: Endpoint) async {
        let n0Configs = IrohRelayPolicy.n0ProductionRelayConfigs()
        let hkConfig = RelayConfig(url: Self.hkRelayURL.absoluteString, quicPort: Self.relayQUICPort)

        // Always insert new relays before removing old ones so the map is never temporarily empty.
        switch next {
        case .n0Only:
            for config in n0Configs { try? await endpoint.insertRelay(config: config) }
            _ = try? await endpoint.removeRelay(url: Self.hkRelayURL.absoluteString)
        case .hkOnly:
            try? await endpoint.insertRelay(config: hkConfig)
            for config in n0Configs { _ = try? await endpoint.removeRelay(url: config.url) }
        case .n0WithHK:
            for config in n0Configs { try? await endpoint.insertRelay(config: config) }
            try? await endpoint.insertRelay(config: hkConfig)
        case .customOnly:
            return
        }
        lock.withLock { activeSelection = next }
        irohLog.info("iroh relays updated \(String(describing: previous), privacy: .public) -> \(String(describing: next), privacy: .public)")
    }

    /// Moves to another relay (nil: automatic). Connections on the old endpoint end and are dialled again; a Mac
    /// keeps its id, being bound to the same key.
    public func setRelay(_ url: URL?) {
        guard url != Self.customRelayURL else { return }
        UserDefaults.standard.set(url, forKey: Self.relayURLKey)
        // The new endpoint takes the old one's place at once, so quitting mid-way still closes the old one first.
        let rebound = lock.withLock { () -> Bool in
            reevaluateTask?.cancel()
            reevaluateTask = nil
            cachedPathByEndpointID = [:]
            guard let old = endpointTask else { return false }
            endpointTask = Task {
                await peers.reset()
                try? await old.value.close()
                return try await self.bindEndpoint()
            }
            return true
        }
        if rebound { Task { _ = try? await start() } }
    }

    /// Tells connected peers this end is gone, so they redial at once rather than after the idle timeout (~30 s).
    /// Waits up to a second, for the app quitting.
    public func closeBlocking() {
        let (task, watches, oldMonitor) = lock.withLock { () -> (Task<Endpoint, Error>?, [WatchHandle], NWPathMonitor?) in
            reevaluateTask?.cancel()
            reevaluateTask = nil
            let m = pathMonitor
            pathMonitor = nil
            lastPathSignature = nil
            defer { endpointWatches = [] }
            return (endpointTask, endpointWatches, m)
        }
        oldMonitor?.cancel()
        guard let task else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            for watch in watches { await watch.stop() }
            try? await task.value.close()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
    }

    /// Ports on this Mac that peers may reach; none until hosting starts.
    public func serve(ports: Set<UInt16>) {
        lock.withLock { servedPorts = ports }
    }

    // MARK: Host-side path inspection

    /// Current path info for an incoming client connection arriving via `IrohTunnel`'s loopback forwarder.
    /// Returns `nil` when `localEndpoint` does not belong to an iroh tunnel (e.g. LAN, USB, Tailscale).
    public func incomingPath(forLocalEndpoint localEndpoint: String?) -> IrohPathInfo? {
        guard let localEndpoint,
              let entry = lock.withLock({ incomingByLoopback[localEndpoint] }) else { return nil }
        return IrohPathInfo.classify(paths: entry.connection.paths())
    }

    /// Observes live path transitions (Relay <-> Direct) for an incoming iroh client connection.
    /// Returns `nil` when `localEndpoint` does not belong to an iroh tunnel.
    public func watchIncomingPath(
        forLocalEndpoint localEndpoint: String?,
        onChange: @escaping @Sendable (IrohPathInfo) -> Void
    ) -> IrohPathWatch? {
        guard let localEndpoint,
              let entry = lock.withLock({ incomingByLoopback[localEndpoint] }) else { return nil }
        let initial = IrohPathInfo.classify(paths: entry.connection.paths())
        onChange(initial)
        let handle = entry.connection.watchPaths(callback: PathWatcherBridge { paths in
            onChange(IrohPathInfo.classify(paths: paths))
        })
        return IrohPathWatch(handle: handle)
    }

    // MARK: Dialling

    /// Opens a `127.0.0.1` forwarder to `port` on the Mac at `endpointID`, the way `EmbeddedTailscale.openProxy`
    /// does over Tailscale. The QUIC connection is made on the first loopback connection and shared after that.
    public func openProxy(endpointID: String, port: UInt16, relayHint: String? = nil) -> UInt16? {
        guard Self.isEnabled else { return nil }
        if let relayHint { rememberRelayHint(relayHint, for: endpointID) }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in.loopback(port: 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, len) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        guard bound, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd)
            return nil
        }
        let localPort = UInt16(bigEndian: addr.sin_port)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        let proxyID = ObjectIdentifier(source)
        source.setEventHandler { [weak self] in
            while case let client = accept(fd, nil, nil), client >= 0 {
                Socket.prepare(client)
                Task {
                    guard let self else { close(client); return }
                    await self.forward(client, to: endpointID, port: port, whileOpen: {
                        self.lock.withLock { self.proxies[localPort].map(ObjectIdentifier.init) == proxyID }
                    })
                }
            }
        }
        source.setCancelHandler { close(fd) }
        lock.withLock { proxies[localPort] = source }
        source.resume()
        return localPort
    }

    public func closeProxy(_ localPort: UInt16) {
        lock.withLock { proxies.removeValue(forKey: localPort) }?.cancel()
    }

    /// A failed end-to-end probe supersedes QUIC's local closeReason, which can lag a
    /// lost NAT mapping by tens of seconds. Other streams keep their own references.
    public func invalidateConnection(to endpointID: String) async {
        await peers.invalidate(endpointID)
        updateCachedPath(nil, for: endpointID)
    }

    /// Last known selected path (Direct vs Relay) for a dialled peer, readable synchronously by route racers.
    public func cachedPath(to endpointID: String) -> IrohPathInfo? {
        lock.withLock { cachedPathByEndpointID[endpointID] }
    }

    private func updateCachedPath(_ info: IrohPathInfo?, for endpointID: String) {
        lock.withLock { cachedPathByEndpointID[endpointID] = info }
    }

    /// How the connection to a Mac runs right now: `direct` or `relay`, with its round trip.
    public func path(to endpointID: String) async -> (relayed: Bool, rttMs: UInt64)? {
        guard let connection = await peers.established(endpointID) else {
            updateCachedPath(nil, for: endpointID)
            return nil
        }
        let info = IrohPathInfo.classify(paths: connection.paths())
        updateCachedPath(info, for: endpointID)
        guard let selected = connection.paths().first(where: \.isSelected) else { return nil }
        return (selected.isRelay, selected.rttMs)
    }

    private func forward(_ client: Int32, to endpointID: String, port: UInt16,
                         whileOpen: @escaping @Sendable () -> Bool) async {
        // A connection to a Mac that has since restarted still looks open until it times out; only the missing
        // answer gives it away, so drop it and dial once more.
        for attempt in 0..<2 {
            guard whileOpen() else { break }
            var connection: Connection?
            do {
                let ep = try await endpoint()
                let (hint, directAddrs, selection) = lock.withLock {
                    (relayHintsByEndpointID[endpointID], directAddressesByEndpointID[endpointID] ?? [], activeSelection)
                }
                let dialled = try await peers.connection(
                    to: endpointID,
                    via: ep,
                    customRelayURL: Self.customRelayURL,
                    peerRelayHint: hint,
                    peerDirectAddresses: directAddrs,
                    localSelection: selection
                )
                connection = dialled
                guard whileOpen() else { break }
                updateCachedPath(IrohPathInfo.classify(paths: dialled.paths()), for: endpointID)
                if let discoveredRelay = await ep.remoteAddr(id: dialled.remoteId())?.relayUrl() {
                    rememberRelayHint(discoveredRelay, for: endpointID)
                }
                let (stream, answer) = try await Self.within(seconds: 3, abandon: { await Self.abandon($0.0) }) {
                    let stream = try await dialled.openBi()
                    do {
                        // A delayed media dial from a discarded attempt would otherwise
                        // reach the host and evict the new media socket.
                        guard !Task.isCancelled, whileOpen() else { throw CancellationError() }
                        try await stream.send().writeAll(buf: Data([UInt8(port >> 8), UInt8(port & 0xFF)]))
                        return (stream, try await stream.recv().readExact(size: 1).first)
                    } catch {
                        await Self.abandon(stream)
                        throw error
                    }
                }
                guard answer == Self.reached, whileOpen() else {
                    await Self.abandon(stream)
                    break
                }
                await Splice.run(fd: client, stream: stream)
                close(client)
                return
            } catch {
                guard whileOpen() else { break }
                irohLog.error("iroh dial \(endpointID.prefix(10), privacy: .public):\(port) failed: \(error.localizedDescription, privacy: .public)")
                if attempt == 0, let connection {
                    await peers.drop(connection, of: endpointID)
                    updateCachedPath(nil, for: endpointID)
                }
            }
        }
        close(client)
    }

    private func endpoint() async throws -> Endpoint {
        if let task = lock.withLock({ endpointTask }) { return try await task.value }
        try await start()
        return try await endpoint()
    }

    // MARK: Serving

    /// The Mac's one-byte answer to a stream's port.
    private static let reached: UInt8 = 1
    private static let refused: UInt8 = 0
    /// Anyone who knows this Mac's id can open streams before any authentication, so how many it holds is capped:
    /// one who fills them shuts others out until authentication times out, but can't stall the Mac.
    private static let maxStreams = 32

    private static func abandon(_ stream: BiStream) async {
        try? await stream.send().reset(errorCode: 1)
        try? await stream.recv().stop(errorCode: 1)
    }

    /// Gives up on `operation` after `seconds`, leaving it to finish on its own (an iroh call can't be cancelled);
    /// what it returns that late goes to `abandon`.
    private static func within<T: Sendable>(
        seconds: Double,
        abandon: @escaping @Sendable (T) async -> Void,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            let work = Task {
                do {
                    let value = try await operation()
                    if !once.resume(.success(value)) { await abandon(value) }
                } catch {
                    once.resume(.failure(error))
                }
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                if once.resume(.failure(CancellationError())) { work.cancel() }
            }
        }
    }

    private func acceptLoop(_ endpoint: Endpoint) async {
        while let incoming = await endpoint.acceptNext() {
            Task {
                do {
                    let connection = try await incoming.accept().connect()
                    try connection.setMaxConcurrentBiStreams(count: 8)
                    irohLog.info("iroh peer \(connection.remoteId().fmtShort(), privacy: .public) connected")
                    while true {
                        let stream = try await connection.acceptBi()
                        Task { await self.serve(stream, on: connection) }
                    }
                } catch {
                    irohLog.info("iroh peer gone: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    private func serve(_ stream: BiStream, on connection: Connection) async {
        guard let header = try? await stream.recv().readExact(size: 2), header.count == 2 else { return }
        let port = UInt16(header[header.startIndex]) << 8 | UInt16(header[header.startIndex + 1])
        let admitted = lock.withLock {
            guard servedPorts.contains(port), streams < Self.maxStreams else { return false }
            streams += 1
            return true
        }
        guard admitted else {
            try? await stream.send().writeAll(buf: Data([Self.refused]))
            try? await stream.send().finish()
            return
        }
        defer { lock.withLock { streams -= 1 } }
        guard let (fd, localEndpoint) = Socket.connectLoopback(port: port) else {
            try? await stream.send().writeAll(buf: Data([Self.refused]))
            try? await stream.send().finish()
            return
        }
        let token = UUID()
        lock.withLock {
            incomingByLoopback[localEndpoint] = IncomingPeerEntry(token: token, connection: connection)
        }
        defer {
            // Unregister before closing `fd` so a reused ephemeral port can never inherit this entry.
            lock.withLock {
                if incomingByLoopback[localEndpoint]?.token == token {
                    incomingByLoopback.removeValue(forKey: localEndpoint)
                }
            }
            close(fd)
        }
        guard (try? await stream.send().writeAll(buf: Data([Self.reached]))) != nil else {
            return
        }
        await Splice.run(fd: fd, stream: stream)
    }
}

// MARK: - Relay Probe

private enum RelayProbe {
    private static let totalBudgetSeconds: Double = 1.6
    private static let hkGraceAfterResponseSeconds: Double = 0.55

    private struct Sample: Sendable {
        let isHK: Bool
        let rttMs: Double?
        let isFakeIP: Bool
    }

    /// Probes n0's runtime production relays and HK in parallel (`GET /ping`), exiting early as soon as a fast n0
    /// relay answers so US/EU/fast-APAC startup adds only ~25–80 ms. When a Fake-IP TUN proxy (`198.18.0.0/15`,
    /// e.g. Clash/Surge/Shadowrocket) intercepts DNS/routing, proxy-distorted n0 RTTs are never allowed to strip HK.
    static func selectRelays(hkRelayURL: URL) async -> IrohRelaySelection {
        let n0URLs = IrohRelayPolicy.n0ProductionRelayConfigs().map(\.url)
        let targets: [(url: URL, isHK: Bool)] = n0URLs.compactMap { raw in
            IrohRelayPolicy.probeURL(for: raw).map { ($0, false) }
        } + (IrohRelayPolicy.probeURL(for: hkRelayURL.absoluteString).map { [($0, true)] } ?? [])

        guard !targets.isEmpty else { return .n0WithHK(hkRelayURL) }

        let initialFakeIP = IrohRelayPolicy.hasFakeIPInterface()

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = totalBudgetSeconds
        config.waitsForConnectivity = false
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let collector = ProbeMetricsDelegate()
        let session = URLSession(configuration: config, delegate: collector, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        return await withTaskGroup(of: Sample.self) { group in
            for target in targets {
                group.addTask {
                    let result = await probe(url: target.url, session: session, collector: collector)
                    return Sample(isHK: target.isHK, rttMs: result.rttMs, isFakeIP: result.isFakeIP)
                }
            }

            var n0RTTs: [Double] = []
            var hkRTT: Double?
            var sawFakeIP = initialFakeIP
            var graceTask: Task<Void, Never>?

            for await sample in group {
                if sample.isFakeIP { sawFakeIP = true }
                if sample.isHK {
                    hkRTT = sample.rttMs
                    // If Fake-IP TUN is active and we already have both HK and an n0 sample, we can finish early.
                    if sawFakeIP, hkRTT != nil, !n0RTTs.isEmpty {
                        graceTask?.cancel()
                        group.cancelAll()
                        break
                    }
                    // If HK answered fast while n0 probes may be blackholed, cap how long we wait for n0.
                    if let rtt = sample.rttMs, rtt <= IrohRelayPolicy.n0FastThresholdMs, n0RTTs.isEmpty {
                        graceTask = Task {
                            try? await Task.sleep(for: .seconds(hkGraceAfterResponseSeconds))
                            if !Task.isCancelled { session.invalidateAndCancel() }
                        }
                    }
                } else if let rtt = sample.rttMs {
                    n0RTTs.append(rtt)
                    if sawFakeIP {
                        // Under Fake-IP TUN, wait for HK instead of early-exiting on a proxy-accelerated n0 probe.
                        if hkRTT != nil {
                            graceTask?.cancel()
                            group.cancelAll()
                            break
                        }
                    } else if rtt <= IrohRelayPolicy.n0FastThresholdMs {
                        graceTask?.cancel()
                        group.cancelAll()
                        return .n0Only
                    }
                }
            }
            graceTask?.cancel()
            let selection = IrohRelayPolicy.select(
                customRelayURL: nil,
                n0RTTsMs: n0RTTs,
                hkRTTMs: hkRTT,
                hkRelayURL: hkRelayURL,
                isFakeIPProxied: sawFakeIP
            )
            if sawFakeIP {
                irohLog.info("iroh probe detected Fake-IP TUN (198.18.0.0/15); selected \(String(describing: selection), privacy: .public)")
            }
            return selection
        }
    }

    private static func probe(url: URL, session: URLSession, collector: ProbeMetricsDelegate) async -> (rttMs: Double?, isFakeIP: Bool) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 1.5
        let startedAt = ContinuousClock.now
        do {
            let (_, response) = try await session.data(for: request)
            let metrics = collector.takeMetrics(for: url)
            let isFakeIP = IrohRelayPolicy.isFakeIP(metrics?.remoteAddress)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return (nil, isFakeIP)
            }
            if let measured = metrics?.rttMs {
                return (measured, isFakeIP)
            }
            let elapsed = ContinuousClock.now - startedAt
            let totalMs = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
            return (totalMs / 3.0, isFakeIP)
        } catch {
            let metrics = collector.takeMetrics(for: url)
            return (nil, IrohRelayPolicy.isFakeIP(metrics?.remoteAddress))
        }
    }
}

private final class ProbeMetricsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    struct Metrics: Sendable {
        let rttMs: Double?
        let remoteAddress: String?
    }

    private let lock = NSLock()
    private var metricsByURL: [URL: Metrics] = [:]

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let url = task.originalRequest?.url, let tx = metrics.transactionMetrics.last else { return }
        let rttSeconds: TimeInterval?
        if let reqEnd = tx.requestEndDate ?? tx.requestStartDate, let respStart = tx.responseStartDate, respStart >= reqEnd {
            rttSeconds = respStart.timeIntervalSince(reqEnd)
        } else if let connStart = tx.connectStartDate, let connEnd = tx.connectEndDate, connEnd >= connStart {
            rttSeconds = connEnd.timeIntervalSince(connStart)
        } else {
            rttSeconds = nil
        }
        let validRTTMs: Double? = if let rttSeconds, rttSeconds.isFinite, rttSeconds >= 0 {
            rttSeconds * 1000
        } else {
            nil
        }
        let entry = Metrics(rttMs: validRTTMs, remoteAddress: tx.remoteAddress)
        lock.withLock { metricsByURL[url] = entry }
    }

    func takeMetrics(for url: URL) -> Metrics? {
        lock.withLock { metricsByURL.removeValue(forKey: url) }
    }
}

// MARK: - Watcher Bridges

private final class PathWatcherBridge: PathChangeCallback, @unchecked Sendable {
    private let handler: @Sendable ([PathSnapshot]) -> Void
    init(_ handler: @escaping @Sendable ([PathSnapshot]) -> Void) { self.handler = handler }
    func onChange(paths: [PathSnapshot]) async throws { handler(paths) }
}

private final class AddrWatcherBridge: AddrChangeCallback, @unchecked Sendable {
    private let handler: @Sendable (EndpointAddr) -> Void
    init(_ handler: @escaping @Sendable (EndpointAddr) -> Void) { self.handler = handler }
    func onChange(addr: EndpointAddr) async throws { handler(addr) }
}

/// One QUIC connection per Mac, shared by every stream to it and redialled once it has closed.
actor IrohPeers {
    private var dials: [String: Task<Connection, Error>] = [:]
    private var connections: [String: Connection] = [:]

    /// A small receive window keeps a slow path from queueing seconds of video in flight: the Mac's media socket
    /// backs up instead, and it sheds frames as it does on a slow LAN.
    private static let receiveWindow: UInt64 = 512 * 1024

    func connection(
        to endpointID: String,
        via endpoint: Endpoint,
        customRelayURL: URL?,
        peerRelayHint: String?,
        peerDirectAddresses: [String],
        localSelection: IrohRelaySelection
    ) async throws -> Connection {
        try await connection(to: endpointID) {
            let id = try EndpointId.fromString(s: endpointID)
            let initialHint = IrohRelayPolicy.dialRelayHint(
                customRelayURL: customRelayURL,
                peerRelayHint: peerRelayHint,
                localSelection: localSelection
            )
            let alpn = Data("neosei/tunnel/1".utf8)
            let connection: Connection
            do {
                connection = try await endpoint.connect(
                    addr: EndpointAddr(id: id, relayUrl: initialHint, addresses: peerDirectAddresses),
                    alpn: alpn
                )
            } catch {
                guard IrohRelayPolicy.shouldFallbackToDiscovery(
                    customRelayURL: customRelayURL,
                    initialRelayHint: initialHint
                ) else {
                    throw error
                }
                irohLog.info("iroh dial via hint \(initialHint ?? "-", privacy: .public) failed; falling back to n0 discovery")
                connection = try await endpoint.connect(
                    addr: EndpointAddr(id: id, relayUrl: nil, addresses: peerDirectAddresses),
                    alpn: alpn
                )
            }
            try? connection.setReceiveWindow(count: Self.receiveWindow)
            return connection
        }
    }

    func connection(to endpointID: String, dial: @escaping @Sendable () async throws -> Connection) async throws -> Connection {
        if let connection = established(endpointID) { return connection }
        let task = dials[endpointID] ?? Task(operation: dial)
        dials[endpointID] = task
        defer { if dials[endpointID] == task { dials[endpointID] = nil } }
        let connection = try await task.value
        // The FFI dial can finish after reset or invalidation. Never let a late waiter
        // publish it over the replacement connection or reopen it after a drop.
        if dials[endpointID] == task {
            connections[endpointID] = connection
        } else if connections[endpointID] !== connection {
            throw CancellationError()
        }
        return connection
    }

    func invalidate(_ endpointID: String) {
        dials[endpointID] = nil
        connections[endpointID] = nil
    }

    func reset() {
        dials = [:]
        connections = [:]
    }

    func established(_ endpointID: String) -> Connection? {
        guard let connection = connections[endpointID], connection.closeReason() == nil else { return nil }
        return connection
    }

    /// Stops handing out `connection` for new streams, unless a newer one has already replaced it. It isn't
    /// closed: streams still running on it carry on, and a dead one ends at its idle timeout.
    func drop(_ connection: Connection, of endpointID: String) {
        if connections[endpointID]?.stableId() == connection.stableId() { connections[endpointID] = nil }
    }
}

/// Resumes a continuation once, whichever of several tasks gets there first.
private final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    /// False when another task got there first.
    @discardableResult
    func resume(_ result: Result<T, Error>) -> Bool {
        guard let continuation = lock.withLock({
            defer { continuation = nil }
            return continuation
        }) else { return false }
        continuation.resume(with: result)
        return true
    }
}

/// Copies both ways between a loopback socket and a QUIC stream until both directions have ended.
private enum Splice {
    static func run(fd: Int32, stream: BiStream) async {
        let send = stream.send()
        let recv = stream.recv()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                while true {
                    guard let data = await Socket.read(fd) else {
                        try? await send.reset(errorCode: 1)
                        return
                    }
                    if data.isEmpty { break }
                    do { try await send.writeAll(buf: data) } catch {
                        shutdown(fd, SHUT_RDWR)
                        return
                    }
                }
                try? await send.finish()
            }
            group.addTask {
                do {
                    while case let data = try await recv.read(sizeLimit: 64 * 1024), !data.isEmpty {
                        guard await Socket.write(fd, data) else {
                            try? await recv.stop(errorCode: 0)
                            shutdown(fd, SHUT_RDWR)
                            return
                        }
                    }
                    shutdown(fd, SHUT_WR)
                } catch {
                    shutdown(fd, SHUT_RDWR)
                }
            }
        }
    }
}

private enum Socket {
    private static let io = DispatchQueue(label: "com.neosei.iroh.io", qos: .userInitiated, attributes: .concurrent)

    static func prepare(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
    }

    static func connectLoopback(port: UInt16) -> (fd: Int32, localEndpoint: String)? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        prepare(fd)
        // A small receive buffer lets the media server see a slow tunnel as its own socket backing up.
        var buffer: Int32 = 128 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in.loopback(port: port)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok else {
            close(fd)
            return nil
        }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotLocal = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len) == 0
            }
        }
        guard gotLocal else {
            close(fd)
            return nil
        }
        let localPort = UInt16(bigEndian: local.sin_port)
        return (fd, "127.0.0.1:\(localPort)")
    }

    /// Nil on error, empty at end of stream.
    static func read(_ fd: Int32) async -> Data? {
        await withCheckedContinuation { continuation in
            io.async {
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                let n = Darwin.read(fd, &buffer, buffer.count)
                continuation.resume(returning: n < 0 ? nil : Data(buffer.prefix(n)))
            }
        }
    }

    static func write(_ fd: Int32, _ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            io.async {
                let ok = data.withUnsafeBytes { raw in
                    var offset = 0
                    while offset < raw.count {
                        let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                        if n <= 0 { return false }
                        offset += n
                    }
                    return true
                }
                continuation.resume(returning: ok)
            }
        }
    }
}

private extension sockaddr_in {
    static func loopback(port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return addr
    }
}
