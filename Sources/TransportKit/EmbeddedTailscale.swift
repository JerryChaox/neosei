import CNeoseiTailscale
import Darwin
import Foundation
import Observation
import SharedCore

public struct TailscalePeer: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let hostName: String
    public let dnsName: String
    public let ip: String
    public let online: Bool
    public let sameUser: Bool
    public let os: String

    /// True if this peer is a Mac running Neosei's built-in Tailscale node (`neosei-*`).
    public var isNeoseiHost: Bool {
        let lower = hostName.lowercased()
        return lower.hasPrefix("neosei-") && os.lowercased() != "ios"
    }

    public var displayName: String {
        if hostName.lowercased().hasPrefix("neosei-") {
            return String(hostName.dropFirst("neosei-".count))
        }
        return hostName
    }
}

private struct RawTSStatus: Codable {
    let state: String
    let authURL: String?
    let selfIP: String?
    let hostName: String?
    let loginName: String?
    let error: String?
    let peers: [TailscalePeer]
}

/// Embedded userspace Tailscale (`tsnet`) node running inside Neosei's own process.
/// Never claims the OS VPN slot (coexists cleanly with Clash / Surge / Shadowrocket on iOS & macOS).
@MainActor
@Observable
public final class EmbeddedTailscale {
    public enum State: Equatable, Sendable {
        case stopped
        case starting
        case needsLogin(URL)
        case running(ip: String, loginName: String)
        case error(String)
    }

    public static let shared = EmbeddedTailscale()

    public private(set) var state: State = .stopped
    public private(set) var peers: [TailscalePeer] = []
    public private(set) var selfIP: String? {
        didSet {
            if selfIP != oldValue { onSelfIPChanged?(selfIP) }
        }
    }
    public private(set) var loginName: String?
    public var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
        }
    }

    @ObservationIgnored public var onSelfIPChanged: (@MainActor (String?) -> Void)?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var pollingPaused = false
    @ObservationIgnored private var startingSince: Date?
    /// Bumped by every start / stop, so a status read that was already in flight can't overwrite the new state.
    @ObservationIgnored private var generation = 0
    /// Every blocking bridge call runs here, in order. A start issued while a stop or logout is still tearing
    /// the node down would otherwise find it "already running" and be dropped; a status read would see the
    /// node as it was before the call just issued.
    private nonisolated static let bridgeQueue = DispatchQueue(label: "com.neosei.tsnet.bridge", qos: .utility)
    /// The coordination server: nil is Tailscale's own, otherwise one the user runs, such as Headscale.
    public private(set) var controlURL: URL? = UserDefaults.standard.url(forKey: EmbeddedTailscale.controlURLKey)
    @ObservationIgnored private let appSupportDir: URL
    /// What the node was last started as, so a change of server can restart it the same way.
    @ObservationIgnored private var lastLaunch: (hostname: String, hostMode: Bool)?
    @ObservationIgnored private static let enabledKey = "neosei.embeddedTailscale.enabled"
    @ObservationIgnored private static let controlURLKey = "neosei.embeddedTailscale.controlURL"

    /// Each server keeps its own sign-in, so trying another and coming back doesn't log out of the first.
    private var stateDir: URL {
        guard let controlURL, let host = controlURL.host() else {
            return appSupportDir.appending(path: "Neosei/tsnet", directoryHint: .isDirectory)
        }
        let server = controlURL.port.map { "\(host):\($0)" } ?? host
        let name = String(server.lowercased().map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
        return appSupportDir.appending(path: "Neosei/tsnet-\(name)", directoryHint: .isDirectory)
    }

    public var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    /// Online Neosei Mac peers discovered automatically on the embedded Tailnet.
    public var neoseiMacPeers: [TailscalePeer] {
        peers.filter { $0.isNeoseiHost && $0.online }
    }

    /// All online macOS peers on the embedded Tailnet (including system Tailscale Macs like Mac mini).
    public var onlineMacPeers: [TailscalePeer] {
        peers.filter {
            let os = $0.os.lowercased()
            return $0.online && (os == "macos" || os == "darwin")
        }
    }

    /// Returns true if `host` is a Tailscale CGNAT IPv4 (`100.64.0.0/10`), Tailscale IPv6 (`fd7a:115c:a1e0::/48`), or `.ts.net` name.
    public nonisolated static func isTailscaleAddress(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower.hasSuffix(".ts.net") || lower.hasPrefix("fd7a:115c:a1e0:") {
            return true
        }
        let parts = lower.split(separator: ".")
        if parts.count == 4, parts[0] == "100", let second = Int(parts[1]), (64...127).contains(second) {
            return true
        }
        return false
    }

    /// Active system Tailscale IPv4 addresses bound to OS interfaces (e.g. macOS/iOS Tailscale VPN `utun*`).
    public nonisolated static func systemTailscaleIPv4s() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var ips: [String] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0
            if isUp, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
               let ip = numericHost(addr), isTailscaleAddress(ip), !ips.contains(ip) {
                ips.append(ip)
            }
            ptr = current.pointee.ifa_next
        }
        return ips
    }

    /// True when the OS currently has an active system Tailscale interface (IPv4 `100.64.0.0/10` or IPv6 `fd7a:115c:a1e0::/48`).
    public nonisolated static func hasSystemTailscaleInterface() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0
            if isUp, let addr = current.pointee.ifa_addr {
                let family = addr.pointee.sa_family
                if (family == UInt8(AF_INET) || family == UInt8(AF_INET6)),
                   let raw = numericHost(addr) {
                    let ip = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
                    if isTailscaleAddress(ip) {
                        return true
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return false
    }

    /// True if `host` matches a known peer IP or DNS name on the embedded `tsnet` tailnet.
    public func hasPeer(forHost host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !normalized.isEmpty else { return false }
        return peers.contains { peer in
            if peer.ip.lowercased() == normalized { return true }
            let dns = peer.dnsName.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return !dns.isEmpty && dns == normalized
        }
    }

    private nonisolated static func numericHost(_ addr: UnsafePointer<sockaddr>) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Returns true if `host` is a private LAN address (RFC 1918, `.local`, link-local, or loopback).
    public nonisolated static func isPrivateLANAddress(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower.hasSuffix(".local") || lower.hasPrefix("fe80:") || lower == "localhost" || lower == "::1" {
            return true
        }
        let parts = lower.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 || parts[0] == 127 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if parts[0] == 169 && parts[1] == 254 { return true }
        return false
    }

    private init() {
        appSupportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // Off by default so users can connect via LAN or existing system/Clash Tailscale with zero extra nodes.
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    public func start(hostname: String, hostMode: Bool) {
        launch(hostname: hostname, hostMode: hostMode, stoppingFirst: false)
    }

    public func requestLogin() {
        Self.bridgeQueue.async { neosei_ts_login() }
        Task { await refreshNow() }
    }

    public func restart(hostname: String, hostMode: Bool) {
        launch(hostname: hostname, hostMode: hostMode, stoppingFirst: true)
    }

    /// Switches to another coordination server (nil: Tailscale's own), restarting the node if it is on.
    public func setControlURL(_ url: URL?) {
        guard url != controlURL else { return }
        controlURL = url
        UserDefaults.standard.set(url, forKey: Self.controlURLKey)
        if (isEnabled || state != .stopped), let lastLaunch {
            restart(hostname: lastLaunch.hostname, hostMode: lastLaunch.hostMode)
        }
    }

    private func launch(hostname: String, hostMode: Bool, stoppingFirst: Bool) {
        lastLaunch = (hostname, hostMode)
        let sanitized = Self.sanitizeHostname(hostname)
        let dirPath = stateDir.path
        let control = controlURL?.absoluteString ?? ""
        isEnabled = true
        generation &+= 1
        state = .starting
        startingSince = Date()
        Self.bridgeQueue.async {
            if stoppingFirst { neosei_ts_stop() }
            dirPath.withCString { dirPtr in
                sanitized.withCString { hostPtr in
                    control.withCString { controlPtr in
                        _ = neosei_ts_start(
                            UnsafeMutablePointer(mutating: dirPtr),
                            UnsafeMutablePointer(mutating: hostPtr),
                            UnsafeMutablePointer(mutating: controlPtr),
                            hostMode ? 1 : 0,
                            NeoseiProtocol.defaultControlPort,
                            NeoseiProtocol.defaultMediaPort
                        )
                    }
                }
            }
        }
        startPolling()
    }

    public func setPollingPaused(_ paused: Bool) {
        guard paused != pollingPaused else { return }
        pollingPaused = paused
        if paused {
            pollTask?.cancel()
            pollTask = nil
        } else if isEnabled || state != .stopped {
            startPolling()
        }
    }

    public func stop() {
        Self.bridgeQueue.async { neosei_ts_stop() }
        markStopped()
    }

    public func logout() {
        let dirPath = stateDir.path
        Self.bridgeQueue.async {
            dirPath.withCString { ptr in
                neosei_ts_logout(UnsafeMutablePointer(mutating: ptr))
            }
        }
        markStopped()
    }

    private func markStopped() {
        isEnabled = false
        pollTask?.cancel()
        pollTask = nil
        generation &+= 1
        startingSince = nil
        state = .stopped
        peers = []
        selfIP = nil
        loginName = nil
    }

    /// Opens a local loopback TCP forwarder that dials `targetIP:targetPort` through the embedded WireGuard tunnel.
    /// Returns the local port on `127.0.0.1` (0/nil if embedded Tailscale is not running).
    public nonisolated static func openProxy(targetIP: String, targetPort: UInt16) -> UInt16? {
        let localPort = targetIP.withCString { ptr in
            neosei_ts_open_proxy(UnsafeMutablePointer(mutating: ptr), targetPort)
        }
        return localPort > 0 ? localPort : nil
    }

    public nonisolated static func closeProxy(_ localPort: UInt16) {
        neosei_ts_close_proxy(localPort)
    }

    /// Checks whether a local forwarded connection (`127.0.0.1:<port>`) came from a verified same-user Tailscale peer.
    public nonisolated static func isTrustedLocalEndpoint(_ endpoint: String) -> Bool {
        endpoint.withCString { ptr in
            neosei_ts_is_trusted_local_addr(UnsafeMutablePointer(mutating: ptr)) != 0
        }
    }

    public func refreshNow() async {
        let generation = generation
        let raw: RawTSStatus? = await withCheckedContinuation { continuation in
            Self.bridgeQueue.async {
                guard let cstr = neosei_ts_status_json() else { return continuation.resume(returning: nil) }
                defer { neosei_ts_free_string(cstr) }
                let data = Data(String(cString: cstr).utf8)
                continuation.resume(returning: try? JSONDecoder().decode(RawTSStatus.self, from: data))
            }
        }

        // Read before a start / stop that has happened since: applying it would resurrect the old state.
        guard let raw, generation == self.generation else { return }
        selfIP = raw.selfIP
        loginName = raw.loginName
        peers = raw.peers.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }

        switch raw.state {
        case "Running":
            startingSince = nil
            state = .running(ip: raw.selfIP ?? "", loginName: raw.loginName ?? "")
        case "NeedsLogin":
            if let urlStr = raw.authURL, let url = URL(string: urlStr) {
                startingSince = nil
                state = .needsLogin(url)
            } else {
                handleStalledStart(rawError: raw.error)
            }
        case "Starting":
            handleStalledStart(rawError: raw.error)
        case "Error":
            startingSince = nil
            state = .error(raw.error ?? "Tailscale error")
        default:
            startingSince = nil
            state = .stopped
        }
    }

    private func handleStalledStart(rawError: String?) {
        // The clock may have been cleared by an earlier state; restart it rather than never timing out.
        let since = startingSince ?? Date()
        startingSince = since
        if Date().timeIntervalSince(since) > 20 {
            state = .error(rawError?.isEmpty == false ? rawError! : "Unable to reach Tailscale")
        } else {
            state = .starting
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        guard !pollingPaused else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshNow()
                // Fast only while something is about to change; a stopped or failed node gets the slow beat too.
                let interval: Duration = switch self.state {
                case .starting, .needsLogin: .milliseconds(800)
                case .stopped, .running, .error: .seconds(6)
                }
                try? await Task.sleep(for: interval)
            }
        }
    }

    private static func sanitizeHostname(_ name: String) -> String {
        let lower = name.lowercased()
        let mapped = lower.map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : "-"
        }
        let collapsed = String(mapped)
            .split(separator: "-")
            .joined(separator: "-")
        let trimmed = String(collapsed.prefix(48))
        return trimmed.isEmpty ? "neosei-device" : (trimmed.hasPrefix("neosei-") ? trimmed : "neosei-\(trimmed)")
    }
}
