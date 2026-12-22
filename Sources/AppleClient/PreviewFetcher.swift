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
    /// Live Curtain Mode state on the remote Mac (`nil` on headless Macs or legacy hosts).
    private(set) var curtainModes: [MacEntry.ID: Bool] = [:]
    /// Reachable, but the host doesn't trust this device yet.
    private(set) var needsPairing: [MacEntry.ID: Bool] = [:]
    /// Entries whose authChallenge hostID matches this exact Mac (hidden to prevent mirror loop).
    private(set) var selfHostIDs: Set<MacEntry.ID> = []

    @ObservationIgnored var onResolvedIdentity: (@MainActor (String, String, MacTarget) -> Void)?
    /// A Mac that trusts this device just served a preview from this LAN IPv4 (`hostID`, `lanHost`).
    @ObservationIgnored var onTrustedLANHost: (@MainActor (String, String) -> Void)?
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

    func setCurtainMode(_ enabled: Bool?, for id: MacEntry.ID) {
        curtainModes[id] = enabled
    }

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
                if let hostID { onResolvedIdentity?(hostID, hostName ?? mac.name, target) }
                guard Self.answered(as: mac, hostID: hostID) else {
                    online[mac.id] = false
                    return
                }
                online[mac.id] = true
                needsPairing[mac.id] = true
                activeRoute[mac.id] = route
                if let hostName, !hostName.isEmpty { hostNames[mac.id] = hostName }
            case let .frame(route, target, hostID, hostName, jpegData, activeClientName, curtainMode, lanHost):
                if let hostID {
                    onResolvedIdentity?(hostID, hostName, target)
                    if let lanHost { onTrustedLANHost?(hostID, lanHost) }
                }
                guard Self.answered(as: mac, hostID: hostID), let image = PlatformImage(data: jpegData) else {
                    online[mac.id] = false
                    activeClients[mac.id] = nil
                    return
                }
                images[mac.id] = image
                online[mac.id] = true
                needsPairing[mac.id] = false
                activeRoute[mac.id] = route
                hostNames[mac.id] = hostName
                activeClients[mac.id] = activeClientName
                curtainModes[mac.id] = curtainMode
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
        curtainModes[id] = nil
        needsPairing[id] = nil
        try? FileManager.default.removeItem(at: cacheURL(for: id))
    }

    /// False when an address of this card is now held by a different Mac (reassigned IP). Its identity has
    /// been reported to the directory, but its screen must not appear under this card.
    private static func answered(as mac: MacEntry, hostID: String?) -> Bool {
        guard let expected = mac.hostID, let hostID else { return true }
        return hostID == expected
    }

    /// The private IPv4 a LAN route answered from, if it was reached over IPv4.
    private nonisolated static func lanIPv4(of candidate: MacRouteCandidate, session: ControlSession) -> String? {
        guard candidate.route == .lan else { return nil }
        let raw: String? = switch candidate.target {
        case let .address(host, _): host
        case .service: session.remoteHostString
        }
        guard let host = raw?.split(separator: "%").first.map(String.init),
              host.split(separator: ".").count == 4, !host.hasPrefix("127."),
              EmbeddedTailscale.isPrivateLANAddress(host) else { return nil }
        return host
    }

    private func cacheURL(for id: MacEntry.ID) -> URL {
        let safe = String(id.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" })
        return cacheDirectory.appending(path: "\(safe).jpg")
    }

    private enum PreviewResult: Sendable {
        case frame(route: ConnectionRoute, target: MacTarget, hostID: String?, hostName: String, jpeg: Data, activeClientName: String?, curtainMode: Bool?, lanHost: String?)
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
                let delay: Duration = (hasLAN && candidate.route.yieldsToLAN) ? lanHeadStart : .milliseconds(index * 40)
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
        guard !Task.isCancelled else { return .unreachable }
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
        let outcome = OneShot<PreviewResult>()
        session.start(
            onMessage: { message in
                switch auth.handle(message) {
                case .accepted:
                    session.send(.requestPreview(maxWidth: maxWidth))
                case .rejected, .awaitingApproval:
                    outcome.resolve(.pairingRequired(
                        route: candidate.route,
                        target: candidate.target,
                        hostID: auth.resolvedHostID,
                        hostName: auth.resolvedHostName
                    ))
                case .selfHost:
                    outcome.resolve(.selfHost)
                case let .passthrough(.previewFrame(hostName, _, _, jpeg, activeClientName, curtainMode)):
                    outcome.resolve(.frame(
                        route: candidate.route,
                        target: candidate.target,
                        hostID: auth.resolvedHostID,
                        hostName: hostName,
                        jpeg: jpeg,
                        activeClientName: activeClientName,
                        curtainMode: curtainMode,
                        lanHost: lanIPv4(of: candidate, session: session)
                    ))
                case .passthrough, .consumed:
                    break
                }
            },
            onClose: { _ in outcome.resolve(.unreachable) }
        )
        let result = await outcome.wait(timeout: timeout, fallback: .unreachable)
        session.close()
        proxy?.close()
        return result
    }
}

/// A value resolved once, from any thread, for a single waiter. `resolve` may land before `wait` (a task
/// cancelled before its dial even starts), so the waiter is never stranded.
final class OneShot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    private var continuation: CheckedContinuation<Value, Never>?

    func resolve(_ newValue: Value) {
        let waiter: CheckedContinuation<Value, Never>? = lock.withLock {
            guard value == nil else { return nil }
            value = newValue
            defer { continuation = nil }
            return continuation
        }
        waiter?.resume(returning: newValue)
    }

    /// Waits for the value; `fallback` wins on timeout or task cancellation.
    func wait(timeout: Duration, fallback: Value) async -> Value {
        let timer = Task {
            try? await Task.sleep(for: timeout)
            self.resolve(fallback)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready: Value? = lock.withLock {
                    if value == nil { self.continuation = continuation }
                    return value
                }
                if let ready { continuation.resume(returning: ready) }
            }
        } onCancel: {
            self.resolve(fallback)
        }
    }
}
