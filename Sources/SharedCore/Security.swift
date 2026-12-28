import CryptoKit
import Foundation
import OSLog
import Security

private let secLog = Logger(subsystem: "com.jerrychaox.neosei.security", category: "keychain")

/// Persistent Ed25519 device identity stored in Keychain, plus optional iCloud Keychain auto-trust token
/// so devices signed into the same Apple ID pair silently with zero codes.
public struct DeviceIdentity: Sendable {
    public let deviceID: String
    public let publicKeyData: Data
    private let privateKeyData: Data

    public init(service: String) {
        if let stored = Self.loadKeychainData(service: service, account: "identity.ed25519", synchronizable: false),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: stored) {
            self.privateKeyData = key.rawRepresentation
            self.publicKeyData = key.publicKey.rawRepresentation
        } else {
            let key = Curve25519.Signing.PrivateKey()
            self.privateKeyData = key.rawRepresentation
            self.publicKeyData = key.publicKey.rawRepresentation
            Self.saveKeychainData(key.rawRepresentation, service: service, account: "identity.ed25519", synchronizable: false)
        }
        let digest = SHA256.hash(data: self.publicKeyData)
        self.deviceID = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Ephemeral identity for tests or fallback.
    public init(ephemeral: Bool = true) {
        let key = Curve25519.Signing.PrivateKey()
        self.privateKeyData = key.rawRepresentation
        self.publicKeyData = key.publicKey.rawRepresentation
        let digest = SHA256.hash(data: self.publicKeyData)
        self.deviceID = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public func sign(_ data: Data) throws -> Data {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyData)
        return try key.signature(for: data)
    }

    public static func verify(signature: Data, for data: Data, publicKeyData: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData) else { return false }
        return key.isValidSignature(signature, for: data)
    }

    public static func deriveDeviceID(from publicKeyData: Data) -> String {
        let digest = SHA256.hash(data: publicKeyData)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Canonical transcript signed by the client's Ed25519 key during authentication.
    public static func authTranscript(nonce: Data, hostEphemeral: Data, clientEphemeral: Data) -> Data {
        var data = Data("neosei-auth-v1".utf8)
        data.append(nonce)
        data.append(hostEphemeral)
        data.append(clientEphemeral)
        return data
    }

    // MARK: - iCloud Keychain Auto-Trust Token (same Apple ID zero-code pairing)

    private static let autoTrustService = "com.jerrychaox.neosei.autotrust"

    /// Host publishes or retrieves a 32-byte random secret in iCloud Keychain keyed by its `hostID`.
    /// Clients on the same Apple ID read the same token automatically and prove knowledge via HMAC.
    public static func hostAutoTrustToken(for hostID: String) -> Data {
        let account = "host.\(hostID)"
        if let existing = loadKeychainData(service: autoTrustService, account: account, synchronizable: true) {
            return existing
        }
        let token = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        saveKeychainData(token, service: autoTrustService, account: account, synchronizable: true)
        return token
    }

    /// Client looks up a host's auto-trust token from iCloud Keychain (nil if different Apple ID).
    public static func clientLookupAutoTrustToken(for hostID: String) -> Data? {
        loadKeychainData(service: autoTrustService, account: "host.\(hostID)", synchronizable: true)
    }

    public static func autoTrustProof(token: Data, nonce: Data) -> Data {
        let key = SymmetricKey(data: token)
        return Data(HMAC<SHA256>.authenticationCode(for: nonce, using: key))
    }

    public static func verifyAutoTrustProof(_ proof: Data, token: Data, nonce: Data) -> Bool {
        let expected = autoTrustProof(token: token, nonce: nonce)
        guard proof.count == expected.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(proof, expected) { diff |= (a ^ b) }
        return diff == 0
    }

    // MARK: - iCloud Keychain Auto-Discovery (Relay-free LAN / Tailscale / Wake-on-LAN sync)

    /// Relay-independent reachability record published by a Mac into iCloud Keychain (`com.jerrychaox.neosei.icloud-macs`)
    /// so devices on the same Apple ID discover it automatically over LAN or Tailscale even when Relay (iroh) is off.
    public struct CloudMac: Codable, Hashable, Sendable {
        public let hostID: String
        public let name: String
        public let lanIPv4: String?
        public let tailscaleHosts: [String]
        public let macAddress: String?

        public init(
            hostID: String,
            name: String,
            lanIPv4: String? = nil,
            tailscaleHosts: [String] = [],
            macAddress: String? = nil
        ) {
            self.hostID = hostID
            self.name = name
            let cleanLAN = lanIPv4?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.lanIPv4 = (cleanLAN?.isEmpty == false) ? cleanLAN : nil
            self.tailscaleHosts = tailscaleHosts
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let cleanMAC = macAddress?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.macAddress = (cleanMAC?.isEmpty == false) ? cleanMAC : nil
        }
    }

    private static let cloudMacsService = "com.jerrychaox.neosei.icloud-macs"

    /// Publishes this Mac's non-relay reachability (LAN IPv4, Tailscale IPs, WoL MAC) to iCloud Keychain.
    public static func publishCloudMac(_ mac: CloudMac) {
        let account = "host.\(mac.hostID)"
        let data = (try? JSONEncoder().encode(mac)) ?? Data()
        if loadKeychainData(service: cloudMacsService, account: account, synchronizable: true) == data { return }
        saveKeychainData(data, service: cloudMacsService, account: account, synchronizable: true)
    }

    /// Reads all Macs on the same Apple ID from iCloud Keychain (works even when Relay / iroh is disabled).
    public static func cloudMacs() -> [CloudMac] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: cloudMacsService,
            kSecAttrSynchronizable: kCFBooleanTrue!,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitAll
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain] = kCFBooleanTrue!
        #endif
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let items = result as? [Data] else { return [] }
        return items.compactMap { try? JSONDecoder().decode(CloudMac.self, from: $0) }
    }

    // MARK: - iroh: this Mac's key, and every Mac on the same Apple ID

    public struct IrohMac: Codable, Hashable, Sendable {
        public let hostID: String
        public let endpointID: String
        public let name: String
        /// Home relay URL hint where this Mac is reachable without requiring n0 DNS discovery.
        public let relayURL: String?
        /// Optional routable public `ip:port` endpoints (e.g. global IPv6 or UPnP-mapped IPv4) for immediate direct P2P probing.
        public let directAddresses: [String]?

        public init(
            hostID: String,
            endpointID: String,
            name: String,
            relayURL: String? = nil,
            directAddresses: [String]? = nil
        ) {
            self.hostID = hostID
            self.endpointID = endpointID
            self.name = name
            self.relayURL = relayURL
            let clean = directAddresses?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            self.directAddresses = (clean?.isEmpty == false) ? clean : nil
        }
    }

    /// Client-persisted iroh endpoint learned from `.welcome` or a trusted LAN session (enables cross-Apple-ID roaming).
    public struct LearnedIrohEndpoint: Codable, Hashable, Sendable {
        public let endpointID: String
        public let relayURL: String?

        public init(endpointID: String, relayURL: String? = nil) {
            self.endpointID = endpointID
            let trimmed = relayURL?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.relayURL = (trimmed?.isEmpty == false) ? trimmed : nil
        }

        /// Merges an updated observation, keeping an existing relay hint if the same endpoint is reported before its
        /// home relay is known.
        public func merged(endpointID: String, relayURL: String?) -> LearnedIrohEndpoint {
            let clean = LearnedIrohEndpoint(endpointID: endpointID, relayURL: relayURL)
            if clean.endpointID == self.endpointID {
                return LearnedIrohEndpoint(endpointID: clean.endpointID, relayURL: clean.relayURL ?? self.relayURL)
            }
            return clean
        }
    }

    private static let irohService = "com.jerrychaox.neosei.iroh"

    /// Stays on this Mac; its public half is the address the Mac is dialled at.
    public static func irohSecretKey() -> Data {
        if let key = loadKeychainData(service: irohService, account: "secret", synchronizable: false), key.count == 32 {
            return key
        }
        let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        saveKeychainData(key, service: irohService, account: "secret", synchronizable: false)
        return key
    }

    /// Lists this Mac in iCloud Keychain, where devices on the same Apple ID find it.
    public static func publishIrohMac(_ mac: IrohMac) {
        let account = "host.\(mac.hostID)"
        let data = (try? JSONEncoder().encode(mac)) ?? Data()
        if loadKeychainData(service: irohService, account: account, synchronizable: true) == data { return }
        saveKeychainData(data, service: irohService, account: account, synchronizable: true)
    }

    public static func irohMacs() -> [IrohMac] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: irohService,
            kSecAttrSynchronizable: kCFBooleanTrue!,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitAll
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain] = kCFBooleanTrue!
        #endif
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let items = result as? [Data] else { return [] }
        return items.compactMap { try? JSONDecoder().decode(IrohMac.self, from: $0) }
    }

    // MARK: - Keychain / Local 0600 Storage Helpers (Zero Login-Keychain Password Prompts on macOS)

    private static func localKeyURL(service: String, account: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Neosei", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let safe = "\(service).\(account)".map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" }
        return base.appending(path: String(safe) + ".key")
    }

    private static func loadKeychainData(service: String, account: String, synchronizable: Bool) -> Data? {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        #if os(macOS)
        // Always use the modern Data Protection Keychain on macOS so legacy Login Keychain NEVER pops password prompts.
        query[kSecUseDataProtectionKeychain] = kCFBooleanTrue!
        #endif
        if synchronizable {
            query[kSecAttrSynchronizable] = kSecAttrSynchronizableAny
        }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return data
        }
        if synchronizable {
            secLog.notice("iCloud Keychain lookup \(service, privacy: .public)/\(account, privacy: .public) status=\(status)")
        }
        #if os(macOS)
        if !synchronizable, let data = try? Data(contentsOf: localKeyURL(service: service, account: account)), !data.isEmpty {
            return data
        }
        #endif
        return nil
    }

    private static func saveKeychainData(_ data: Data, service: String, account: String, synchronizable: Bool) {
        var base: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        #if os(macOS)
        base[kSecUseDataProtectionKeychain] = kCFBooleanTrue!
        #endif
        if synchronizable {
            base[kSecAttrSynchronizable] = kCFBooleanTrue!
        }
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData] = data
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        if synchronizable || status != errSecSuccess {
            secLog.notice("Keychain save \(service, privacy: .public)/\(account, privacy: .public) sync=\(synchronizable) status=\(status)")
        }
        #if os(macOS)
        if status != errSecSuccess && !synchronizable {
            let url = localKeyURL(service: service, account: account)
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        #endif
    }
}

/// Forward-secret ChaCha20-Poly1305 session cipher derived from ephemeral X25519 ECDH + auth nonce.
/// Encrypts both control and media frames end-to-end with zero external dependencies.
public final class SessionCipher: @unchecked Sendable {
    private let txKey: SymmetricKey
    private let rxKey: SymmetricKey
    private let lock = NSLock()
    private var txCounter: UInt64 = 0
    private var highestRxCounter: UInt64 = 0

    public init(sharedSecret: SharedSecret, salt: Data, isHost: Bool) {
        let hostToClient = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("neosei-h2c-v1".utf8),
            outputByteCount: 32
        )
        let clientToHost = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("neosei-c2h-v1".utf8),
            outputByteCount: 32
        )
        self.txKey = isHost ? hostToClient : clientToHost
        self.rxKey = isHost ? clientToHost : hostToClient
    }

    public static func derivePair(sharedSecret: SharedSecret, nonce: Data, isHost: Bool) -> (control: SessionCipher, media: SessionCipher) {
        let control = SessionCipher(sharedSecret: sharedSecret, salt: nonce, isHost: isHost)
        var mediaSalt = nonce
        mediaSalt.append(contentsOf: "media".utf8)
        let media = SessionCipher(sharedSecret: sharedSecret, salt: mediaSalt, isHost: isHost)
        return (control, media)
    }

    public func seal(_ plaintext: Data) throws -> Data {
        let counter: UInt64 = lock.withLock {
            txCounter &+= 1
            return txCounter
        }
        var nonceBytes = Data(count: 12)
        nonceBytes.withUnsafeMutableBytes { buf in
            buf.storeBytes(of: counter.bigEndian, toByteOffset: 4, as: UInt64.self)
        }
        let nonce = try ChaChaPoly.Nonce(data: nonceBytes)
        let box = try ChaChaPoly.seal(plaintext, using: txKey, nonce: nonce)
        return box.combined
    }

    public func open(_ combined: Data) throws -> Data {
        let box = try ChaChaPoly.SealedBox(combined: combined)
        let nonceData = Data(box.nonce)
        guard nonceData.count == 12 else {
            throw CryptoKitError.authenticationFailure
        }
        let counter = nonceData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self).bigEndian }
        let plain = try ChaChaPoly.open(box, using: rxKey)
        let accepted: Bool = lock.withLock {
            guard counter > highestRxCounter else { return false }
            highestRxCounter = counter
            return true
        }
        guard accepted else { throw CryptoKitError.authenticationFailure }
        return plain
    }
}

/// Persisted list of paired/trusted clients on the Mac Host.
public struct TrustedClient: Codable, Identifiable, Hashable, Sendable {
    /// How a client came to be trusted. Nil for clients paired before this was recorded.
    public enum Grant: String, Codable, Sendable {
        case appleID, pairingCode, tailscale, approvedOnMac
    }

    public let id: String // clientID
    public let name: String
    public let publicKeyData: Data
    public let pairedAt: Date
    public var grant: Grant?
    public var platform: ClientPlatform?
    public var lastConnectedAt: Date?

    public init(id: String, name: String, publicKeyData: Data, pairedAt: Date = Date(), platform: ClientPlatform? = nil) {
        self.id = id
        self.name = name
        self.publicKeyData = publicKeyData
        self.pairedAt = pairedAt
        self.platform = platform
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        publicKeyData = try container.decode(Data.self, forKey: .publicKeyData)
        pairedAt = try container.decode(Date.self, forKey: .pairedAt)
        // A value only a newer build knows reads as nil, rather than failing the whole list of paired devices.
        grant = try? container.decodeIfPresent(Grant.self, forKey: .grant)
        platform = try? container.decodeIfPresent(ClientPlatform.self, forKey: .platform)
        lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
    }
}
