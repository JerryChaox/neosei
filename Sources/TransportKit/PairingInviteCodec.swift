import Foundation

/// Parsed contents of a Neosei pairing invite copied from a host Mac.
///
/// Format is plain whitespace-separated tokens so invites work across Universal Clipboard, chat apps,
/// and older Neosei clients (`<= 1.6.1`, which read the first non-code token as address and the 6-digit
/// token as pairing code):
/// `<primary-address> [additional-addresses...] [relay=<url>] [<6-digit-code>]`
///
/// Examples:
/// - Multi-route: `100.75.204.89 192.168.1.60 <id>.iroh relay=https://relay-hk.neosei.app/ 797606`
/// - Legacy single-route: `100.75.204.89 797606`
/// - iroh-only with query hint: `<id>.iroh?relay=https://relay-hk.neosei.app/ 797606`
/// - Code-only: `797 606` or `797606`
public struct PairingInvitePayload: Equatable, Sendable {
    public let addresses: [String]
    public let irohRelayURL: String?
    public let code: String?

    public init(addresses: [String], irohRelayURL: String? = nil, code: String? = nil) {
        self.addresses = addresses
        self.irohRelayURL = irohRelayURL
        self.code = code
    }

    public var primaryAddress: String? { addresses.first }
}

public enum PairingInviteCodec {
    private static let relayPrefix = "relay="

    /// Encodes one or more candidate addresses (in priority order), an optional iroh home relay URL hint,
    /// and a 6-digit pairing code into a compact plain-text invite string.
    public static func encode(
        addresses: [String],
        irohRelayURL: String? = nil,
        code: String
    ) -> String {
        var tokens: [String] = []
        var seen: Set<String> = []
        var hasIrohAddress = false

        for raw in addresses {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !isCode(trimmed) else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            if IrohTunnel.endpointID(fromHost: trimmed) != nil {
                hasIrohAddress = true
            }
            tokens.append(trimmed)
        }

        if hasIrohAddress, let relay = IrohRelayPolicy.normalizedRelayURL(irohRelayURL) {
            tokens.append(relayPrefix + relay)
        }

        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanCode.isEmpty {
            tokens.append(cleanCode)
        }
        return tokens.joined(separator: " ")
    }

    /// Parses a single-address, multi-address, query-hinted, or code-only invite string.
    public static func parse(_ text: String) -> PairingInvitePayload {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else {
            return PairingInvitePayload(addresses: [], irohRelayURL: nil, code: nil)
        }

        // Handle split 6-digit codes such as "797 606" copied directly from the formatted code label.
        let joined = tokens.joined()
        if isCode(joined), tokens.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }) {
            return PairingInvitePayload(addresses: [], irohRelayURL: nil, code: joined)
        }

        var addresses: [String] = []
        var seen: Set<String> = []
        var relayURL: String?
        var code: String?

        for token in tokens {
            if isCode(token) {
                if code == nil { code = token }
                continue
            }
            if token.lowercased().hasPrefix(relayPrefix) {
                let rawRelay = String(token.dropFirst(relayPrefix.count))
                if relayURL == nil, let normalized = IrohRelayPolicy.normalizedRelayURL(rawRelay) {
                    relayURL = normalized
                }
                continue
            }
            let (host, inlineRelay) = splitInlineRelayHint(from: token)
            if relayURL == nil, let inlineRelay {
                relayURL = inlineRelay
            }
            guard !host.isEmpty else { continue }
            let key = host.lowercased()
            if seen.insert(key).inserted {
                addresses.append(host)
            }
        }

        return PairingInvitePayload(addresses: addresses, irohRelayURL: relayURL, code: code)
    }

    public static func isCode(_ token: String) -> Bool {
        token.count == 6 && token.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Supports `<endpointID>.iroh?relay=https://...` pasted directly from a link or manual note.
    private static func splitInlineRelayHint(from token: String) -> (host: String, relayURL: String?) {
        guard let qIndex = token.firstIndex(of: "?") else {
            return (token, nil)
        }
        let host = String(token[..<qIndex])
        let query = String(token[token.index(after: qIndex)...])
        var components = URLComponents()
        components.percentEncodedQuery = query
        let rawRelay = components.queryItems?.first(where: { $0.name.lowercased() == "relay" })?.value
        return (host, IrohRelayPolicy.normalizedRelayURL(rawRelay))
    }
}
