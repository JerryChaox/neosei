import Darwin
import Foundation

/// Verifies whether an incoming Tailscale peer belongs to the exact same Tailscale user account
/// as this Mac (Tier 3 zero-code auto-trust). Non-Tailscale LAN IPs return false immediately in 0ms.
enum TailscaleTrust {
    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var selfUserID: Int64?
        var cachedAt: Date = .distantPast
    }
    private static let cache = Cache()
    private static let cacheTTL: TimeInterval = 300

    /// Returns true if `ip` is in Tailscale's CGNAT IPv4 (100.64.0.0/10) or ULA IPv6 (fd7a:115c:a1e0::/48) range.
    static func isTailscaleIP(_ ip: String) -> Bool {
        let lower = ip.lowercased()
        if lower.hasPrefix("fd7a:115c:a1e0:") { return true }
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return false }
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        return (hostOrder & 0xFFC0_0000) == 0x6440_0000
    }

    /// Checks via the local Tailscale CLI/LocalAPI whether `remoteIP` belongs to this Mac's own Tailscale user.
    static func isSameAccountPeer(_ remoteIP: String) async -> Bool {
        guard isTailscaleIP(remoteIP) else { return false }
        return await Task.detached(priority: .userInitiated) {
            guard let binary = findTailscaleBinary(),
                  let selfUserID = resolveSelfUserID(binary: binary),
                  let peerUserID = resolvePeerUserID(binary: binary, remoteIP: remoteIP) else {
                return false
            }
            return peerUserID == selfUserID
        }.value
    }

    private static func findTailscaleBinary() -> String? {
        let candidates = [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale",
            NSHomeDirectory() + "/.local/tailscale/tailscale"
        ]
        let fm = FileManager.default
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private static func resolveSelfUserID(binary: String) -> Int64? {
        let cached: Int64? = cache.lock.withLock {
            Date().timeIntervalSince(cache.cachedAt) < cacheTTL ? cache.selfUserID : nil
        }
        if let cached { return cached }

        guard let data = runTailscale(binary: binary, args: ["status", "--self", "--json"]),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let selfObj = json["Self"] as? [String: Any],
              let uid = selfObj["UserID"] as? Int64 ?? (selfObj["UserID"] as? NSNumber)?.int64Value,
              uid > 0 else {
            return nil
        }
        cache.lock.withLock {
            cache.selfUserID = uid
            cache.cachedAt = Date()
        }
        return uid
    }

    private static func resolvePeerUserID(binary: String, remoteIP: String) -> Int64? {
        let target = remoteIP.contains(":") ? "[\(remoteIP)]:0" : "\(remoteIP):0"
        guard let data = runTailscale(binary: binary, args: ["whois", "--json", target]),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let node = json["Node"] as? [String: Any],
              let uid = node["User"] as? Int64 ?? (node["User"] as? NSNumber)?.int64Value,
              uid > 0 else {
            return nil
        }
        return uid
    }

    private static func runTailscale(binary: String, args: [String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = args
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let deadline = Date().addingTimeInterval(1.5)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        return stdout.fileHandleForReading.readDataToEndOfFile()
    }
}
