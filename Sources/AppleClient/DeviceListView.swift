import Foundation
import Network
import Observation
import SharedCore
import SwiftUI
import TransportKit
import UniformTypeIdentifiers

struct MacRouteCandidate: Hashable, Sendable {
    let route: ConnectionRoute
    let target: MacTarget
}

struct MacEntry: Identifiable, Hashable {
    let id: String
    let hostID: String?
    let name: String
    let route: ConnectionRoute
    let candidates: [MacRouteCandidate]

    var target: MacTarget { candidates[0].target }
}

private struct BonjourMac: Hashable {
    let name: String
    let hostID: String?
    let lanIPv4: String?
    let tailscaleHosts: [String]
    let macAddress: String?
    let irohEndpointID: String?
    let irohRelayURL: String?
    let endpoint: NWEndpoint
}

private struct SavedMac: Codable, Identifiable {
    var id = UUID()
    var name: String
    var host: String
    /// Additional candidate addresses from a multi-route invite (LAN, Tailscale, iroh), stored alongside `host`
    /// so older versions still decode `host` cleanly and all routes stay merged on one card before first connect.
    var extraHosts: [String]? = nil
    var port: UInt16 = NeoseiProtocol.defaultControlPort

    var allHosts: [String] {
        var result: [String] = []
        for raw in [host] + (extraHosts ?? []) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !result.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                result.append(trimmed)
            }
        }
        return result
    }
}

@MainActor
@Observable
final class MacDirectory {
    private(set) var discovered: [MacEntry] = []
    /// Incremented whenever the OS network path / VPN state changes, so views re-probe all Macs.
    private(set) var networkGeneration = 0
    private var bonjourMacs: [BonjourMac] = []
    private var saved: [SavedMac]
    private var hostIDByAddress: [String: String]
    private var hostNameByID: [String: String]
    /// Latest Tailscale IP(s) advertised by each Mac via Bonjour TXT or `.welcome`, keyed by permanent `hostID`.
    /// Overwritten whenever the Mac rotates its Tailscale IP so stale addresses never linger.
    private var learnedTailscaleByHostID: [String: [String]]
    /// Ethernet/Wi-Fi MAC advertised by each Mac, kept so Wake-on-LAN still works once it sleeps and drops off Bonjour.
    private var macAddressByHostID: [String: String]
    /// Last LAN IPv4 each Mac that trusts this device answered from. Keeps a LAN-only Mac's card (and its Wake)
    /// once it sleeps and drops off Bonjour; never filled for Macs merely seen on a network.
    private var lanHostByHostID: [String: String]
    /// Macs on this Apple ID discovered via iCloud Keychain (LAN, Tailscale, WoL MAC), independent of Relay.
    private var cloudMacs: [DeviceIdentity.CloudMac] = []
    /// Macs on this Apple ID, from iCloud Keychain: reachable over iroh from any network.
    private var irohMacs: [DeviceIdentity.IrohMac] = []
    /// iroh endpoint ID + home relay hint learned from `.welcome` or trusted LAN sessions (enables cross-Apple-ID roaming).
    private var learnedIrohByHostID: [String: DeviceIdentity.LearnedIrohEndpoint]
    /// Mirrors `IrohTunnel.isEnabled` so toggling Relay off immediately drops `.iroh` candidates from the gallery.
    private var irohEnabled = IrohTunnel.isEnabled

    @ObservationIgnored private let browser = BonjourHostBrowser()
    @ObservationIgnored private let pathWatcher = NetworkPathWatcher()
    @ObservationIgnored private var pathDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var irohEnabledObserver: NSObjectProtocol?
    @ObservationIgnored private var isBrowsing = false
    @ObservationIgnored private static let defaultsKey = "savedMacs"
    @ObservationIgnored private static let hostIDMapKey = "neosei.hostIDByAddress"
    @ObservationIgnored private static let hostNameMapKey = "neosei.hostNameByID"
    @ObservationIgnored private static let learnedTSMapKey = "neosei.tailscaleByHostID"
    @ObservationIgnored private static let learnedIrohMapKey = "neosei.irohByHostID"
    @ObservationIgnored private static let macAddressMapKey = "neosei.macAddressByHostID"
    @ObservationIgnored private static let lanHostMapKey = "neosei.lanHostByHostID"

    init() {
        hostIDByAddress = (UserDefaults.standard.dictionary(forKey: Self.hostIDMapKey) as? [String: String]) ?? [:]
        hostNameByID = (UserDefaults.standard.dictionary(forKey: Self.hostNameMapKey) as? [String: String]) ?? [:]
        learnedTailscaleByHostID = (UserDefaults.standard.dictionary(forKey: Self.learnedTSMapKey) as? [String: [String]]) ?? [:]
        learnedIrohByHostID = UserDefaults.standard.data(forKey: Self.learnedIrohMapKey)
            .flatMap { try? JSONDecoder().decode([String: DeviceIdentity.LearnedIrohEndpoint].self, from: $0) } ?? [:]
        macAddressByHostID = (UserDefaults.standard.dictionary(forKey: Self.macAddressMapKey) as? [String: String]) ?? [:]
        lanHostByHostID = (UserDefaults.standard.dictionary(forKey: Self.lanHostMapKey) as? [String: String]) ?? [:]
        saved = UserDefaults.standard.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([SavedMac].self, from: $0) } ?? []
        for entry in learnedIrohByHostID.values {
            IrohTunnel.shared.rememberRelayHint(entry.relayURL, for: entry.endpointID)
        }
        irohEnabledObserver = NotificationCenter.default.addObserver(
            forName: IrohTunnel.enabledDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.irohEnabled = IrohTunnel.isEnabled
                if self.irohEnabled { self.refreshIrohMacs() }
                self.networkGeneration &+= 1
            }
        }
    }

    /// Idempotent: `BonjourHostBrowser.start` doesn't cancel a browser that is already running, so a second
    /// call (appearing, then the scene turning active) would leak one that keeps reporting results.
    func startBrowsing() {
        guard !isBrowsing else { return }
        isBrowsing = true
        refreshCloudMacs()
        refreshIrohMacs()
        startBonjour()
        pathWatcher.start { [weak self] in
            Task { @MainActor in self?.handleNetworkPathChanged() }
        }
    }

    func restartBrowsing() {
        guard isBrowsing else { return }
        browser.stop()
        refreshCloudMacs()
        refreshIrohMacs()
        startBonjour()
    }

    func stopBrowsing() {
        isBrowsing = false
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        pathWatcher.stop()
        browser.stop()
    }

    private func startBonjour() {
        browser.start { [weak self] results in
            let parsed: [BonjourMac] = results.compactMap { result in
                guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                var hostID: String?
                var lanIPv4: String?
                var tailscaleHosts: [String] = []
                var macAddress: String?
                var irohEndpointID: String?
                var irohRelayURL: String?
                if case let .bonjour(txt) = result.metadata {
                    if let id = txt["id"], !id.isEmpty { hostID = id }
                    if let ip4 = txt["ip4"], !ip4.isEmpty { lanIPv4 = ip4 }
                    if let ts = txt["ts"], !ts.isEmpty {
                        tailscaleHosts = ts.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    }
                    macAddress = txt["mac"].flatMap(MacPowerController.normalizedMACAddress)
                    if let iroh = txt["iroh"], !iroh.isEmpty { irohEndpointID = iroh }
                    if let relay = txt["irohRelay"], !relay.isEmpty { irohRelayURL = relay }
                }
                return BonjourMac(
                    name: name,
                    hostID: hostID,
                    lanIPv4: lanIPv4,
                    tailscaleHosts: tailscaleHosts,
                    macAddress: macAddress,
                    irohEndpointID: irohEndpointID,
                    irohRelayURL: irohRelayURL,
                    endpoint: result.endpoint
                )
            }
            Task { @MainActor in self?.updateDiscovered(parsed) }
        }
    }

    private func handleNetworkPathChanged() {
        pathDebounceTask?.cancel()
        pathDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            self.restartBrowsing()
            self.refreshCloudMacs()
            self.refreshIrohMacs()
            self.networkGeneration &+= 1
            await EmbeddedTailscale.shared.refreshNow()
        }
    }

    private func refreshCloudMacs() {
        Task.detached {
            let macs = DeviceIdentity.cloudMacs()
            await MainActor.run {
                if self.cloudMacs != macs { self.cloudMacs = macs }
                for mac in macs {
                    if let macAddress = mac.macAddress {
                        self.recordMacAddress(macAddress, for: mac.hostID)
                    }
                }
            }
        }
    }

    private func refreshIrohMacs() {
        guard IrohTunnel.isEnabled else { return }
        Task.detached {
            let macs = DeviceIdentity.irohMacs()
            for mac in macs {
                IrohTunnel.shared.rememberRelayHint(mac.relayURL, for: mac.endpointID)
                IrohTunnel.shared.rememberDirectAddresses(mac.directAddresses, for: mac.endpointID)
            }
            await MainActor.run { if self.irohMacs != macs { self.irohMacs = macs } }
        }
        Task { try? await IrohTunnel.shared.start() }
    }

    func add(name: String, host: String) {
        add(name: name, hosts: [host])
    }

    /// Saves one Mac with one or more candidate routes (e.g. Tailscale + LAN + iroh from a copied invite)
    /// and caches any accompanying iroh home relay hint so cross-relay dialing works on the very first attempt.
    func add(name: String, hosts: [String], irohRelayURL: String? = nil) {
        var cleaned: [String] = []
        for raw in hosts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !cleaned.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                cleaned.append(trimmed)
            }
        }
        guard let primary = cleaned.first else { return }

        if let irohRelayURL {
            for host in cleaned {
                if let endpointID = IrohTunnel.endpointID(fromHost: host) {
                    IrohTunnel.shared.rememberRelayHint(irohRelayURL, for: endpointID)
                }
            }
        }

        let incomingKeys = Set(cleaned.map { $0.lowercased() })
        if let existingIdx = saved.firstIndex(where: { item in
            item.allHosts.contains { incomingKeys.contains($0.lowercased()) }
        }) {
            var merged = saved[existingIdx].allHosts
            for host in cleaned where !merged.contains(where: { $0.caseInsensitiveCompare(host) == .orderedSame }) {
                merged.append(host)
            }
            if !name.isEmpty, saved[existingIdx].name == saved[existingIdx].host {
                saved[existingIdx].name = name
            }
            saved[existingIdx].host = merged[0]
            saved[existingIdx].extraHosts = merged.count > 1 ? Array(merged.dropFirst()) : nil
            persist()
            return
        }

        let extras = cleaned.count > 1 ? Array(cleaned.dropFirst()) : nil
        saved.append(SavedMac(name: name.isEmpty ? primary : name, host: primary, extraHosts: extras))
        persist()
    }

    /// Binds a permanent cryptographic `hostID` learned from `.authChallenge` to its address/name so
    /// LAN, built-in Tailscale, and saved IPs for the same physical Mac always merge into one card.
    func recordIdentity(hostID: String, hostName: String, for target: MacTarget) {
        var changed = false
        if !hostName.isEmpty, hostNameByID[hostID] != hostName {
            hostNameByID[hostID] = hostName
            UserDefaults.standard.set(hostNameByID, forKey: Self.hostNameMapKey)
            changed = true
        }
        if case let .address(host, _) = target {
            let key = host.lowercased()
            if hostIDByAddress[key] != hostID {
                hostIDByAddress[key] = hostID
                UserDefaults.standard.set(hostIDByAddress, forKey: Self.hostIDMapKey)
                changed = true
            }
            // A remembered LAN address that now answers as another Mac is no longer where its old owner lives.
            if let stale = lanHostByHostID.first(where: { $0.value == key && $0.key != hostID })?.key {
                lanHostByHostID[stale] = nil
                UserDefaults.standard.set(lanHostByHostID, forKey: Self.lanHostMapKey)
            }
        }
        if changed {
            refreshDiscoveredProjection()
        }
    }

    /// Replaces the cached Tailscale address list for `hostID` whenever the Mac announces a new IP
    /// (via LAN Bonjour TXT or `.welcome`), automatically pruning any old/rotated Tailscale IPs.
    func recordTailscaleHosts(_ hosts: [String], forHostID hostID: String, hostName: String? = nil) {
        if let local = ClientAuth.localHostID, hostID == local { return }
        let clean = hosts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !clean.isEmpty else { return }

        if let hostName, !hostName.isEmpty, hostNameByID[hostID] != hostName {
            hostNameByID[hostID] = hostName
            UserDefaults.standard.set(hostNameByID, forKey: Self.hostNameMapKey)
        }
        let previous = learnedTailscaleByHostID[hostID] ?? []
        if previous != clean {
            learnedTailscaleByHostID[hostID] = clean
            UserDefaults.standard.set(learnedTailscaleByHostID, forKey: Self.learnedTSMapKey)
            // Remove stale Tailscale IP -> hostID bindings that belonged to this hostID.
            let freshSet = Set(clean.map { $0.lowercased() })
            var mapChanged = false
            for old in previous {
                let key = old.lowercased()
                if !freshSet.contains(key), hostIDByAddress[key] == hostID {
                    hostIDByAddress.removeValue(forKey: key)
                    mapChanged = true
                }
            }
            for host in clean {
                let key = host.lowercased()
                if hostIDByAddress[key] != hostID {
                    hostIDByAddress[key] = hostID
                    mapChanged = true
                }
            }
            if mapChanged {
                UserDefaults.standard.set(hostIDByAddress, forKey: Self.hostIDMapKey)
            }
        }
    }

    /// Persists a Mac's iroh endpoint ID (and home relay hint) learned from `.welcome` or a trusted LAN session,
    /// so cross-Apple-ID paired devices roam seamlessly onto iroh once they leave the LAN.
    func recordIroh(endpointID: String, relayURL: String?, forHostID hostID: String, hostName: String? = nil) {
        guard !hostID.isEmpty else { return }
        if let local = ClientAuth.localHostID, hostID == local { return }
        let cleanEndpointID = endpointID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEndpointID.isEmpty else { return }

        if let hostName, !hostName.isEmpty, hostNameByID[hostID] != hostName {
            hostNameByID[hostID] = hostName
            UserDefaults.standard.set(hostNameByID, forKey: Self.hostNameMapKey)
        }
        let previous = learnedIrohByHostID[hostID]
        let updated = previous?.merged(endpointID: cleanEndpointID, relayURL: relayURL)
            ?? DeviceIdentity.LearnedIrohEndpoint(endpointID: cleanEndpointID, relayURL: relayURL)
        IrohTunnel.shared.rememberRelayHint(updated.relayURL, for: updated.endpointID)

        guard previous != updated else { return }
        learnedIrohByHostID[hostID] = updated
        persistLearnedIroh()

        var mapChanged = false
        if let old = previous, old.endpointID != updated.endpointID {
            let oldKey = IrohTunnel.host(for: old.endpointID).lowercased()
            if hostIDByAddress[oldKey] == hostID {
                hostIDByAddress.removeValue(forKey: oldKey)
                mapChanged = true
            }
        }
        let freshKey = IrohTunnel.host(for: updated.endpointID).lowercased()
        if hostIDByAddress[freshKey] != hostID {
            hostIDByAddress[freshKey] = hostID
            mapChanged = true
        }
        if mapChanged {
            UserDefaults.standard.set(hostIDByAddress, forKey: Self.hostIDMapKey)
        }
    }

    func recordMacAddress(_ macAddress: String, for hostID: String) {
        guard !hostID.isEmpty, let normalized = MacPowerController.normalizedMACAddress(macAddress),
              macAddressByHostID[hostID] != normalized else { return }
        macAddressByHostID[hostID] = normalized
        UserDefaults.standard.set(macAddressByHostID, forKey: Self.macAddressMapKey)
    }

    /// Remembers where a Mac that trusts this device lives on the LAN.
    func recordTrustedLANHost(_ host: String, for hostID: String) {
        if let local = ClientAuth.localHostID, hostID == local { return }
        if lanHostByHostID[hostID] != host {
            // A reassigned IP belongs to whichever Mac answers from it now.
            lanHostByHostID = lanHostByHostID.filter { $0.value != host }
            lanHostByHostID[hostID] = host
            UserDefaults.standard.set(lanHostByHostID, forKey: Self.lanHostMapKey)
        }
        if let live = bonjourMacs.first(where: { $0.hostID == hostID }),
           let endpointID = live.irohEndpointID {
            recordIroh(endpointID: endpointID, relayURL: live.irohRelayURL, forHostID: hostID, hostName: live.name)
        }
    }

    /// Learned MAC for `mac`, or the one a matching live Bonjour advert carries while its `hostID` is still unknown.
    func macAddress(for mac: MacEntry) -> String? {
        if let known = mac.hostID.flatMap({ macAddressByHostID[$0] }) { return known }
        let targetKey = Self.nameKey(mac.name)
        let hosts = Set(mac.candidates.compactMap { candidate -> String? in
            if case let .address(host, _) = candidate.target { return host.lowercased() }
            return nil
        })
        return bonjourMacs.first { live in
            guard live.macAddress != nil else { return false }
            if let liveID = live.hostID, let hostID = mac.hostID { return liveID == hostID }
            if let lanIPv4 = live.lanIPv4, hosts.contains(lanIPv4.lowercased()) { return true }
            return !targetKey.isEmpty && Self.nameKey(live.name) == targetKey
        }?.macAddress
    }

    /// One unified card per physical Mac across LAN (Bonjour), built-in Tailscale, and saved IPs.
    /// Candidates inside each card are ordered optimal-first: LAN → neosei-* Tailscale → system/saved Tailscale.
    var allEntries: [MacEntry] {
        struct Bucket {
            var hostID: String?
            var name: String
            var nameKeys: Set<String>
            var candidates: [MacRouteCandidate]
        }

        let localHostID = ClientAuth.localHostID
        var buckets: [Bucket] = []

        func merge(hostID: String?, name: String, candidate: MacRouteCandidate) {
            if let localHostID, let hostID, hostID == localHostID { return }
            let nKey = Self.nameKey(name)
            let resolvedName = hostID.flatMap { hostNameByID[$0] } ?? name
            let resolvedKey = Self.nameKey(resolvedName)
            let candidateHost: String? = {
                if case let .address(host, _) = candidate.target { return host.lowercased() }
                return nil
            }()

            // The bucket that already carries this hostID always wins. Matching by address or name first could
            // hand the hostID to an ID-less bucket ahead of it, leaving two cards with the same `host:` ID.
            let sameHost = hostID.flatMap { id in buckets.firstIndex { $0.hostID == id } }
            if let idx = sameHost ?? buckets.firstIndex(where: { bucket in
                // Two known, different hostIDs are different Macs whatever their addresses or names say.
                if bucket.hostID != nil, hostID != nil { return false }
                if let candidateHost, bucket.candidates.contains(where: { existing in
                    if case let .address(h, _) = existing.target { return h.lowercased() == candidateHost }
                    return false
                }) {
                    return true
                }
                if !nKey.isEmpty, bucket.nameKeys.contains(nKey) { return true }
                return !resolvedKey.isEmpty && bucket.nameKeys.contains(resolvedKey)
            }) {
                if buckets[idx].hostID == nil, let hostID {
                    buckets[idx].hostID = hostID
                    if let known = hostNameByID[hostID] {
                        buckets[idx].name = known
                    }
                }
                if !nKey.isEmpty { buckets[idx].nameKeys.insert(nKey) }
                if !resolvedKey.isEmpty { buckets[idx].nameKeys.insert(resolvedKey) }
                if !buckets[idx].candidates.contains(candidate) {
                    buckets[idx].candidates.append(candidate)
                }
            } else {
                var keys: Set<String> = []
                if !nKey.isEmpty { keys.insert(nKey) }
                if !resolvedKey.isEmpty { keys.insert(resolvedKey) }
                buckets.append(Bucket(
                    hostID: hostID,
                    name: resolvedName,
                    nameKeys: keys,
                    candidates: [candidate]
                ))
            }
        }

        // 1. LAN (Bonjour) — highest priority: direct physical IPv4 first (immune to VM bridges & IPv6 VPN TUN),
        // then Bonjour NWEndpoint for Apple AWDL peer-to-peer Wi-Fi fallback.
        for mac in bonjourMacs {
            let resolvedID = mac.hostID
                ?? mac.lanIPv4.flatMap { hostIDByAddress[$0.lowercased()] }
                ?? mac.tailscaleHosts.compactMap { hostIDByAddress[$0.lowercased()] }.first
            if let lanIPv4 = mac.lanIPv4 {
                merge(
                    hostID: resolvedID,
                    name: mac.name,
                    candidate: MacRouteCandidate(
                        route: .lan,
                        target: .address(host: lanIPv4, port: NeoseiProtocol.defaultControlPort)
                    )
                )
            }
            for tsHost in mac.tailscaleHosts {
                merge(
                    hostID: resolvedID,
                    name: mac.name,
                    candidate: MacRouteCandidate(
                        route: .tailscale,
                        target: .address(host: tsHost, port: NeoseiProtocol.defaultControlPort)
                    )
                )
            }
            merge(
                hostID: resolvedID,
                name: mac.name,
                candidate: MacRouteCandidate(route: .lan, target: .service(mac.endpoint))
            )
        }

        // 1b. LAN Macs that trust this device, remembered so a sleeping one keeps its card for Wake-on-LAN.
        for (hostID, host) in lanHostByHostID {
            merge(
                hostID: hostID,
                name: hostNameByID[hostID] ?? host,
                candidate: MacRouteCandidate(route: .lan, target: .address(host: host, port: NeoseiProtocol.defaultControlPort))
            )
        }

        // 1b2. Relay-free iCloud Keychain auto-discovery (same Apple ID): LAN + Tailscale routes even when Relay is off.
        for mac in cloudMacs {
            if let lanIPv4 = mac.lanIPv4 {
                merge(
                    hostID: mac.hostID,
                    name: mac.name,
                    candidate: MacRouteCandidate(
                        route: .lan,
                        target: .address(host: lanIPv4, port: NeoseiProtocol.defaultControlPort)
                    )
                )
            }
            for tsHost in mac.tailscaleHosts {
                merge(
                    hostID: mac.hostID,
                    name: mac.name,
                    candidate: MacRouteCandidate(
                        route: .tailscale,
                        target: .address(host: tsHost, port: NeoseiProtocol.defaultControlPort)
                    )
                )
            }
        }

        // 1c. Macs reachable over iroh from any network: same Apple ID (iCloud Keychain) plus
        // cross-Apple-ID Macs whose endpoint ID was learned after pairing on LAN.
        if irohEnabled {
            for mac in irohMacs {
                merge(
                    hostID: mac.hostID,
                    name: mac.name,
                    candidate: MacRouteCandidate(
                        route: .iroh,
                        target: .address(host: IrohTunnel.host(for: mac.endpointID), port: NeoseiProtocol.defaultControlPort)
                    )
                )
            }
            for (hostID, learned) in learnedIrohByHostID {
                merge(
                    hostID: hostID,
                    name: hostNameByID[hostID] ?? IrohTunnel.host(for: learned.endpointID),
                    candidate: MacRouteCandidate(
                        route: .iroh,
                        target: .address(host: IrohTunnel.host(for: learned.endpointID), port: NeoseiProtocol.defaultControlPort)
                    )
                )
            }
        }

        // 2. Built-in Tailscale: include any online peer that has been cryptographically verified to speak
        // Neosei (by `hostID` from `.authChallenge`, never by brittle hostname heuristics).
        let tailscale = EmbeddedTailscale.shared
        if tailscale.isRunning {
            for peer in tailscale.peers where peer.online {
                let ip = peer.ip
                guard let knownID = hostIDByAddress[ip.lowercased()] else { continue }
                merge(
                    hostID: knownID,
                    name: hostNameByID[knownID] ?? peer.displayName,
                    candidate: MacRouteCandidate(route: .tailscale, target: .address(host: ip, port: NeoseiProtocol.defaultControlPort))
                )
            }
        }

        // 2b. Tailscale addresses learned automatically from Macs previously seen on LAN or `.welcome`.
        // Enables zero-login 5G failover via system/Clash Tailscale without needing an extra iPhone tsnet node.
        for (hostID, hosts) in learnedTailscaleByHostID {
            guard let firstHost = hosts.first else { continue }
            let name = hostNameByID[hostID] ?? firstHost
            for host in hosts {
                merge(
                    hostID: hostID,
                    name: name,
                    candidate: MacRouteCandidate(route: .tailscale, target: .address(host: host, port: NeoseiProtocol.defaultControlPort))
                )
            }
        }

        // 3. Manually saved Macs (may carry multiple candidate routes from a multi-address invite)
        for item in saved {
            let hosts = item.allHosts
            let knownID = hosts.compactMap { hostIDByAddress[$0.lowercased()] }.first
            let cardName = item.name.isEmpty ? (hosts.first ?? "") : item.name
            for host in hosts {
                let route: ConnectionRoute
                if IrohTunnel.endpointID(fromHost: host) != nil {
                    guard irohEnabled else { continue }
                    route = .iroh
                } else if EmbeddedTailscale.isTailscaleAddress(host) {
                    route = .tailscale
                } else if EmbeddedTailscale.isPrivateLANAddress(host) {
                    route = .lan
                } else {
                    route = .direct
                }
                merge(
                    hostID: knownID,
                    name: cardName,
                    candidate: MacRouteCandidate(route: route, target: .address(host: host, port: item.port))
                )
            }
        }

        return buckets.map { bucket in
            let sortedCandidates = bucket.candidates.sorted { lhs, rhs in
                Self.routePriority(lhs.route) < Self.routePriority(rhs.route)
            }
            let canonicalID: String
            if let hostID = bucket.hostID {
                canonicalID = "host:\(hostID)"
            } else {
                let nKey = Self.nameKey(bucket.name)
                canonicalID = nKey.isEmpty ? "mac:\(bucket.name)" : "name:\(nKey)"
            }
            return MacEntry(
                id: canonicalID,
                hostID: bucket.hostID,
                name: bucket.name,
                route: sortedCandidates[0].route,
                candidates: sortedCandidates
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Returns the latest live route candidates for a Mac (e.g. during mid-session Wi-Fi ↔ 5G failover).
    func candidates(for mac: MacEntry) -> [MacRouteCandidate] {
        let entries = allEntries
        if let hostID = mac.hostID, let live = entries.first(where: { $0.hostID == hostID }) {
            return live.candidates
        }
        if let live = entries.first(where: { $0.id == mac.id }) {
            return live.candidates
        }
        let targetKey = Self.nameKey(mac.name)
        if !targetKey.isEmpty, let live = entries.first(where: { Self.nameKey($0.name) == targetKey }) {
            return live.candidates
        }
        return mac.candidates
    }

    private static func routePriority(_ route: ConnectionRoute) -> Int {
        switch route {
        case .usb: 0
        case .lan: 1
        case .tailscale: 2
        case .iroh: 3
        case .direct: 4
        }
    }

    /// "Mac mini", "mac-mini" and "jiawei’s MacBook Pro" / "jiaweis-macbook-pro" compare equal.
    private static func nameKey(_ name: String) -> String {
        String(name.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    func isSaved(_ mac: MacEntry) -> Bool {
        if let hostID = mac.hostID,
           learnedTailscaleByHostID[hostID] != nil || learnedIrohByHostID[hostID] != nil || lanHostByHostID[hostID] != nil {
            return true
        }
        return saved.contains { item in
            let itemHosts = Set(item.allHosts.map { $0.lowercased() })
            return mac.candidates.contains { candidate in
                if case let .address(host, port) = candidate.target {
                    return itemHosts.contains(host.lowercased()) && port == item.port
                }
                return false
            }
        }
    }

    func remove(_ mac: MacEntry) {
        if let hostID = mac.hostID, learnedTailscaleByHostID.removeValue(forKey: hostID) != nil {
            UserDefaults.standard.set(learnedTailscaleByHostID, forKey: Self.learnedTSMapKey)
        }
        if let hostID = mac.hostID, learnedIrohByHostID.removeValue(forKey: hostID) != nil {
            persistLearnedIroh()
        }
        if let hostID = mac.hostID, macAddressByHostID.removeValue(forKey: hostID) != nil {
            UserDefaults.standard.set(macAddressByHostID, forKey: Self.macAddressMapKey)
        }
        if let hostID = mac.hostID, lanHostByHostID.removeValue(forKey: hostID) != nil {
            UserDefaults.standard.set(lanHostByHostID, forKey: Self.lanHostMapKey)
        }
        let hosts = Set(mac.candidates.compactMap { candidate -> String? in
            if case let .address(host, _) = candidate.target { return host.lowercased() }
            return nil
        })
        saved.removeAll { item in item.allHosts.contains { hosts.contains($0.lowercased()) } }
        persist()
    }

    private func updateDiscovered(_ macs: [BonjourMac]) {
        #if os(macOS)
        let localHostName = Host.current().localizedName
        let localHostID = ClientAuth.localHostID
        #else
        let localHostName: String? = nil
        let localHostID: String? = nil
        #endif
        bonjourMacs = macs.filter { mac in
            if let localHostID, let id = mac.hostID, id == localHostID { return false }
            if let localHostName, mac.name == localHostName { return false }
            return true
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        for mac in bonjourMacs {
            if let hostID = mac.hostID, !mac.tailscaleHosts.isEmpty {
                recordTailscaleHosts(mac.tailscaleHosts, forHostID: hostID, hostName: mac.name)
            }
            if let hostID = mac.hostID, let macAddress = mac.macAddress {
                recordMacAddress(macAddress, for: hostID)
            }
            if let hostID = mac.hostID, let endpointID = mac.irohEndpointID {
                if irohMacs.contains(where: { $0.hostID == hostID }) {
                    IrohTunnel.shared.rememberRelayHint(mac.irohRelayURL, for: endpointID)
                }
                // Refresh iroh endpoint / relay hint only for Macs already trusted by this device, so transient
                // strangers seen on public Wi-Fi are never persisted into the home stage.
                if learnedIrohByHostID[hostID] != nil || lanHostByHostID[hostID] != nil {
                    recordIroh(endpointID: endpointID, relayURL: mac.irohRelayURL, forHostID: hostID, hostName: mac.name)
                }
            }
        }
        refreshDiscoveredProjection()
    }

    private func refreshDiscoveredProjection() {
        discovered = bonjourMacs.map { mac in
            MacEntry(
                id: mac.hostID.map { "host:\($0)" } ?? "bonjour:\(mac.name)",
                hostID: mac.hostID,
                name: mac.hostID.flatMap { hostNameByID[$0] } ?? mac.name,
                route: .lan,
                candidates: [MacRouteCandidate(route: .lan, target: .service(mac.endpoint))]
            )
        }
    }

    /// Online macOS Tailscale peers not yet cryptographically verified to run Neosei (probed silently on
    /// port 47910; zero hostname matching — only peers replying with a non-self Neosei `hostID` ever show up).
    var unverifiedTailnetPeers: [MacEntry] {
        let tailscale = EmbeddedTailscale.shared
        guard tailscale.isRunning else { return [] }
        let savedHosts = Set(saved.flatMap { $0.allHosts.map { $0.lowercased() } })
        return tailscale.onlineMacPeers.compactMap { peer in
            let ipKey = peer.ip.lowercased()
            guard hostIDByAddress[ipKey] == nil, !savedHosts.contains(ipKey) else { return nil }
            return MacEntry(
                id: "probe:\(peer.ip)",
                hostID: nil,
                name: peer.displayName,
                route: .tailscale,
                candidates: [MacRouteCandidate(route: .tailscale, target: .address(host: peer.ip, port: NeoseiProtocol.defaultControlPort))]
            )
        }
    }

    var onlineTailnetMacCount: Int {
        let tailscale = EmbeddedTailscale.shared
        let confirmedHostIDs = Set(tailscale.peers.compactMap { peer -> String? in
            guard peer.online, let id = hostIDByAddress[peer.ip.lowercased()], id != ClientAuth.localHostID else { return nil }
            return id
        })
        return confirmedHostIDs.count
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private func persistLearnedIroh() {
        if let data = try? JSONEncoder().encode(learnedIrohByHostID) {
            UserDefaults.standard.set(data, forKey: Self.learnedIrohMapKey)
        }
    }
}

#if os(macOS)
extension FocusedValues {
    /// The home stage's side panel for this Mac as a host; absent while a Mac is open.
    @Entry var hostSettingsShown: Binding<Bool>?
}

/// Settings… (⌘,) in the app menu: from a menu item it works wherever focus is, even inside the panel.
struct HostSettingsCommand: View {
    @FocusedValue(\.hostSettingsShown) private var shown

    var body: some View {
        Button("Settings…") { withAnimation { shown?.wrappedValue.toggle() } }
            .keyboardShortcut(",")
            .disabled(shown == nil)
    }
}
#endif

struct DeviceListView: View {
    let directory: MacDirectory
    let previews: PreviewFetcher
    /// Opens a Mac, presenting a pairing code when one came with it.
    let onConnect: (MacEntry, String?) -> Void

    @State private var showAddSheet = false
    @State private var showTailscale = false
    @AppStorage("neosei.tailscalePromptDismissed") private var dismissedTailscalePrompt = false
    @State private var statusToast: StatusToast?
    @State private var toastDismissal: Task<Void, Never>?
    @State private var unlockSetup: UnlockSetup?
    @State private var sawNeedsLogin = false
    @State private var focusedID: MacEntry.ID?
    @State private var copiedInvite = false
    /// The clipboard change last offered and then pasted or dismissed: an invite is offered once.
    @State private var handledInviteChange = -1
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #else
    @Environment(HostServer.self) private var host
    @Environment(Permissions.self) private var permissions
    @SceneStorage("neosei.showsHostSettings") private var showsHostSettings = false
    #endif

    private var tailscale: EmbeddedTailscale { .shared }
    private var macs: [MacEntry] { directory.allEntries.filter { !previews.isSelf($0) } }

    private var focusedMac: MacEntry? {
        macs.first { $0.id == focusedID } ?? macs.first
    }

    var body: some View {
        GeometryReader { geo in
            #if os(iOS)
            let metrics = GalleryMetrics(compact: sizeClass == .compact, cornered: geo.safeAreaInsets.top < 20)
            // Wider than any rounded corner: the window controls of a resizable iPad window, which
            // needs no title beside them, as on the Mac.
            let showsTitle = geo.containerCornerInsets.topLeading.width < 44
            #else
            let metrics = GalleryMetrics(compact: false, cornered: false)
            let showsTitle = false
            #endif
            stage(metrics, size: geo.size)
                .overlay(alignment: .top) { topChrome(metrics, showsTitle: showsTitle) }
        }
            .background { AmbientBackdrop(image: focusedMac.flatMap(previews.image(for:))) }
            .overlay(alignment: .bottom) { tailscalePromptPill }
            // The same dark stage as the stream, so opening a Mac never flashes white.
            .preferredColorScheme(.dark)
            .sheet(isPresented: $showTailscale) {
                NetworkSheet(onlineMacCount: directory.onlineTailnetMacCount)
            }
            .sheet(item: $unlockSetup) { setup in
                BiometricPasswordSheet(hostID: setup.hostID, hostName: setup.hostName) {
                    showToast("\(MacPowerController.biometry.name) Unlock")
                }
            }
            .sheet(isPresented: $showAddSheet) {
                AddMacSheet { name, hosts, irohRelayURL, code in
                    directory.add(name: name, hosts: hosts, irohRelayURL: irohRelayURL)
                    previews.refresh(directory.allEntries)
                    if let code, let mac = entry(matchingAnyOf: hosts) {
                        onConnect(mac, code)
                    }
                }
            }
            #if os(macOS)
            .onPasteCommand(of: [.plainText]) { providers in
                guard let provider = providers.first else { return }
                _ = provider.loadObject(ofClass: String.self) { text, _ in
                    guard let text else { return }
                    Task { @MainActor in
                        guard let invite = PairingInvite.parseClipboard(text) else { return }
                        handleInvite()
                        directory.add(name: "", hosts: invite.addresses, irohRelayURL: invite.irohRelayURL)
                        previews.refresh(directory.allEntries)
                        if let mac = entry(matchingAnyOf: invite.addresses) {
                            onConnect(mac, invite.code)
                        }
                    }
                }
            }
            #endif
            .onAppear {
                previews.onResolvedIdentity = { [directory] hostID, hostName, target in
                    directory.recordIdentity(hostID: hostID, hostName: hostName, for: target)
                }
                previews.onTrustedLANHost = { [directory] hostID, host in
                    directory.recordTrustedLANHost(host, for: hostID)
                }
                directory.startBrowsing()
                previews.refresh(macs)
                previews.refresh(directory.unverifiedTailnetPeers)
                if case .needsLogin = tailscale.state { sawNeedsLogin = true }
            }
            .onDisappear(perform: directory.stopBrowsing)
            .onChange(of: macs.map(\.id)) { previews.refresh(macs) }
            .onChange(of: directory.unverifiedTailnetPeers.map(\.id)) {
                previews.refresh(directory.unverifiedTailnetPeers)
            }
            .onChange(of: directory.networkGeneration) {
                previews.refresh(macs)
                previews.refresh(directory.unverifiedTailnetPeers)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    #if os(iOS)
                    tailscale.setPollingPaused(false)
                    #else
                    permissions.refresh()
                    #endif
                    directory.startBrowsing()
                    previews.refresh(macs)
                    previews.refresh(directory.unverifiedTailnetPeers)
                    Task { await tailscale.refreshNow() }
                } else {
                    directory.stopBrowsing()
                    #if os(iOS)
                    tailscale.setPollingPaused(true)
                    #endif
                }
            }
            .task(id: scenePhase) {
                // Self-healing probe, alive only while foregrounded. Restarted on every phase change: a
                // long-lived task would keep reading the `scenePhase` it was created with.
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(10))
                    guard !Task.isCancelled else { break }
                    let offline = macs.filter { !previews.isOnline($0) }
                    if !offline.isEmpty {
                        previews.refresh(offline)
                    }
                }
            }
            .task(id: scenePhase) {
                // Reading the clipboard's change count and types asks no permission; its content is read
                // only through the system Paste button.
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    let offered = PairingInvite.changeCount != handledInviteChange && PairingInvite.isOnPasteboard
                    if offered != copiedInvite {
                        withAnimation(.spring(duration: 0.35)) { copiedInvite = offered }
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            .onChange(of: tailscale.state) { _, newState in
                switch newState {
                case .needsLogin:
                    sawNeedsLogin = true
                case .running:
                    guard sawNeedsLogin else { break }
                    sawNeedsLogin = false
                    showToast("Tailscale")
                default:
                    break
                }
            }
            .animation(.spring(duration: 0.4, bounce: 0.2), value: tailscale.state)
            .animation(.spring(duration: 0.35, bounce: 0.15), value: dismissedTailscalePrompt)
            #if os(macOS)
            .inspector(isPresented: $showsHostSettings) {
                ScrollView {
                    HostSettings(host: host, permissions: permissions)
                        .padding(16)
                }
                .scrollBounceBehavior(.basedOnSize)
                .safeAreaInset(edge: .bottom) {
                    HStack {
                        Spacer()
                        UpdateButton(updates: host.updates)
                    }
                    .padding(12)
                }
                .inspectorColumnWidth(min: 260, ideal: 280, max: 340)
            }
            .focusedSceneValue(\.hostSettingsShown, $showsHostSettings)
            .toolbar(removing: .title)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            #endif
    }

    // MARK: Layout

    private func stage(_ metrics: GalleryMetrics, size: CGSize) -> some View {
        ScrollView {
            Group {
                if macs.isEmpty {
                    EmptyStage { showAddSheet = true }
                        .frame(maxWidth: 640)
                } else if macs.count == 1, let mac = macs.first {
                    card(mac)
                        .frame(maxWidth: 640)
                } else {
                    LazyVGrid(columns: metrics.columns(for: macs.count, in: size.width), spacing: metrics.spacing) {
                        ForEach(macs, content: card)
                    }
                }
            }
            .padding(.vertical, metrics.spacing)
            // One or two Macs sit centred like a showcase; more flow down from under the chrome.
            .frame(maxWidth: .infinity, minHeight: macs.count <= 2 ? size.height - metrics.chromeHeight : nil)
            .padding(.top, metrics.chromeHeight)
        }
        .contentMargins(.horizontal, metrics.edge, for: .scrollContent)
        .scrollIndicators(.hidden)
        .refreshable {
            directory.restartBrowsing()
            previews.refresh(macs)
            await tailscale.refreshNow()
        }
    }

    private func card(_ mac: MacEntry) -> some View {
        let curtainMode = previews.curtainModes[mac.id]
        return PreviewCard(
            name: displayName(mac),
            route: previews.activeRoute[mac.id] ?? mac.route,
            isOnline: previews.isOnline(mac),
            needsPairing: previews.needsPairing[mac.id] == true,
            activeClientName: previews.activeClients[mac.id],
            curtainMode: curtainMode,
            image: previews.image(for: mac),
            onToggleCurtain: curtainMode.map { current in
                { toggleCurtain(!current, on: mac) }
            }
        ) {
            onConnect(mac, nil)
        }
        .contextMenu {
            let macAddress = directory.macAddress(for: mac)
            let isReachable = previews.isOnline(mac) && previews.needsPairing[mac.id] != true
            // Sections, not dividers: a group that isn't shown leaves no stray separator behind.
            if macAddress != nil || isReachable {
                Section {
                    if isReachable, let curtainMode {
                        Button(
                            curtainMode ? "Lift Curtain" : "Curtain Mode",
                            systemImage: curtainMode ? "eye" : "eye.slash.fill"
                        ) {
                            toggleCurtain(!curtainMode, on: mac)
                        }
                    }
                    Button("Wake", systemImage: "bolt.fill") { power(.wake, "Wake", on: mac, macAddress: macAddress) }
                    if isReachable {
                        Button("Lock Mac", systemImage: "lock.fill") { power(.lock, "Lock", on: mac) }
                        Button("Sleep Mac", systemImage: "moon.fill") { power(.sleep, "Sleep", on: mac) }
                    }
                }
            }
            if let hostID = mac.hostID {
                let biometry = MacPowerController.biometry
                Section {
                    Button(
                        MacPowerController.shared.hasSavedPassword(for: hostID) ? "\(biometry.name) Unlock" : "Set \(biometry.name) Unlock",
                        systemImage: biometry.symbol
                    ) {
                        unlockSetup = UnlockSetup(hostID: hostID, hostName: displayName(mac))
                    }
                }
            }
            Section {
                Button("Refresh", systemImage: "arrow.clockwise") { previews.refresh(mac) }
                if directory.isSaved(mac) {
                    Button("Remove", systemImage: "trash", role: .destructive) {
                        previews.forget(mac.id)
                        directory.remove(mac)
                        if let hostID = mac.hostID {
                            MacPowerController.shared.deletePassword(for: hostID)
                        }
                    }
                }
            }
        }
        .onHover { if $0 { focusedID = mac.id } }
    }

    private func toggleCurtain(_ enabled: Bool, on mac: MacEntry) {
        let previous = previews.curtainModes[mac.id]
        previews.setCurtainMode(enabled, for: mac.id)
        let candidates = directory.candidates(for: mac)
        Task {
            let confirmed = await MacPowerController.shared.setCurtainMode(enabled, to: candidates)
            if let confirmed {
                previews.setCurtainMode(confirmed, for: mac.id)
            } else {
                previews.setCurtainMode(previous, for: mac.id)
                showToast("Curtain Mode", succeeded: false)
            }
        }
    }

    private func power(_ action: PowerAction, _ title: String, on mac: MacEntry, macAddress: String? = nil) {
        let candidates = directory.candidates(for: mac)
        Task {
            let controller = MacPowerController.shared
            let sent = action == .wake
                ? await controller.wake(macAddress: macAddress, candidates: candidates)
                : await controller.sendPowerAction(action, to: candidates)
            showToast(title, succeeded: sent)
            // Give the Mac time to wake / lock / drop off the network before re-probing its card.
            try? await Task.sleep(for: action == .sleep ? .seconds(5) : .seconds(1.5))
            previews.refresh(mac)
        }
    }

    private func handleInvite() {
        handledInviteChange = PairingInvite.changeCount
        withAnimation(.spring(duration: 0.35)) { copiedInvite = false }
    }

    /// Adds the Mac a pasted invite names (merging all candidate routes and any iroh relay hint),
    /// and opens it with the invite's code.
    private func addCopiedMac(_ text: String) {
        handleInvite()
        let invite = PairingInvite.parse(text)
        guard !invite.addresses.isEmpty else {
            showToast("Copied Mac", succeeded: false)
            return
        }
        directory.add(name: "", hosts: invite.addresses, irohRelayURL: invite.irohRelayURL)
        guard let mac = entry(matchingAnyOf: invite.addresses) else { return }
        onConnect(mac, invite.code)
    }

    private func entry(matchingAnyOf addresses: [String]) -> MacEntry? {
        let targets = Set(addresses.map { $0.lowercased() })
        return directory.allEntries.first { mac in
            mac.candidates.contains { candidate in
                if case let .address(host, _) = candidate.target { return targets.contains(host.lowercased()) }
                return false
            }
        }
    }

    private func showToast(_ title: String, succeeded: Bool = true) {
        toastDismissal?.cancel()
        withAnimation(.spring(duration: 0.35)) { statusToast = StatusToast(title: title, succeeded: succeeded) }
        toastDismissal = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(.spring(duration: 0.35)) { statusToast = nil }
        }
    }

    /// Macs saved without a name carry a host string; prefer the host's own name once known.
    private func displayName(_ mac: MacEntry) -> String {
        let isRawHostName = mac.candidates.contains { candidate in
            if case let .address(host, _) = candidate.target {
                return mac.name.caseInsensitiveCompare(host) == .orderedSame
            }
            return false
        }
        guard isRawHostName else { return mac.name }
        if let resolved = previews.hostNames[mac.id] { return resolved }
        if let endpointID = IrohTunnel.endpointID(fromHost: mac.name), endpointID.count > 12 {
            return "\(endpointID.prefix(10))….iroh"
        }
        return mac.name
    }

    // MARK: Chrome

    private func topChrome(_ metrics: GalleryMetrics, showsTitle: Bool) -> some View {
        GlassEffectContainer(spacing: 12) {
            HStack {
                if showsTitle {
                    Text("Neosei")
                        .font(.title2.weight(.semibold))
                }
                Spacer()
                Button { showTailscale = true } label: {
                    TailscaleMark(size: 18)
                        .frame(width: 44, height: 44)
                        .overlay(alignment: .topTrailing) {
                            Circle()
                                .fill(NetworkSheet.statusColor(EmbeddedTailscale.shared.state))
                                .frame(width: 7, height: 7)
                                .offset(x: -9, y: 9)
                                .allowsHitTesting(false)
                        }
                        .contentShape(.circle)
                }
                .accessibilityLabel("Network")
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                Button { showAddSheet = true } label: {
                    Image(systemName: "plus")
                        .font(.title3.weight(.medium))
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .accessibilityLabel("Add Mac")
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                #if os(macOS)
                Button {
                    withAnimation { showsHostSettings.toggle() }
                } label: {
                    Image(systemName: "gearshape")
                        .font(.title3.weight(.medium))
                        .frame(width: 44, height: 44)
                        .overlay(alignment: .topTrailing) {
                            if let color = hostAttention {
                                Circle()
                                    .fill(color)
                                    .frame(width: 7, height: 7)
                                    .offset(x: -9, y: 9)
                                    .allowsHitTesting(false)
                            }
                        }
                        .contentShape(.circle)
                }
                .accessibilityLabel("Settings")
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .help("Settings")
                #endif
            }
        }
        .padding(.horizontal, metrics.edge)
        .padding(.top, metrics.chromeTop)
    }

    #if os(macOS)
    /// Orange while this Mac still lacks a permission it needs to be controlled; else green while an update waits.
    private var hostAttention: Color? {
        if permissions.needsAttention { return .orange }
        if case .available = host.updates.state { return .green }
        return nil
    }
    #endif

    /// True with no Mac at all, or once one with a Tailscale route has been probed and is unreachable:
    /// the device has no active system/Clash Tailscale VPN and could benefit from built-in tsnet.
    private var couldUseTailscale: Bool {
        macs.isEmpty || macs.contains { mac in
            previews.online[mac.id] == false && mac.candidates.contains { $0.route == .tailscale }
        }
    }

    @ViewBuilder
    private var tailscalePromptPill: some View {
        if let statusToast {
            HStack(spacing: 8) {
                Image(systemName: statusToast.succeeded ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(statusToast.succeeded ? .green : .orange)
                Text(statusToast.title)
                    .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .fixedSize()
            .glassEffect(.regular, in: .capsule)
            .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if copiedInvite {
            HStack(spacing: 10) {
                Image(systemName: "desktopcomputer")
                    .font(.subheadline.weight(.semibold))
                Text("Copied Mac")
                    .font(.subheadline.weight(.medium))
                PasteButton(payloadType: String.self) { strings in
                    Task { @MainActor in addCopiedMac(strings.first ?? "") }
                }
                .labelStyle(.titleOnly)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                Button { handleInvite() } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(.circle)
                }
                .accessibilityLabel("Dismiss")
                .buttonStyle(.plain)
            }
            .padding(.leading, 16)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
            .fixedSize()
            .glassEffect(.regular.interactive(), in: .capsule)
            .shadow(color: .black.opacity(0.28), radius: 20, y: 10)
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if case let .needsLogin(url) = tailscale.state, !dismissedTailscalePrompt {
            HStack(spacing: 10) {
                TailscaleMark(size: 15)
                Text("Tailscale")
                    .font(.subheadline.weight(.medium))
                Button("Sign in") {
                    openURL(url)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                Button {
                    dismissedTailscalePrompt = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(.circle)
                }
                .accessibilityLabel("Dismiss")
                .buttonStyle(.plain)
            }
            .padding(.leading, 16)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
            .fixedSize()
            .glassEffect(.regular.interactive(), in: .capsule)
            .shadow(color: .black.opacity(0.28), radius: 20, y: 10)
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if tailscale.state == .stopped, !dismissedTailscalePrompt, directory.discovered.isEmpty, couldUseTailscale {
            HStack(spacing: 10) {
                TailscaleMark(size: 15)
                Text("Tailscale")
                    .font(.subheadline.weight(.medium))
                Button("Enable") {
                    #if os(macOS)
                    tailscale.start(hostname: Host.current().localizedName ?? "mac", hostMode: true)
                    #else
                    tailscale.start(hostname: UIDevice.current.name, hostMode: false)
                    #endif
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                Button {
                    dismissedTailscalePrompt = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(.circle)
                }
                .accessibilityLabel("Dismiss")
                .buttonStyle(.plain)
            }
            .padding(.leading, 16)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
            .fixedSize()
            .glassEffect(.regular.interactive(), in: .capsule)
            .shadow(color: .black.opacity(0.28), radius: 20, y: 10)
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Margins shared by the chrome and the cards, so the title and the Add button line up with the grid.
private struct GalleryMetrics {
    let edge: CGFloat
    let chromeTop: CGFloat
    let spacing: CGFloat
    private let compact: Bool

    var chromeHeight: CGFloat { chromeTop + 44 }

    /// As many columns as fit, and never more than there are Macs: a short row sits centred
    /// instead of flush left beside an empty column.
    func columns(for count: Int, in width: CGFloat) -> [GridItem] {
        guard !compact else { return [GridItem(.flexible())] }
        let fitting = Int((width - edge * 2 + spacing) / (320 + spacing))
        return Array(
            repeating: GridItem(.flexible(maximum: 560), spacing: spacing),
            count: max(1, min(count, fitting))
        )
    }

    /// `cornered`: no status bar above the page, so the title sits in the screen's own rounded corner.
    init(compact: Bool, cornered: Bool) {
        self.compact = compact
        if compact {
            edge = 20
            chromeTop = cornered ? 18 : 12
            spacing = 20
        } else {
            edge = cornered ? 36 : 32
            chromeTop = cornered ? 28 : 12
            spacing = 24
        }
    }
}

private struct StatusToast: Equatable {
    let title: String
    let succeeded: Bool
}

private struct UnlockSetup: Identifiable {
    let hostID: String
    let hostName: String

    var id: String { hostID }
}

// MARK: - Preview card

private struct PreviewCard: View {
    let name: String
    let route: ConnectionRoute
    let isOnline: Bool
    let needsPairing: Bool
    let activeClientName: String?
    let curtainMode: Bool?
    let image: PlatformImage?
    let onToggleCurtain: (() -> Void)?
    let action: () -> Void

    static let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)

    var body: some View {
        Button(action: action) {
            // With no picture yet, a sleeping display.
            LinearGradient(colors: [Color(white: 0.13), Color(white: 0.08)], startPoint: .top, endPoint: .bottom)
                .frame(maxWidth: .infinity)
                .aspectRatio(16 / 10, contentMode: .fit)
                .overlay {
                    if let image {
                        Image(platformImage: image)
                            .resizable()
                            .scaledToFill()
                            .opacity(isOnline ? 1 : 0.55)
                            .saturation(isOnline ? 1 : 0.6)
                            .overlay { legibilityScrim }
                    } else if !needsPairing {
                        Image(systemName: deviceSymbol)
                            .font(.system(size: 44, weight: .light))
                            .foregroundStyle(.white.opacity(0.25))
                    }
                }
                .clipShape(Self.shape)
                .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
                .overlay { Self.shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
                .overlay {
                    if needsPairing { connectPill }
                }
                .overlay(alignment: .topTrailing) {
                    if let activeClientName, !needsPairing, isOnline {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(.orange)
                                .frame(width: 7, height: 7)
                            Text(activeClientName)
                                .lineLimit(1)
                        }
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .fixedSize()
                        .glassEffect(.regular, in: .capsule)
                        .padding(12)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    caption
                        .padding(.leading, 12)
                        .padding(.bottom, 12)
                        .padding(.trailing, showsCurtainButton ? (curtainMode == true ? 116 : 60) : 12)
                }
                .contentShape(Self.shape)
        }
        .buttonStyle(PressScaleStyle())
        .overlay(alignment: .bottomTrailing) {
            if showsCurtainButton, let curtain = curtainMode, let onToggleCurtain {
                Button(action: onToggleCurtain) {
                    HStack(spacing: 6) {
                        Image(systemName: curtain ? "eye.slash.fill" : "eye.slash")
                            .contentTransition(.symbolEffect(.replace))
                        if curtain {
                            Text("Curtain")
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(curtain ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
                    .padding(.horizontal, curtain ? 12 : 0)
                    .frame(minWidth: 36, minHeight: 36)
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
                .accessibilityLabel(curtain ? "Lift Curtain" : "Curtain Mode")
                #if os(macOS)
                .help(curtain ? "Mac display blacked out — click to restore" : "Black out Mac's display")
                #endif
                .animation(.spring(duration: 0.25), value: curtain)
                .padding(12)
            }
        }
        .accessibilityLabel(name)
    }

    private var showsCurtainButton: Bool {
        isOnline && !needsPairing && curtainMode != nil && onToggleCurtain != nil
    }

    /// Keeps the caption readable over a bright wallpaper, and dims a Mac that still needs pairing.
    private var legibilityScrim: some View {
        ZStack {
            if needsPairing { Color.black.opacity(0.35) }
            LinearGradient(
                stops: [.init(color: .clear, location: 0.65), .init(color: .black.opacity(0.28), location: 1)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    private var connectPill: some View {
        HStack(spacing: 6) {
            Image(systemName: "hand.raised.fill")
            Text("Connect")
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .fixedSize()
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var caption: some View {
        HStack(spacing: 8) {
            Image(systemName: deviceSymbol)
            Text(name)
                .lineLimit(1)
            routeBadge
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
    }

    private var deviceSymbol: String {
        let lower = name.lowercased()
        if lower.contains("macbook") || lower.contains("laptop") { return "laptopcomputer" }
        if lower.contains("mini") { return "macmini" }
        if lower.contains("studio") { return "macstudio" }
        return "desktopcomputer"
    }

    @ViewBuilder
    private var routeBadge: some View {
        if !isOnline {
            Image(systemName: "wifi.slash")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        } else {
            switch route {
            case .lan:
                Image(systemName: "wifi")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
            case .tailscale:
                TailscaleMark(size: 13)
            case .iroh:
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.blue)
            case .usb:
                Image(systemName: "cable.connector")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
            case .direct:
                Image(systemName: "globe")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.blue)
            }
        }
    }
}

/// Iconic 3×3 Tailscale dot-grid mark (`T` pattern), rendered at full crisp contrast on glass.
struct TailscaleMark: View {
    let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    // Row-major lit mask for Tailscale's 3×3 logo.
    private static let lit: [[Bool]] = [
        [false, false, false],
        [true,  true,  true],
        [false, true,  false],
    ]

    var body: some View {
        let ink: Color = colorScheme == .dark ? .white : .black
        let spacing = size * 0.11
        let dot = (size - spacing * 2) / 3
        VStack(spacing: spacing) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: spacing) {
                    ForEach(0..<3, id: \.self) { col in
                        Circle()
                            .fill(Self.lit[row][col] ? ink : ink.opacity(0.38))
                            .frame(width: dot, height: dot)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(duration: 0.3, bounce: 0.3), value: configuration.isPressed)
    }
}

/// No Mac yet: the display the first one will light up, and the few steps that get it there.
private struct EmptyStage: View {
    let onAdd: () -> Void

    private static let macApp = URL(string: "https://github.com/JerryChaox/neosei/releases/latest/download/Neosei.dmg")!
    #if os(macOS)
    private static let iOSApp = URL(string: "https://apps.apple.com/app/id6846370761")!
    @Environment(HostServer.self) private var host
    @Environment(Permissions.self) private var permissions
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        VStack(spacing: 20) {
            Button(action: onAdd) {
                LinearGradient(colors: [Color(white: 0.13), Color(white: 0.08)], startPoint: .top, endPoint: .bottom)
                    .frame(maxWidth: .infinity)
                    .aspectRatio(16 / 10, contentMode: .fit)
                    .overlay {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 44, weight: .light))
                            .foregroundStyle(.white.opacity(0.25))
                    }
                    .clipShape(PreviewCard.shape)
                    .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
                    .overlay { PreviewCard.shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
                    .overlay(alignment: .bottomLeading) {
                        HStack(spacing: 8) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .symbolEffect(.variableColor.iterative, options: .repeating)
                            Text("Looking for Macs")
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                        .padding(12)
                    }
                    .contentShape(PreviewCard.shape)
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel("Looking for Macs")
            .accessibilityHint("Add Mac")
            #if os(macOS)
            // Small enough that the steps under it fit a short window: on a Mac they are the point.
            .frame(maxWidth: 300)
            #endif
            VStack(spacing: 8) {
                steps
            }
            #if os(macOS)
            .frame(maxWidth: 440)
            #endif
        }
    }

    #if os(iOS)
    @ViewBuilder
    private var steps: some View {
        GuideStep(1, "Install Neosei on your Mac") {
            ShareLink(item: Self.macApp) {
                Label("Send", systemImage: "square.and.arrow.up")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        GuideStep(2, "Open it and allow Screen and Control") { EmptyView() }
        GuideStep(3, "Your Mac appears here") {
            InfoButton("About finding your Mac", "Signed in to the **same Apple ID**, your Mac appears here on any network. Otherwise, join the same Wi-Fi as the Mac, then enter the 6-digit code shown under Neosei in its menu bar.")
        }
    }
    #else
    @ViewBuilder
    private var steps: some View {
        GuideStep(1, "Allow Screen and Control") {
            if permissions.allGranted && !permissions.needsRelaunch {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
            } else {
                Button("Allow") {
                    openWindow(id: OnboardingView.windowID)
                    NSApplication.shared.activate()
                }
                .buttonStyle(.glass)
            }
        }
        GuideStep(2, "Get Neosei on your iPhone or iPad") {
            QRCode(url: Self.iOSApp)
                .frame(width: 60, height: 60)
                .help(Self.iOSApp.absoluteString)
        }
        GuideStep(3, "Open it there and this Mac appears") {
            InfoButton("About connecting", "Signed in to the **same Apple ID**, this Mac appears on any network. Otherwise, join the same Wi-Fi as this Mac, then enter its code: **\(host.trust.pairingCode)**")
        }
        ShareLink(item: Self.macApp) {
            Label("Neosei for another Mac", systemImage: "square.and.arrow.up")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .padding(.top, 6)
        .task {
            while !Task.isCancelled {
                permissions.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
    #endif
}

/// One line of the first-run guide: its number, what to do, and the control that does it.
private struct GuideStep<Trailing: View>: View {
    let number: Int
    let title: LocalizedStringKey
    @ViewBuilder let trailing: Trailing

    init(_ number: Int, _ title: LocalizedStringKey, @ViewBuilder trailing: () -> Trailing) {
        self.number = number
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 12) {
            Text("\(number)")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .frame(width: 26, height: 26)
                .background(.white.opacity(0.1), in: .circle)
            Text(title)
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 52)
        .background(.white.opacity(0.06), in: .rect(cornerRadius: 16, style: .continuous))
    }
}

#if os(macOS)
import CoreImage.CIFilterBuiltins

/// A QR code a phone's camera opens, drawn crisp at any size.
private struct QRCode: View {
    let url: URL

    var body: some View {
        if let image = Self.image(for: url) {
            Image(decorative: image, scale: 1)
                .interpolation(.none)
                .resizable()
                .padding(5)
                .background(.white, in: .rect(cornerRadius: 8, style: .continuous))
        }
    }

    private static func image(for url: URL) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
#endif

private struct AmbientBackdrop: View {
    let image: PlatformImage?

    var body: some View {
        ZStack {
            Color(red: 10 / 255, green: 10 / 255, blue: 12 / 255)
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 80)
                    .opacity(0.18)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.6), value: image)
        .ignoresSafeArea()
    }
}

private struct AddMacSheet: View {
    let onAdd: (_ name: String, _ hosts: [String], _ irohRelayURL: String?, _ pairingCode: String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var host = ""
    /// Full multi-route invite captured when pasting a host's Copy (so secondary routes, relay hint, and code survive).
    @State private var pastedInvite: PairingInvitePayload?

    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var resolvedPayload: PairingInvitePayload {
        if let pastedInvite, pastedInvite.primaryAddress == trimmedHost {
            return pastedInvite
        }
        return PairingInvite.parse(trimmedHost)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                TextField("Address or Invite", text: $host)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .onChange(of: host) { _, text in
                        // Pasting a host's multi-route Copy keeps every route, relay hint, and code while displaying the primary address cleanly.
                        if text.contains(where: \.isWhitespace) {
                            let invite = PairingInvite.parse(text)
                            if let primary = invite.primaryAddress {
                                pastedInvite = invite
                                host = primary
                            }
                        } else if pastedInvite?.primaryAddress != text.trimmingCharacters(in: .whitespacesAndNewlines) {
                            pastedInvite = nil
                        }
                    }
            }
            .formStyle(.grouped)
            .navigationTitle("Add Mac")
            .onAppear {
                guard host.isEmpty, let invite = PairingInvite.readValidFromPasteboard(),
                      let primary = invite.primaryAddress else { return }
                pastedInvite = invite
                host = primary
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let payload = resolvedPayload
                        let hosts = payload.addresses.isEmpty ? [trimmedHost] : payload.addresses
                        onAdd(name.trimmingCharacters(in: .whitespacesAndNewlines), hosts, payload.irohRelayURL, payload.code)
                        dismiss()
                    }
                    .disabled(trimmedHost.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
        #if os(macOS)
        .frame(minWidth: 320, minHeight: 180)
        #endif
    }
}

// MARK: - Biometric unlock

private struct BiometricPasswordSheet: View {
    let hostID: String
    let hostName: String
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var errorMessage: String?

    private var vault: MacPowerController { .shared }

    var body: some View {
        NavigationStack {
            Form {
                SecureField("Mac Password", text: $password)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if vault.hasSavedPassword(for: hostID) {
                    Button("Remove Password", systemImage: "trash", role: .destructive) {
                        vault.deletePassword(for: hostID)
                        dismiss()
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(hostName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try vault.savePassword(password, for: hostID)
                            onSaved()
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .disabled(password.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
        #if os(macOS)
        .frame(minWidth: 320, minHeight: 180)
        #endif
    }
}

// MARK: - Tailscale

private struct NetworkSheet: View {
    let onlineMacCount: Int

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var copied = false
    @State private var relayEnabled = IrohTunnel.isEnabled
    @State private var relayURL = IrohTunnel.customRelayURL

    private var tailscale: EmbeddedTailscale { .shared }

    static func statusColor(_ state: EmbeddedTailscale.State) -> Color {
        switch state {
        case .running: .green
        case .starting, .needsLogin, .error: .orange
        case .stopped: .gray
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Toggle(isOn: enabled) {
                    HStack(spacing: 6) {
                        Label("Tailscale", systemImage: "network")
                        InfoButton("About Tailscale", "Neosei reaches your Macs from anywhere without it. Turn it on to also connect through your own [Tailscale](https://tailscale.com) network, signed in to Tailscale or to a [Headscale](https://headscale.net) server of your own.")
                    }
                }
                switch tailscale.state {
                case .stopped:
                    EmptyView()
                case .starting:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Starting")
                        Spacer()
                        Button("Retry") { restartTailscale() }
                            .buttonStyle(.borderless)
                            .font(.subheadline)
                    }
                case let .needsLogin(url):
                    Button("Sign in", systemImage: "person.crop.circle") { openURL(url) }
                        .bold()
                case let .running(ip, loginName):
                    Label(loginName, systemImage: "person.crop.circle")
                    Button {
                        copy(ip)
                    } label: {
                        Label(ip, systemImage: copied ? "checkmark" : "doc.on.doc")
                            .monospaced()
                    }
                    Label("\(onlineMacCount) Macs", systemImage: "desktopcomputer")
                    Button("Sign out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                        tailscale.logout()
                    }
                case let .error(message):
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Button("Retry", systemImage: "arrow.clockwise") { restartTailscale() }
                }
                NavigationLink {
                    ServerURLForm(title: "Server", url: tailscale.controlURL, apply: tailscale.setControlURL)
                } label: {
                    LabeledContent("Server", value: tailscale.controlURL?.host() ?? "Tailscale")
                }
                Section {
                    Toggle(isOn: Binding(
                        get: { relayEnabled },
                        set: { enabled in
                            relayEnabled = enabled
                            IrohTunnel.shared.setEnabled(enabled)
                        }
                    )) {
                        HStack(spacing: 6) {
                            Label("Relay", systemImage: "point.3.connected.trianglepath.dotted")
                            InfoButton("About Relay", "Connections start through a relay and move to a direct path when they can. Everything is **encrypted end to end**, so the relay **can't read anything you send**. Turn it off to connect only over LAN or Tailscale.")
                        }
                    }
                    if relayEnabled {
                        NavigationLink {
                            ServerURLForm(title: "Relay", url: relayURL) { url in
                                relayURL = url
                                IrohTunnel.shared.setRelay(url)
                            }
                        } label: {
                            LabeledContent("Server", value: relayURL?.host() ?? "Automatic")
                        }
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: IrohTunnel.enabledDidChangeNotification)) { _ in
                relayEnabled = IrohTunnel.isEnabled
            }
            .formStyle(.grouped)
            .navigationTitle("Network")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        #if os(macOS)
        .frame(minWidth: 340, minHeight: 260)
        #endif
    }

    private var enabled: Binding<Bool> {
        Binding(
            get: { tailscale.isEnabled || tailscale.state != .stopped },
            set: { on in
                if on {
                    #if os(macOS)
                    tailscale.start(hostname: Host.current().localizedName ?? "mac", hostMode: true)
                    #else
                    tailscale.start(hostname: UIDevice.current.name, hostMode: false)
                    #endif
                } else {
                    tailscale.stop()
                }
            }
        )
    }

    private func restartTailscale() {
        #if os(macOS)
        tailscale.restart(hostname: Host.current().localizedName ?? "mac", hostMode: true)
        #else
        tailscale.restart(hostname: UIDevice.current.name, hostMode: false)
        #endif
    }

    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        withAnimation { copied = true }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation { copied = false }
        }
    }
}

/// One server address, such as a Headscale server or an iroh relay of the user's own. Empty goes back to ours.
private struct ServerURLForm: View {
    let title: LocalizedStringKey
    let apply: (URL?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @FocusState private var focused: Bool

    init(title: LocalizedStringKey, url: URL?, apply: @escaping (URL?) -> Void) {
        self.title = title
        self.apply = apply
        _text = State(initialValue: url?.absoluteString ?? "")
    }

    var body: some View {
        Form {
            TextField(title, text: $text, prompt: Text(verbatim: "https://"))
                .textContentType(.URL)
                .autocorrectionDisabled()
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .focused($focused)
                .onSubmit(save)
        }
        .formStyle(.grouped)
        .navigationTitle(title)
        .onAppear { focused = true }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save).disabled(!isValid)
            }
        }
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var parsed: URL? {
        guard let url = URL(string: trimmed), ["https", "http"].contains(url.scheme?.lowercased()),
              url.host()?.isEmpty == false else { return nil }
        return url
    }

    private var isValid: Bool { trimmed.isEmpty || parsed != nil }

    private func save() {
        guard isValid else { return }
        apply(parsed)
        dismiss()
    }
}

/// A small ⓘ beside a setting that says, in a few lines, what it does for you.
struct InfoButton: View {
    let title: LocalizedStringKey
    let text: LocalizedStringKey
    @State private var shown = false

    init(_ title: LocalizedStringKey, _ text: LocalizedStringKey) {
        self.title = title
        self.text = text
    }

    var body: some View {
        Button(title, systemImage: "info.circle") { shown = true }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .popover(isPresented: $shown) {
                Text(text)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 280, alignment: .leading)
                    .padding()
                    .presentationCompactAdaptation(.popover)
            }
    }
}
