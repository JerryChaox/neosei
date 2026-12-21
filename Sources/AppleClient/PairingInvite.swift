#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What a Mac's Copy puts on the clipboard: its address and pairing code together, so one copy serves
/// both places a new device asks: Add Mac takes the address out of the paste, the code card the code.
///
/// It also goes on under a type of Neosei's own. Asking whether the clipboard holds a type reads nothing,
/// so the system asks no permission: a device can offer to add the Mac the moment one is copied.
enum PairingInvite {
    static let pasteboardType = "app.neosei.pairing-invite"

    static func text(address: String?, code: String) -> String {
        [address, code].compactMap(\.self).joined(separator: " ")
    }

    static func code(in text: String) -> String? {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        return (tokens + [tokens.joined()]).first(where: isCode)
    }

    static func address(in text: String) -> String? {
        text.split(whereSeparator: \.isWhitespace).map(String.init).first { !isCode($0) }
    }

    private static func isCode(_ token: String) -> Bool {
        token.count == 6 && token.allSatisfy { $0.isASCII && $0.isNumber }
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

    /// Only an invite with an address is one a device can add; without one it is just the code.
    @MainActor static func copy(address: String?, code: String) {
        let text = text(address: address, code: code)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard address != nil else {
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
