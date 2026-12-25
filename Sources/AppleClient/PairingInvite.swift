import TransportKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What a Mac's Copy puts on the clipboard: all reachable addresses (Tailscale, LAN, and iroh + relay hint)
/// together with its 6-digit pairing code, so one copy works across LAN, Tailscale, and remote iroh on Mac,
/// iPhone, and iPad — while staying backward-compatible with older single-address clients.
///
/// It also goes on under a type of Neosei's own. Asking whether the clipboard holds a type reads nothing,
/// so the system asks no permission: a device can offer to add the Mac the moment one is copied.
enum PairingInvite {
    static let pasteboardType = "app.neosei.pairing-invite"

    static func text(addresses: [String], irohRelayURL: String? = nil, code: String) -> String {
        PairingInviteCodec.encode(addresses: addresses, irohRelayURL: irohRelayURL, code: code)
    }

    static func parse(_ text: String) -> PairingInvitePayload {
        PairingInviteCodec.parse(text)
    }

    static func parseClipboard(_ text: String) -> PairingInvitePayload? {
        PairingInviteCodec.parseClipboard(text)
    }

    /// Reads the system clipboard and returns a validated host/invite payload if present.
    @MainActor static func readValidFromPasteboard() -> PairingInvitePayload? {
        #if os(macOS)
        guard changeCount != copiedHere,
              let text = NSPasteboard.general.string(forType: .string) else { return nil }
        return parseClipboard(text)
        #else
        guard UIPasteboard.general.hasStrings,
              let text = UIPasteboard.general.string else { return nil }
        return parseClipboard(text)
        #endif
    }

    static func code(in text: String) -> String? {
        PairingInviteCodec.parse(text).code
    }

    static func address(in text: String) -> String? {
        PairingInviteCodec.parse(text).primaryAddress
    }

    /// Changes whenever anything is copied, here or on a nearby device.
    @MainActor static var changeCount: Int {
        #if os(macOS)
        NSPasteboard.general.changeCount
        #else
        UIPasteboard.general.changeCount
        #endif
    }

    /// True while the clipboard holds a Mac's invite copied elsewhere.
    @MainActor static var isOnPasteboard: Bool {
        #if os(macOS)
        // This Mac's own Copy, in the panel beside the list, is no Mac to add.
        changeCount != copiedHere && NSPasteboard.general.types?.contains(.init(pasteboardType)) == true
        #else
        UIPasteboard.general.contains(pasteboardTypes: [pasteboardType])
        #endif
    }

    #if os(macOS)
    /// Kept across launches: the invite stays on the clipboard after a Relaunch or an update.
    @MainActor private static var copiedHere: Int? {
        get { UserDefaults.standard.object(forKey: "neosei.inviteCopiedHere") as? Int }
        set { UserDefaults.standard.set(newValue, forKey: "neosei.inviteCopiedHere") }
    }

    /// Only an invite with at least one address is one a device can add; without one it is just the code.
    @MainActor static func copy(addresses: [String], irohRelayURL: String? = nil, code: String) {
        let text = text(addresses: addresses, irohRelayURL: irohRelayURL, code: code)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard !addresses.isEmpty else {
            pasteboard.setString(text, forType: .string)
            return
        }
        pasteboard.declareTypes([.string, .init(pasteboardType)], owner: nil)
        pasteboard.setString(text, forType: .string)
        pasteboard.setString(text, forType: .init(pasteboardType))
        copiedHere = pasteboard.changeCount
    }
    #endif
}
