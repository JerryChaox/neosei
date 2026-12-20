import Foundation
import Observation
import SharedCore

/// The host's identity and who it trusts: paired clients, the iCloud auto-trust token, and the 6-digit pairing code.
@MainActor @Observable
final class TrustStore {
    @ObservationIgnored let identity = DeviceIdentity(service: "com.jerrychaox.neosei.host")
    @ObservationIgnored let autoTrustToken: Data
    private(set) var trustedClients: [TrustedClient]
    private(set) var pairingCode = ""
    var trustSameTailscaleAccount: Bool {
        didSet { UserDefaults.standard.set(trustSameTailscaleAccount, forKey: Self.tailscaleTrustKey) }
    }

    /// A 6-digit code falls to brute force in minutes without a cap on wrong guesses.
    private static let maxFailedAttempts = 5
    private static let failureWindow: TimeInterval = 300
    @ObservationIgnored private var failedAttempts: [Date] = []

    private static let defaultsKey = "trustedClients"
    private static let tailscaleTrustKey = "trustSameTailscaleAccount"
    private static let codeFile = URL.applicationSupportDirectory.appending(path: "Neosei/pairing-code.txt")

    init() {
        autoTrustToken = DeviceIdentity.hostAutoTrustToken(for: identity.deviceID)
        trustedClients = UserDefaults.standard.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([TrustedClient].self, from: $0) } ?? []
        if UserDefaults.standard.object(forKey: Self.tailscaleTrustKey) == nil {
            trustSameTailscaleAccount = true
        } else {
            trustSameTailscaleAccount = UserDefaults.standard.bool(forKey: Self.tailscaleTrustKey)
        }
        rotatePairingCode()
    }

    func isTrusted(clientID: String, publicKey: Data) -> Bool {
        trustedClients.contains { $0.id == clientID && $0.publicKeyData == publicKey }
    }

    func trust(_ client: TrustedClient, via grant: TrustedClient.Grant) {
        var client = client
        client.grant = grant
        trustedClients.removeAll { $0.id == client.id }
        trustedClients.append(client)
        persist()
    }

    /// Notes that a trusted client has just authenticated, and what kind of device it says it is.
    func recordConnection(clientID: String, platform: ClientPlatform?) {
        guard let index = trustedClients.firstIndex(where: { $0.id == clientID }) else { return }
        trustedClients[index].lastConnectedAt = Date()
        if let platform { trustedClients[index].platform = platform }
        persist()
    }

    func revoke(clientID: String) {
        trustedClients.removeAll { $0.id == clientID }
        persist()
    }

    /// True only for the current code while under the failure cap; a match rotates the code so it is single-use.
    func redeemPairingCode(_ code: String) -> Bool {
        let now = Date()
        failedAttempts.removeAll { now.timeIntervalSince($0) > Self.failureWindow }
        guard failedAttempts.count < Self.maxFailedAttempts else {
            hostLog.warning("Pairing code attempt rejected: too many recent failures")
            return false
        }
        guard code.utf8.count == pairingCode.utf8.count,
              zip(code.utf8, pairingCode.utf8).reduce(0, { $0 | ($1.0 ^ $1.1) }) == 0
        else {
            failedAttempts.append(now)
            return false
        }
        failedAttempts.removeAll()
        rotatePairingCode()
        return true
    }

    func rotatePairingCode() {
        pairingCode = String(format: "%06u", UInt32.random(in: 0..<1_000_000))
        hostLog.info("Pairing code: \(self.pairingCode, privacy: .public)")
        writeCodeFile()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(trustedClients) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    /// Lets headless Macs read the code over SSH.
    private func writeCodeFile() {
        let fileManager = FileManager.default
        let url = Self.codeFile
        do {
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            if !fileManager.fileExists(atPath: url.path) {
                fileManager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try Data((pairingCode + "\n").utf8).write(to: url)
        } catch {
            hostLog.error("Writing pairing code file failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
