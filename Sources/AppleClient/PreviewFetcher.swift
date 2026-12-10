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
    private(set) var activeRoute: [MacEntry.ID: ConnectionRoute] = [:]
    /// Name of the other client currently streaming this Mac, if any.
    private(set) var activeClients: [MacEntry.ID: String] = [:]
    /// Reachable, but the host doesn't trust this device yet.
    private(set) var needsPairing: [MacEntry.ID: Bool] = [:]
    /// Entries whose authChallenge hostID matches this exact Mac (hidden to prevent mirror loop).
    private(set) var selfHostIDs: Set<MacEntry.ID> = []

    @ObservationIgnored var onResolvedIdentity: (@MainActor (String, String, MacTarget) -> Void)?
    @ObservationIgnored private var inFlight: Set<MacEntry.ID> = []
    @ObservationIgnored private let cacheDirectory: URL

    private nonisolated static let maxWidth = 960
    private nonisolated static let timeout: Duration = .seconds(3)
    private nonisolated static let lanHeadStart: Duration = .milliseconds(350)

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
        guard !selfHostIDs.contains(mac.id), inFlight.insert(mac.id).inserted else { return }
        let candidates = mac.candidates
        Task {
            defer { inFlight.remove(mac.id) }
            let result = await Self.probeBestRoute(candidates: candidates)
            switch result {
            case .selfHost:
                selfHostIDs.insert(mac.id)
            case let .pairingRequired(route, target, hostID, hostName):
                online[mac.id] = true
                needsPairing[mac.id] = true
                activeRoute[mac.id] = route
                if let hostName, !hostName.isEmpty { hostNames[mac.id] = hostName }
                if let hostID { onResolvedIdentity?(hostID, hostName ?? mac.name, target) }
            case let .frame(route, target, hostID, hostName, jpegData, activeClientName):
                if let hostID { onResolvedIdentity?(hostID, hostName, target) }
                guard let image = PlatformImage(data: jpegData) else {
                    online[mac.id] = false
                    return
                }
                images[mac.id] = image
                online[mac.id] = true
                needsPairing[mac.id] = false
                activeRoute[mac.id] = route
                hostNames[mac.id] = hostName
                activeClients[mac.id] = activeClientName
                let url = cacheURL(for: mac.id)
                Task.detached(priority: .utility) { try? jpegData.write(to: url, options: .atomic) }
            case .unreachable:
                online[mac.id] = false
                activeClients[mac.id] = nil
            }
        }
    }

    func forget(_ id: MacEntry.ID) {
        images[id] = nil
        online[id] = nil
        hostNames[id] = nil
        activeRoute[id] = nil
        activeClients[id] = nil
        needsPairing[id] = nil
        try? FileManager.default.removeItem(at: cacheURL(for: id))
    }

    private func cacheURL(for id: MacEntry.ID) -> URL {
        let safe = String(id.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" })
        return cacheDirectory.appending(path: "\(safe).jpg")
    }

    private enum PreviewResult: Sendable {
        case frame(route: ConnectionRoute, target: MacTarget, hostID: String?, hostName: String, jpeg: Data, activeClientName: String?)
        case pairingRequired(route: ConnectionRoute, target: MacTarget, hostID: String?, hostName: String?)
        case selfHost
        case unreachable
    }

    /// Happy Eyeballs route race: LAN starts immediately, Tailscale starts after a 350ms head-start
    /// (or immediately when no LAN candidate exists). First reachable route wins and cancels the rest.
    private static func probeBestRoute(candidates: [MacRouteCandidate]) async -> PreviewResult {
        guard !candidates.isEmpty else { return .unreachable }
        if candidates.count == 1 {
            return await requestPreview(from: candidates[0])
        }
        let hasLAN = candidates.contains { $0.route == .lan || $0.route == .usb }
        return await withTaskGroup(of: PreviewResult.self) { group in
            for (index, candidate) in candidates.enumerated() {
                let delay: Duration = (hasLAN && candidate.route == .tailscale) ? lanHeadStart : .milliseconds(index * 40)
                group.addTask {
                    if delay > .zero {
                        try? await Task.sleep(for: delay)
                        if Task.isCancelled { return .unreachable }
                    }
                    return await requestPreview(from: candidate)
                }
            }
            var fallback: PreviewResult = .unreachable
            for await result in group {
                switch result {
                case .frame, .selfHost:
                    group.cancelAll()
                    return result
                case .pairingRequired:
                    // Keep racing briefly only if another route might auto-trust; otherwise take it immediately.
                    fallback = result
                    if candidates.count == 1 {
                        group.cancelAll()
                        return result
                    }
                case .unreachable:
                    break
                }
            }
            return fallback
        }
    }

    /// Opens a short-lived control connection, authenticates silently (trusted key or iCloud/Tailscale auto-trust,
    /// never pops a Host approval dialog), then asks for one encrypted `previewFrame`.
    private static func requestPreview(from candidate: MacRouteCandidate) async -> PreviewResult {
        let proxy: TailnetRoute?
        let session: ControlSession
        switch candidate.target {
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
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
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
                        case .rejected, .awaitingApproval:
                            result.resolve(.pairingRequired(
                                route: candidate.route,
                                target: candidate.target,
                                hostID: auth.resolvedHostID,
                                hostName: auth.resolvedHostName
                            ))
                        case .selfHost:
                            result.resolve(.selfHost)
                        case let .passthrough(.previewFrame(hostName, _, _, jpeg, activeClientName)):
                            result.resolve(.frame(
                                route: candidate.route,
                                target: candidate.target,
                                hostID: auth.resolvedHostID,
                                hostName: hostName,
                                jpeg: jpeg,
                                activeClientName: activeClientName
                            ))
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
        } onCancel: {
            result.resolve(.unreachable)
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
