import AppKit
import Observation

/// Checks GitHub Releases for a newer Neosei: on demand, or when the popover opens and the last check is a day old.
@MainActor @Observable
final class UpdateChecker {
    enum State: Equatable {
        case idle, checking, upToDate
        case available(version: String)
    }

    private(set) var state = State.idle

    @ObservationIgnored private var downloadURL = UpdateChecker.latestDMG

    private static let latestRelease = URL(string: "https://api.github.com/repos/JerryChaox/neosei/releases/latest")!
    private static let latestDMG = URL(string: "https://github.com/JerryChaox/neosei/releases/latest/download/Neosei.dmg")!
    private static let checkInterval: TimeInterval = 24 * 60 * 60
    private static let retryInterval: TimeInterval = 60 * 60
    private static let lastCheckKey = "updateLastCheck"
    private static let latestVersionKey = "updateLatestVersion"
    private static let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"

    init() {
        // An update found before the last quit stays on offer without spending another request.
        if let known = UserDefaults.standard.string(forKey: Self.latestVersionKey),
           Self.isVersion(known, newerThan: Self.currentVersion) {
            state = .available(version: known)
        }
    }

    func checkIfDue() {
        guard Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: Self.lastCheckKey) >= Self.checkInterval else { return }
        checkForUpdates()
    }

    func checkForUpdates() {
        guard state != .checking else { return }
        let previous = state
        state = .checking
        let now = Date().timeIntervalSince1970
        UserDefaults.standard.set(now, forKey: Self.lastCheckKey)
        Task {
            guard let release = await Self.fetchLatestRelease() else {
                // Offline or rate-limited: don't let the failure stand in for today's check, but don't hammer either.
                UserDefaults.standard.set(now - Self.checkInterval + Self.retryInterval, forKey: Self.lastCheckKey)
                state = previous
                return
            }
            let version = String(release.tag.drop { !$0.isNumber })
            UserDefaults.standard.set(version, forKey: Self.latestVersionKey)
            downloadURL = release.assets.first { $0.name.hasSuffix(".dmg") }?.url ?? Self.latestDMG
            state = Self.isVersion(version, newerThan: Self.currentVersion) ? .available(version: version) : .upToDate
        }
    }

    func openDownload() {
        NSWorkspace.shared.open(downloadURL)
    }

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let url: URL

            enum CodingKeys: String, CodingKey {
                case name
                case url = "browser_download_url"
            }
        }

        let tag: String
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tag = "tag_name"
            case assets
        }
    }

    private static func fetchLatestRelease() async -> Release? {
        var request = URLRequest(url: latestRelease)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Neosei", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
                hostLog.error("Update check failed: HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1, privacy: .public)")
                return nil
            }
            return try JSONDecoder().decode(Release.self, from: data)
        } catch {
            hostLog.error("Update check failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Numeric per component, so 1.10 is newer than 1.9 and 1.0 equals 1.0.0. A pre-release or build suffix is
    /// ignored rather than read as extra components, which would rank 1.2.0-beta.1 above 1.2.0.
    private static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        func components(_ version: String) -> [Int] {
            version.prefix { $0.isNumber || $0 == "." }.split(separator: ".").map { Int($0) ?? 0 }
        }
        let (new, old) = (components(candidate), components(current))
        for index in 0..<max(new.count, old.count) {
            let (a, b) = (index < new.count ? new[index] : 0, index < old.count ? old[index] : 0)
            if a != b { return a > b }
        }
        return false
    }
}
