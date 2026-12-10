import Foundation
import Observation
import SharedCore
import SwiftUI
import TransportKit
#if os(iOS)
import UIKit
typealias PlatformImage = UIImage
#elseif os(macOS)
import AppKit
typealias PlatformImage = NSImage
#endif

extension Image {
    init(platformImage: PlatformImage) {
        #if os(iOS)
        self.init(uiImage: platformImage)
        #else
        self.init(nsImage: platformImage)
        #endif
    }
}

/// Live screen thumbnails per Mac: disk cache first (instant cold start), then a brief control
/// connection that asks the host for one `previewFrame`.
@MainActor
@Observable
final class PreviewFetcher {
    private(set) var images: [MacEntry.ID: PlatformImage] = [:]
    private(set) var online: [MacEntry.ID: Bool] = [:]
    private(set) var hostNames: [MacEntry.ID: String] = [:]
    /// Reachable, but the host doesn't trust this device yet.
    private(set) var needsPairing: [MacEntry.ID: Bool] = [:]
    /// Entries whose authChallenge hostID matches this exact Mac (hidden to prevent mirror loop).
    private(set) var selfHostIDs: Set<MacEntry.ID> = []

    @ObservationIgnored private var inFlight: Set<MacEntry.ID> = []
    @ObservationIgnored private let cacheDirectory: URL

    private nonisolated static let maxWidth = 960
    private nonisolated static let timeout: Duration = .seconds(3)

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        cacheDirectory = caches.appending(path: "previews", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    func isOnline(_ mac: MacEntry) -> Bool { online[mac.id] == true }

    func isSelf(_ mac: MacEntry) -> Bool { selfHostIDs.contains(mac.id) }

    func image(for mac: MacEntry) -> PlatformImage? { images[mac.id] }

    /// Shows cached previews immediately, then refreshes each Mac in the background.
    func refresh(_ macs: [MacEntry]) {
        for mac in macs where images[mac.id] == nil {
            images[mac.id] = (try? Data(contentsOf: cacheURL(for: mac.id))).flatMap(PlatformImage.init(data:))
        }
        macs.forEach(refresh)
    }

    func refresh(_ mac: MacEntry) {
        guard inFlight.insert(mac.id).inserted else { return }
        Task {
            defer { inFlight.remove(mac.id) }
            let result = await Self.requestPreview(from: mac.target)
            if case .selfHost = result {
                selfHostIDs.insert(mac.id)
                return
            }
            if case .pairingRequired = result {
                online[mac.id] = true
                needsPairing[mac.id] = true
                return
            }
            guard case let .frame(hostName, jpegData) = result, let image = PlatformImage(data: jpegData) else {
                online[mac.id] = false
                return
            }
            images[mac.id] = image
            online[mac.id] = true
            needsPairing[mac.id] = false
            hostNames[mac.id] = hostName
            let url = cacheURL(for: mac.id)
            Task.detached(priority: .utility) { try? jpegData.write(to: url, options: .atomic) }
        }
    }

    func forget(_ id: MacEntry.ID) {
        images[id] = nil
        online[id] = nil
        hostNames[id] = nil
        needsPairing[id] = nil
        try? FileManager.default.removeItem(at: cacheURL(for: id))
    }

    private func cacheURL(for id: MacEntry.ID) -> URL {
        let safe = String(id.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" })
        return cacheDirectory.appending(path: "\(safe).jpg")
    }

    private enum PreviewResult: Sendable {
        case frame(hostName: String, jpeg: Data)
        case pairingRequired
        case selfHost
        case unreachable
    }

    /// Opens a short-lived control connection, authenticates silently (trusted key or iCloud auto-trust,
    /// never a pairing code), then asks for one encrypted `previewFrame`.
    private static func requestPreview(from target: MacTarget) async -> PreviewResult {
        let proxy: TailnetRoute?
        let session: ControlSession
        switch target {
        case let .address(host, port):
            let route = TailnetRoute.resolve(host: host, port: port)
            proxy = route
            session = ControlClient.connect(host: route.host, port: route.port)
        case let .service(endpoint):
            proxy = nil
            session = ControlClient.connect(endpoint: endpoint)
        }
        let auth = ClientAuth(session: session, clientName: ClientSession.clientName)
        let result = OneShot<PreviewResult>()
        return await withCheckedContinuation { continuation in
            result.onResolve = { value in
                session.close()
                proxy?.close()
                continuation.resume(returning: value)
            }
            session.start(
                onMessage: { message in
                    switch auth.handle(message) {
                    case .accepted:
                        session.send(.requestPreview(maxWidth: maxWidth))
                    case .rejected:
                        result.resolve(.pairingRequired)
                    case .selfHost:
                        result.resolve(.selfHost)
                    case let .passthrough(.previewFrame(hostName, _, _, jpeg)):
                        result.resolve(.frame(hostName: hostName, jpeg: jpeg))
                    case .passthrough, .consumed:
                        break
                    }
                },
                onClose: { _ in result.resolve(.unreachable) }
            )
            Task {
                try? await Task.sleep(for: timeout)
                result.resolve(.unreachable)
            }
        }
    }
}

private final class OneShot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = false
    var onResolve: ((Value) -> Void)?

    func resolve(_ value: Value) {
        let handler: ((Value) -> Void)? = lock.withLock {
            guard !resolved else { return nil }
            resolved = true
            return onResolve
        }
        handler?(value)
    }
}
