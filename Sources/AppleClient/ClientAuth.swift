import CryptoKit
import Foundation
import SharedCore
import TransportKit

/// Client side of the P1 handshake for one control connection.
///
/// `handle(_:)` must run synchronously inside `ControlSession`'s message callback: the host encrypts
/// everything after `.authResult(accepted: true)`, so the rx cipher has to be installed before the
/// next frame is read.
final class ClientAuth: @unchecked Sendable {
    enum Step {
        /// Not an auth message; handle it normally.
        case passthrough(ControlMessage)
        /// Auth message fully handled here.
        case consumed
        /// Control channel is now encrypted; use this cipher for the media stream.
        case accepted(mediaCipher: SessionCipher)
        /// Host popped a one-tap Trust prompt and kept the socket open; user can tap Trust on Host or enter the 6-digit code.
        case awaitingApproval(hostName: String)
        case rejected(hostName: String, invalidCode: Bool)
        /// Connected to this exact Mac's own host service; nothing was answered. The caller closes the
        /// session to prevent an infinite mirror loop.
        case selfHost
    }

    static let identity = DeviceIdentity(service: "com.jerrychaox.neosei.client")
    #if os(macOS)
    static let localHostID: String? = DeviceIdentity(service: "com.jerrychaox.neosei.host").deviceID
    #else
    static let localHostID: String? = nil
    #endif

    private let session: ControlSession
    private let clientName: String
    private let pairingCode: String?
    private let requestApproval: Bool
    private let lock = NSLock()
    private var hostID = ""
    private var hostName = ""
    private var ciphers: (control: SessionCipher, media: SessionCipher)?

    var resolvedHostID: String? {
        lock.withLock { hostID.isEmpty ? nil : hostID }
    }

    var resolvedHostName: String? {
        lock.withLock { hostName.isEmpty ? nil : hostName }
    }

    init(session: ControlSession, clientName: String, pairingCode: String? = nil, requestApproval: Bool = false) {
        self.session = session
        self.clientName = clientName
        self.pairingCode = pairingCode
        self.requestApproval = requestApproval
    }

    func handle(_ message: ControlMessage) -> Step {
        switch message {
        case let .authChallenge(hostID, hostName, nonce, hostEphemeral):
            if let local = Self.localHostID, hostID == local {
                // Not closed here: `close()` fires the caller's `onClose` before this returns, so it would
                // see a dropped connection instead of `.selfHost`.
                return .selfHost
            }
            respond(hostID: hostID, hostName: hostName, nonce: nonce, hostEphemeral: hostEphemeral)
            return .consumed
        case let .authResult(accepted, reason):
            let (hostName, ciphers) = lock.withLock { (self.hostName, self.ciphers) }
            guard accepted else {
                if reason == "approval_pending" {
                    return .awaitingApproval(hostName: hostName)
                }
                return .rejected(hostName: hostName, invalidCode: reason == "invalid_code")
            }
            guard let ciphers else {
                session.close()
                return .consumed
            }
            session.enableEncryption(tx: ciphers.control, rx: ciphers.control)
            return .accepted(mediaCipher: ciphers.media)
        case .authResponse:
            return .consumed
        default:
            return .passthrough(message)
        }
    }

    private func respond(hostID: String, hostName: String, nonce: Data, hostEphemeral: Data) {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let clientEphemeral = ephemeral.publicKey.rawRepresentation
        guard let hostKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: hostEphemeral),
              let sharedSecret = try? ephemeral.sharedSecretFromKeyAgreement(with: hostKey),
              let signature = try? Self.identity.sign(
                  DeviceIdentity.authTranscript(nonce: nonce, hostEphemeral: hostEphemeral, clientEphemeral: clientEphemeral)
              ) else {
            session.close()
            return
        }
        let ciphers = SessionCipher.derivePair(sharedSecret: sharedSecret, nonce: nonce, isHost: false)
        lock.withLock {
            self.hostID = hostID
            self.hostName = hostName
            self.ciphers = ciphers
        }
        let proof = DeviceIdentity.clientLookupAutoTrustToken(for: hostID)
            .map { DeviceIdentity.autoTrustProof(token: $0, nonce: nonce) }
        session.send(.authResponse(
            clientID: Self.identity.deviceID,
            clientName: clientName,
            publicKey: Self.identity.publicKeyData,
            ephemeralPublicKey: clientEphemeral,
            signature: signature,
            autoTrustProof: proof,
            pairingCode: pairingCode,
            requestApproval: requestApproval ? true : nil,
            platform: ClientPlatform.current.rawValue
        ))
    }
}
