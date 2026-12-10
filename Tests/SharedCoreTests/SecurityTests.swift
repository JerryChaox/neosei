import CryptoKit
import Foundation
import Testing
@testable import SharedCore
@testable import TransportKit

@Test func ed25519IdentityAndAutoTrustProof() throws {
    let client = DeviceIdentity(ephemeral: true)
    let nonce = Data((0..<32).map { UInt8($0) })
    let sig = try client.sign(nonce)
    #expect(DeviceIdentity.verify(signature: sig, for: nonce, publicKeyData: client.publicKeyData))
    #expect(DeviceIdentity.deriveDeviceID(from: client.publicKeyData) == client.deviceID)

    let token = Data((0..<32).map { UInt8(255 - $0) })
    let proof = DeviceIdentity.autoTrustProof(token: token, nonce: nonce)
    #expect(DeviceIdentity.verifyAutoTrustProof(proof, token: token, nonce: nonce))
    #expect(!DeviceIdentity.verifyAutoTrustProof(Data(repeating: 0, count: 32), token: token, nonce: nonce))
}

@Test func forwardSecretSessionCipherRoundTrip() throws {
    let hostEph = Curve25519.KeyAgreement.PrivateKey()
    let clientEph = Curve25519.KeyAgreement.PrivateKey()
    let salt = Data((0..<32).map { UInt8($0 &* 7) })

    let hostSecret = try hostEph.sharedSecretFromKeyAgreement(with: clientEph.publicKey)
    let clientSecret = try clientEph.sharedSecretFromKeyAgreement(with: hostEph.publicKey)

    let hostCipher = SessionCipher(sharedSecret: hostSecret, salt: salt, isHost: true)
    let clientCipher = SessionCipher(sharedSecret: clientSecret, salt: salt, isHost: false)

    let msg = ControlMessage.clipboard(text: "你好 Neosei E2EE")
    let sealedFrame = try ControlFraming.encode(msg, cipher: clientCipher)
    let payloadOnly = sealedFrame.subdata(in: 4..<sealedFrame.count)
    let decoded = try ControlFraming.decodePayload(payloadOnly, cipher: hostCipher)
    #expect(decoded == msg)

    // Reverse direction (Host -> Client media payload)
    let fakeHEVC = Data((0..<2048).map { UInt8($0 & 0xFF) })
    let sealedMedia = try hostCipher.seal(fakeHEVC)
    #expect(sealedMedia != fakeHEVC)
    #expect(try clientCipher.open(sealedMedia) == fakeHEVC)
}
