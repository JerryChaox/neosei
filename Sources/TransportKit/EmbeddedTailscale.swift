import CNeoseiTailscale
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
    public private(set) var selfIP: String?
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
    @ObservationIgnored private var kickedLoginForCurrentStart = false
    @ObservationIgnored private let stateDir: URL
    @ObservationIgnored private static let enabledKey = "neosei.embeddedTailscale.enabled"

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
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        stateDir = appSupport.appending(path: "Neosei/tsnet", directoryHint: .isDirectory)
        // Off by default so users can connect via LAN or existing system/Clash Tailscale with zero extra nodes.
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    public func start(hostname: String, hostMode: Bool) {
        let sanitized = Self.sanitizeHostname(hostname)
        isEnabled = true
        state = .starting
        startingSince = Date()
        kickedLoginForCurrentStart = false
        let dirPath = stateDir.path
        dirPath.withCString { dirPtr in
            sanitized.withCString { hostPtr in
                _ = neosei_ts_start(
                    UnsafeMutablePointer(mutating: dirPtr),
                    UnsafeMutablePointer(mutating: hostPtr),
                    hostMode ? 1 : 0,
                    NeoseiProtocol.defaultControlPort,
                    NeoseiProtocol.defaultMediaPort
                )
            }
        }
        startPolling()
    }

    public func requestLogin() {
        Task.detached { neosei_ts_login() }
        Task { await refreshNow() }
    }

    public func restart(hostname: String, hostMode: Bool) {
        pollTask?.cancel()
        pollTask = nil
        state = .starting
        startingSince = Date()
        kickedLoginForCurrentStart = false
        let sanitized = Self.sanitizeHostname(hostname)
        let dirPath = stateDir.path
        Task.detached {
            neosei_ts_stop()
            dirPath.withCString { dirPtr in
                sanitized.withCString { hostPtr in
                    _ = neosei_ts_start(
                        UnsafeMutablePointer(mutating: dirPtr),
                        UnsafeMutablePointer(mutating: hostPtr),
                        hostMode ? 1 : 0,
                        NeoseiProtocol.defaultControlPort,
                        NeoseiProtocol.defaultMediaPort
                    )
                }
            }
        }
        isEnabled = true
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
        isEnabled = false
        pollTask?.cancel()
        pollTask = nil
        Task.detached { neosei_ts_stop() }
        state = .stopped
        peers = []
        selfIP = nil
        loginName = nil
    }

    public func logout() {
        isEnabled = false
        pollTask?.cancel()
        pollTask = nil
        let dirPath = stateDir.path
        Task.detached {
            dirPath.withCString { ptr in
                neosei_ts_logout(UnsafeMutablePointer(mutating: ptr))
            }
        }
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
        let raw: RawTSStatus? = await Task.detached(priority: .utility) {
            guard let cstr = neosei_ts_status_json() else { return nil }
            defer { neosei_ts_free_string(cstr) }
            let data = Data(String(cString: cstr).utf8)
            return try? JSONDecoder().decode(RawTSStatus.self, from: data)
        }.value

        guard let raw else { return }
        let previousIP = selfIP
        selfIP = raw.selfIP
        if selfIP != previousIP {
            onSelfIPChanged?(selfIP)
        }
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
        let elapsed = startingSince.map { Date().timeIntervalSince($0) } ?? 0
        if elapsed > 20 {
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
                let interval: Duration = self.isRunning ? .seconds(6) : .milliseconds(800)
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
