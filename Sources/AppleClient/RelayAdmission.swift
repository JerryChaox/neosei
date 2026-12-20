import CryptoKit
import DeviceCheck
import Foundation
import os
import TransportKit

private let admissionLog = Logger(subsystem: "com.jerrychaox.neosei.iroh", category: "admission")

/// Gets this device, and the Macs it knows, admitted to our relay, which carries only endpoints the admission
/// service has accepted. A phone proves with App Attest that it runs the real Neosei, then vouches for its Macs
/// with that same key: App Attest isn't available to a Developer ID Mac app, so a Mac is admitted through a phone.
actor RelayAdmission {
    static let shared = RelayAdmission()

    private static let service = URL(string: "https://auth.neosei.app/v1/")!
    private static let keyIDDefault = "relayAttestKeyID"
    /// The key is kept from the moment it exists, so a failed attestation is retried with it, not a new one.
    private static let attestedDefault = "relayAttestKeyAttested"
    private static let admittedDefault = "relayAdmittedEndpoints"

    private let attest = DCAppAttestService.shared
    private let defaults = UserDefaults.standard

    /// Admits whichever of `selfID` and `macIDs` aren't yet. A failure is logged and retried on the next call.
    func admit(selfID: String, macIDs: [String]) async {
        guard attest.isSupported else { return }
        var admitted = Set(defaults.stringArray(forKey: Self.admittedDefault) ?? [])
        var missing = Set(macIDs + [selfID]).subtracting(admitted)
        guard !missing.isEmpty else { return }
        do {
            let keyID: String
            if let stored = defaults.string(forKey: Self.keyIDDefault) {
                keyID = stored
            } else {
                keyID = try await attest.generateKey()
                defaults.set(keyID, forKey: Self.keyIDDefault)
            }
            if !defaults.bool(forKey: Self.attestedDefault) {
                try await attestKey(keyID, for: selfID)
                defaults.set(true, forKey: Self.attestedDefault)
                admitted.insert(selfID)
                missing.remove(selfID)
            }
            if !missing.isEmpty {
                try await vouch(for: missing.sorted(), keyID: keyID)
                admitted.formUnion(missing)
            }
            admissionLog.info("relay admitted \(admitted.count, privacy: .public) endpoints")
        } catch {
            admissionLog.error("relay admission failed: \(error.localizedDescription, privacy: .public)")
            // The service no longer knows the key, or the key itself is gone: start over with a fresh one.
            if case AdmissionError.rejected = error { forgetKey(); admitted = [] }
            if (error as? DCError)?.code == .invalidKey { forgetKey(); admitted = [] }
        }
        defaults.set(Array(admitted), forKey: Self.admittedDefault)
    }

    private func forgetKey() {
        defaults.removeObject(forKey: Self.keyIDDefault)
        defaults.removeObject(forKey: Self.attestedDefault)
    }

    private func attestKey(_ keyID: String, for endpointID: String) async throws {
        let challenge = try await challenge()
        let attestation = try await attest.attestKey(keyID, clientDataHash: Self.hash(challenge, endpointID))
        try await post("attest", [
            "keyId": keyID,
            "attestation": attestation.base64EncodedString(),
            "challenge": challenge.base64EncodedString(),
            "endpointId": endpointID
        ])
    }

    private func vouch(for endpointIDs: [String], keyID: String) async throws {
        let challenge = try await challenge()
        let assertion = try await attest.generateAssertion(
            keyID, clientDataHash: Self.hash(challenge, endpointIDs.joined(separator: ","))
        )
        try await post("vouch", [
            "keyId": keyID,
            "assertion": assertion.base64EncodedString(),
            "challenge": challenge.base64EncodedString(),
            "endpointIds": endpointIDs
        ])
    }

    private func challenge() async throws -> Data {
        let reply = try await post("challenge", [:])
        guard let encoded = reply["challenge"] as? String, let challenge = Data(base64Encoded: encoded) else {
            throw AdmissionError.malformed
        }
        return challenge
    }

    @discardableResult
    private func post(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: Self.service.appending(path: path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw (400..<500).contains(status) ? AdmissionError.rejected(status) : AdmissionError.unavailable(status)
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private static func hash(_ challenge: Data, _ text: String) -> Data {
        Data(SHA256.hash(data: challenge + Data(text.utf8)))
    }
}

private enum AdmissionError: Error {
    case rejected(Int)
    case unavailable(Int)
    case malformed
}
