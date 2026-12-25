import Darwin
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

    /// Strict parser for automatic clipboard inspection (e.g. opening `+ Add Mac` or pressing `⌘V` on the stage):
    /// succeeds only when every token is a valid host address, `relay=<url>`, or 6-digit pairing code, and at least
    /// one valid address is present. Random prose, web URLs, code snippets, or Fake-IP addresses return `nil`.
    public static func parseClipboard(_ text: String) -> PairingInvitePayload? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 1024 else { return nil }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return nil }

        var addresses: [String] = []
        var seen: Set<String> = []
        var relayURL: String?
        var code: String?

        for token in tokens {
            if isCode(token) {
                guard code == nil else { return nil }
                code = token
                continue
            }
            if token.lowercased().hasPrefix(relayPrefix) {
                let rawRelay = String(token.dropFirst(relayPrefix.count))
                guard relayURL == nil, let normalized = IrohRelayPolicy.normalizedRelayURL(rawRelay) else {
                    return nil
                }
                relayURL = normalized
                continue
            }
            let (host, inlineRelay) = splitInlineRelayHint(from: token)
            guard looksLikeHostAddress(host) else { return nil }
            if let inlineRelay {
                guard relayURL == nil else { return nil }
                relayURL = inlineRelay
            }
            let key = host.lowercased()
            if seen.insert(key).inserted {
                addresses.append(host)
            }
        }

        guard !addresses.isEmpty else { return nil }
        return PairingInvitePayload(addresses: addresses, irohRelayURL: relayURL, code: code)
    }

    /// True if `host` is a valid IPv4 (excluding loopback/unspecified/Fake-IP), IPv6 (excluding loopback/unspecified),
    /// 64-hex `<endpointID>.iroh` address, or `.ts.net` / `.local` hostname.
    public static func looksLikeHostAddress(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("@") else { return false }

        if let endpointID = IrohTunnel.endpointID(fromHost: trimmed) {
            return endpointID.count == 64 && endpointID.allSatisfy(\.isHexDigit)
        }

        var v4 = in_addr()
        if inet_pton(AF_INET, trimmed, &v4) == 1 {
            let ip = UInt32(bigEndian: v4.s_addr)
            if ip == 0 || (ip >> 24) == 127 || IrohRelayPolicy.isFakeIP(trimmed) { return false }
            return true
        }

        let unbracketed = (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))
            ? String(trimmed.dropFirst().dropLast())
            : trimmed
        var v6 = in6_addr()
        if inet_pton(AF_INET6, unbracketed, &v6) == 1 {
            let lower = unbracketed.lowercased()
            return lower != "::" && lower != "::1"
        }

        let lower = trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard lower.hasSuffix(".ts.net") || lower.hasSuffix(".local") else { return false }
        let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { label in
            !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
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
