import Foundation
import Network
import SharedCore

/// Length-prefixed framing (4-byte big-endian length + JSON payload) for TCP/QUIC control channels.
public enum ControlFraming {
    public static func encode(_ message: ControlMessage) throws -> Data {
        let json = try JSONEncoder().encode(message)
        var length = UInt32(json.count).bigEndian
        var frame = Data(capacity: 4 + json.count)
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(json)
        return frame
    }

    public static func decodePayload(_ data: Data) throws -> ControlMessage {
        try JSONDecoder().decode(ControlMessage.self, from: data)
    }
}

public enum ConnectionRoute: String, Codable, Sendable {
    case lan
    case tailscale
    case usb
}

public struct DiscoveredHost: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: UInt16
    public let route: ConnectionRoute

    public init(id: String, name: String, host: String, port: UInt16 = NeoseiProtocol.defaultControlPort, route: ConnectionRoute) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.route = route
    }
}

/// Discovers Neosei hosts on the local network via Bonjour (`_neosei._tcp`).
public final class BonjourHostBrowser: @unchecked Sendable {
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "com.neosei.bonjour")

    public init() {}

    public func start(onUpdate: @escaping @Sendable ([NWBrowser.Result]) -> Void) {
        let descriptor = NWBrowser.Descriptor.bonjour(type: NeoseiProtocol.bonjourServiceType, domain: nil)
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: descriptor, using: params)
        browser.browseResultsChangedHandler = { results, _ in
            onUpdate(Array(results))
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }
}
