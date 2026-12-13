import AppKit

/// Mirrors the general pasteboard's text with the streaming client. NSPasteboard has no change notification,
/// so this polls — but only between `start` and `stop`, i.e. while a session is live.
@MainActor
final class ClipboardSync {
    private static let maxBytes = 1_000_000
    private static let pollInterval = Duration.milliseconds(400)

    private let pasteboard = NSPasteboard.general
    private var task: Task<Void, Never>?
    /// Includes our own writes of client text, so they are never echoed back.
    private var lastChangeCount = 0
    /// Catches the echo a clipboard manager causes by re-writing the text we just applied under a new change count.
    private var lastRemoteText: String?

    func start(onLocalChange: @escaping @MainActor (String) -> Void) {
        stop()
        lastChangeCount = pasteboard.changeCount
        lastRemoteText = nil
        task = Task { [weak self] in
            while true {
                try? await Task.sleep(for: Self.pollInterval)
                guard !Task.isCancelled, let self else { return }
                guard self.pasteboard.changeCount != self.lastChangeCount else { continue }
                self.lastChangeCount = self.pasteboard.changeCount
                guard let text = self.pasteboard.string(forType: .string), text.utf8.count <= Self.maxBytes,
                      text != self.lastRemoteText
                else { continue }
                self.lastRemoteText = nil
                onLocalChange(text)
            }
        }
    }

    func applyRemote(_ text: String) {
        // Empty text would only wipe what the Mac holds, and text it already holds would be rewritten as plain
        // text, discarding the rich, image or file representations copied alongside it.
        guard !text.isEmpty, text.utf8.count <= Self.maxBytes else { return }
        lastRemoteText = text
        guard pasteboard.string(forType: .string) != text else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lastChangeCount = pasteboard.changeCount
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}
