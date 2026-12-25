import Foundation
import LocalAuthentication
import Observation
import Security
import SharedCore
import TransportKit

/// Wake-on-LAN, one-shot power actions over the control channel, and the biometric vault holding
/// each Mac's login password.
@MainActor
@Observable
final class MacPowerController {
    static let shared = MacPowerController()

    enum VaultError: LocalizedError, Sendable {
        case emptyPassword
        case biometryFailed(String)
        /// The user, the system or the app dismissed the prompt.
        case cancelled
        case itemNotFound
        case keychainError(OSStatus)

        var errorDescription: String? {
            switch self {
            case .emptyPassword: "Password is empty."
            case let .biometryFailed(reason): reason
            case .cancelled: "Cancelled."
            case .itemNotFound: "No saved password."
            case let .keychainError(status): SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)."
            }
        }
    }

    /// Host IDs with a vault entry. Non-secret index, so checking never triggers a biometric prompt.
    private(set) var savedHostIDs: Set<String>

    /// This device's biometry, for labels and icons.
    static let biometry: (name: String, symbol: String) = {
        let context = LAContext()
        // `biometryType` is only populated after a policy check.
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .faceID: return ("Face ID", "faceid")
        case .touchID: return ("Touch ID", "touchid")
        case .opticID: return ("Optic ID", "opticid")
        default: return ("Password", "key.fill")
        }
    }()

    /// Whether a prompt right now would be Face ID / Touch ID rather than the device passcode.
    static var biometryIsReady: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    private static let vaultService = "com.jerrychaox.neosei.mac-unlock"
    private static let vaultIndexKey = "neosei.biometricVaultHostIDs"
    private nonisolated static let timeout: Duration = .seconds(3)

    private init() {
        savedHostIDs = Set(UserDefaults.standard.stringArray(forKey: Self.vaultIndexKey) ?? [])
        reconcileVaultIndex()
    }

    // MARK: Wake-on-LAN

    /// Broadcasts a magic packet (6 × `0xFF` + 16 × MAC) to UDP port 9 on `broadcastHosts` and every local LAN.
    nonisolated func sendWakeOnLAN(macAddress: String, broadcastHosts: [String] = ["255.255.255.255"]) -> Bool {
        guard let mac = Self.normalizedMACAddress(macAddress)?.split(separator: ":").compactMap({ UInt8($0, radix: 16) }) else {
            return false
        }
        let packet = [UInt8](repeating: 0xFF, count: 6) + (0..<16).flatMap { _ in mac }

        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return false }
        defer { close(sock) }
        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

        var hosts: [String] = []
        let requested = broadcastHosts.isEmpty ? ["255.255.255.255"] : broadcastHosts
        for host in requested + Self.localBroadcastAddresses() where !hosts.contains(host) {
            hosts.append(host)
        }
        var sent = false
        for host in hosts {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(9).bigEndian
            guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { continue }
            let written = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(sock, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if written == packet.count { sent = true }
        }
        return sent
    }

    /// Broadcast address of each active IPv4 LAN interface. `255.255.255.255` alone follows the default route,
    /// which a system VPN (Clash / Surge / Shadowrocket TUN) points at a tunnel that can't broadcast.
    private nonisolated static func localBroadcastAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        return sequence(first: head, next: { $0.pointee.ifa_next }).compactMap { entry in
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_BROADCAST != 0, flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let broadcast = entry.pointee.ifa_dstaddr, Int32(broadcast.pointee.sa_family) == AF_INET else { return nil }
            return broadcast.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { String(cString: inet_ntoa($0.pointee.sin_addr)) }
        }
    }

    /// Limited broadcast plus the directed `/24` broadcast of every private IPv4 LAN candidate.
    nonisolated static func broadcastHosts(for candidates: [MacRouteCandidate]) -> [String] {
        var hosts = ["255.255.255.255"]
        for candidate in candidates {
            guard case let .address(host, _) = candidate.target, EmbeddedTailscale.isPrivateLANAddress(host) else { continue }
            let octets = host.split(separator: ".")
            guard octets.count == 4, octets.allSatisfy({ UInt8($0) != nil }) else { continue }
            let directed = octets.prefix(3).joined(separator: ".") + ".255"
            if !hosts.contains(directed) { hosts.append(directed) }
        }
        return hosts
    }

    /// `AA-BB-CC-DD-EE-FF` / `aa:bb:cc:dd:ee:ff` → `aa:bb:cc:dd:ee:ff`; nil unless exactly 6 hex bytes.
    nonisolated static func normalizedMACAddress(_ raw: String) -> String? {
        let bytes = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .split(omittingEmptySubsequences: false) { $0 == ":" || $0 == "-" }
        guard bytes.count == 6, bytes.allSatisfy({ $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isHexDigit } }),
              // The null and broadcast addresses belong to no machine.
              !bytes.allSatisfy({ $0 == "00" }), !bytes.allSatisfy({ $0 == "ff" }) else {
            return nil
        }
        return bytes.joined(separator: ":")
    }

    // MARK: Biometric vault

    func hasSavedPassword(for hostID: String) -> Bool {
        savedHostIDs.contains(hostID)
    }

    func savePassword(_ password: String, for hostID: String) throws {
        guard !password.isEmpty, !hostID.isEmpty else { throw VaultError.emptyPassword }
        deleteKeychainItems(for: hostID)

        let biometric = LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            biometric ? .biometryCurrentSet : .userPresence,
            nil
        ) else {
            throw VaultError.keychainError(errSecParam)
        }

        var item = Self.vaultQuery(for: hostID)
        item[kSecValueData] = Data(password.utf8)
        var protected = item
        protected[kSecAttrAccessControl] = accessControl
        #if os(macOS)
        protected[kSecUseDataProtectionKeychain] = true
        var status = SecItemAdd(protected as CFDictionary, nil)
        if status == errSecMissingEntitlement || status == errSecParam {
            // No keychain-access-groups entitlement (unsigned / ad-hoc build): use the login keychain.
            // Retrieval stays gated by `LAContext.evaluatePolicy` in `authenticateAndFetchPassword`.
            item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        #else
        let status = SecItemAdd(protected as CFDictionary, nil)
        #endif
        guard status == errSecSuccess else { throw VaultError.keychainError(status) }

        savedHostIDs.insert(hostID)
        persistVaultIndex()
    }

    func deletePassword(for hostID: String) {
        deleteKeychainItems(for: hostID)
        if savedHostIDs.remove(hostID) != nil {
            persistVaultIndex()
        }
    }

    /// Prompts for Face ID / Touch ID (device passcode when biometry is unavailable), then returns the saved password.
    func authenticateAndFetchPassword(for hostID: String, hostName: String) async throws -> String {
        let reason = "Unlock \(hostName)"
        let context = LAContext()
        context.localizedReason = reason
        let biometric = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        // A biometry-bound item can't be opened with the passcode, so don't offer that button.
        context.localizedFallbackTitle = biometric ? "" : "Use Passcode"
        do {
            try await context.evaluatePolicy(
                biometric ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication,
                localizedReason: reason
            )
        } catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) {
            throw VaultError.cancelled
        } catch {
            throw VaultError.biometryFailed(error.localizedDescription)
        }

        var query = Self.vaultQuery(for: hostID)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        // Reuse the evaluated context so the keychain doesn't prompt a second time.
        query[kSecUseAuthenticationContext] = context
        var result: CFTypeRef?
        #if os(macOS)
        var status = SecItemCopyMatching(query.merging([kSecUseDataProtectionKeychain: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound || status == errSecMissingEntitlement {
            status = SecItemCopyMatching(query as CFDictionary, &result)
        }
        #else
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        #endif

        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw VaultError.keychainError(errSecDecode) }
            return String(decoding: data, as: UTF8.self)
        case errSecItemNotFound:
            if savedHostIDs.remove(hostID) != nil {
                persistVaultIndex()
            }
            throw VaultError.itemNotFound
        default:
            throw VaultError.keychainError(status)
        }
    }

    /// The keychain is the truth and the index only mirrors it. Drops hostIDs whose item is gone (backup
    /// restored onto another device, biometry re-enrolled) and adopts items that outlived the index (app
    /// reinstalled). Runs under `interactionNotAllowed`, so it can never raise a biometric prompt.
    private func reconcileVaultIndex() {
        var hostIDs = savedHostIDs.filter { !Self.vaultItemIsGone(for: $0) }
        hostIDs.formUnion(Self.vaultAccounts())
        guard hostIDs != savedHostIDs else { return }
        savedHostIDs = hostIDs
        persistVaultIndex()
    }

    /// `query` for each keychain that can hold a vault item, set up to fail rather than prompt.
    private static func silentQueries(_ query: [CFString: Any]) -> [[CFString: Any]] {
        let context = LAContext()
        context.interactionNotAllowed = true
        let silent = query.merging([kSecUseAuthenticationContext: context]) { $1 }
        #if os(macOS)
        return [silent.merging([kSecUseDataProtectionKeychain: true]) { $1 }, silent]
        #else
        return [silent]
        #endif
    }

    /// True only when every keychain is certain it holds no item for `hostID`. A locked or unreadable
    /// keychain, or an item that merely needs authentication, counts as still there.
    private static func vaultItemIsGone(for hostID: String) -> Bool {
        silentQueries(vaultQuery(for: hostID)).allSatisfy { query in
            let status = SecItemCopyMatching(query as CFDictionary, nil)
            return status == errSecItemNotFound || status == errSecMissingEntitlement
        }
    }

    /// Host IDs of the vault items the keychain will list without authentication.
    private static func vaultAccounts() -> Set<String> {
        let listing: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: vaultService,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        var accounts: Set<String> = []
        for query in silentQueries(listing) {
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let items = result as? [[String: Any]] else { continue }
            accounts.formUnion(items.compactMap { $0[kSecAttrAccount as String] as? String })
        }
        return accounts
    }

    private static func vaultQuery(for hostID: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: vaultService,
            kSecAttrAccount: hostID,
        ]
    }

    private func deleteKeychainItems(for hostID: String) {
        let query = Self.vaultQuery(for: hostID)
        SecItemDelete(query as CFDictionary)
        #if os(macOS)
        SecItemDelete(query.merging([kSecUseDataProtectionKeychain: true]) { $1 } as CFDictionary)
        #endif
    }

    private func persistVaultIndex() {
        UserDefaults.standard.set(savedHostIDs.sorted(), forKey: Self.vaultIndexKey)
    }

    // MARK: One-shot power actions

    /// Sends `action` over a short-lived, silently authenticated control connection.
    /// False when no route is reachable or the Mac doesn't trust this device yet.
    func sendPowerAction(_ action: PowerAction, to candidates: [MacRouteCandidate]) async -> Bool {
        guard let channel = await Self.firstTrustedChannel(among: candidates) else { return false }
        channel.session.send(.powerAction(action))
        // The host answers a one-shot action with its `.hostState` once it has run it.
        let acknowledged = await channel.acknowledged.wait(timeout: .seconds(2), fallback: nil) != nil
        channel.close()
        return acknowledged
    }

    /// Toggles Curtain Mode on the remote Mac's real physical display from its preview card.
    /// Returns the confirmed `curtainMode` state from `.hostState`, or `nil` if unreachable/unsupported.
    func setCurtainMode(_ enabled: Bool, to candidates: [MacRouteCandidate]) async -> Bool? {
        guard let channel = await Self.firstTrustedChannel(among: candidates) else { return nil }
        channel.session.send(.setCurtainMode(enabled))
        let confirmed = await channel.acknowledged.wait(timeout: .seconds(2), fallback: nil)
        channel.close()
        return confirmed ?? nil
    }

    /// Magic packet for a sleeping Mac, plus a control-channel `.wake` that lights the display of a reachable one.
    func wake(macAddress: String?, candidates: [MacRouteCandidate]) async -> Bool {
        let wolSent = macAddress.map {
            sendWakeOnLAN(macAddress: $0, broadcastHosts: Self.broadcastHosts(for: candidates))
        } ?? false
        guard wolSent else {
            return await sendPowerAction(.wake, to: candidates)
        }
        // A sleeping Mac can't answer the control dial; don't make the caller sit through its timeout.
        Task { await sendPowerAction(.wake, to: candidates) }
        return true
    }

    private struct TrustedChannel: Sendable {
        let session: ControlSession
        let proxy: TailnetRoute?
        /// Resolves with `.some(curtainMode)` when `.hostState` acknowledges the one-shot request, or `nil` on close/timeout.
        let acknowledged = OneShot<Bool??>()

        func close() {
            session.close()
            proxy?.close()
        }
    }

    /// Tiered Happy Eyeballs route race, as in `PreviewFetcher`: LAN dials first, then System Tailscale,
    /// then Embedded `tsnet`, then relayed/unverified `iroh`. Only the winner is returned, so an action is
    /// never delivered over two routes.
    private static func firstTrustedChannel(among candidates: [MacRouteCandidate]) async -> TrustedChannel? {
        let specs = TailnetRoute.planDialSpecs(for: candidates)
        guard !specs.isEmpty else { return nil }
        let scheduled = TailnetRoute.DialSpec.scheduled(specs)
        return await withTaskGroup(of: TrustedChannel?.self) { group in
            for item in scheduled {
                group.addTask {
                    if item.delayMs > 0 {
                        try? await Task.sleep(for: .milliseconds(item.delayMs))
                        if Task.isCancelled { return nil }
                    }
                    return await openTrustedChannel(to: item.spec)
                }
            }
            var winner: TrustedChannel?
            for await channel in group {
                guard let channel else { continue }
                if winner == nil {
                    winner = channel
                    group.cancelAll()
                } else {
                    channel.close()
                }
            }
            return winner
        }
    }

    /// Authenticates silently (trusted key or auto-trust; never pops an approval dialog on the Mac).
    private static func openTrustedChannel(to spec: TailnetRoute.DialSpec) async -> TrustedChannel? {
        let proxy: TailnetRoute?
        let session: ControlSession
        switch spec.candidate.target {
        case let .address(host, port):
            guard let route = spec.transport.flatMap({ TailnetRoute.open(host: host, port: port, using: $0) }) else {
                return nil
            }
            proxy = route
            session = ControlClient.connect(host: route.host, port: route.port)
        case let .service(endpoint):
            proxy = nil
            session = ControlClient.connect(endpoint: endpoint)
        }
        let channel = TrustedChannel(session: session, proxy: proxy)
        let auth = ClientAuth(session: session, clientName: ClientSession.clientName, requestApproval: false)
        let trusted = OneShot<Bool>()
        session.start(
            onMessage: { message in
                switch auth.handle(message) {
                case .accepted:
                    trusted.resolve(true)
                case .rejected, .awaitingApproval, .selfHost:
                    trusted.resolve(false)
                case let .passthrough(.hostState(_, _, _, _, _, curtainMode)):
                    channel.acknowledged.resolve(.some(curtainMode))
                case .passthrough, .consumed:
                    break
                }
            },
            onClose: { _ in
                trusted.resolve(false)
                channel.acknowledged.resolve(nil)
            }
        )
        guard await trusted.wait(timeout: timeout, fallback: false) else {
            channel.close()
            return nil
        }
        return channel
    }
}
