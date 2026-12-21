import AppKit
import SharedCore
import SwiftUI

/// The key this Mac presses for its own voice app while a phone's microphone is on, set by pressing it here.
struct VoiceKeyRow: View {
    let host: HostServer
    @State private var recorder = ShortcutRecorder()

    var body: some View {
        let current = host.voiceKey
        HStack {
            Label("Voice Key", systemImage: "waveform")
            Spacer()
            Button(recorder.isRecording ? "Press Keys…" : current.key?.title ?? "None") {
                if recorder.isRecording {
                    recorder.stop()
                } else {
                    recorder.start { host.setVoiceKey(VoiceKey(key: $0, trigger: current.trigger)) }
                }
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .help("Press your voice app's shortcut. Delete clears it, Escape cancels.")
            if current.key != nil, !recorder.isRecording {
                Picker("Trigger", selection: Binding(
                    get: { current.trigger },
                    set: { host.setVoiceKey(VoiceKey(key: current.key, trigger: $0)) }
                )) {
                    Text("Tap to Start and Stop").tag(VoiceKey.Trigger.tap)
                    Text("Hold While Talking").tag(VoiceKey.Trigger.hold)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .menuIndicator(.visible)
                .fixedSize()
                .controlSize(.small)
            }
        }
        .onDisappear { recorder.stop() }
    }
}

/// Reads the next shortcut pressed on this Mac's keyboard: a key with its modifiers, or modifiers alone once they
/// are all let go, keeping which side each was on.
@MainActor @Observable
final class ShortcutRecorder {
    private(set) var isRecording = false
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var down: [UInt16] = []
    @ObservationIgnored private var done: ((VoiceKey.Key?) -> Void)?

    func start(_ done: @escaping (VoiceKey.Key?) -> Void) {
        stop()
        self.done = done
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            self?.handle(event)
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        down = []
        done = nil
        isRecording = false
    }

    private func handle(_ event: NSEvent) {
        let held = Self.modifiers(of: event.modifierFlags)
        if event.type == .keyDown {
            switch (event.keyCode, held.isEmpty) {
            case (MacKeyCode.escape, true): stop()
            case (MacKeyCode.delete, true): finish(nil)
            default: finish(VoiceKey.Key(keyCode: event.keyCode, modifiers: held))
            }
            return
        }
        guard let modifier = Self.modifierFlags[event.keyCode] else { return }
        if event.modifierFlags.contains(modifier) {
            down.append(event.keyCode)
        } else if event.modifierFlags.intersection(Self.allModifiers).isEmpty, let last = down.last {
            let others = down.dropLast().reduce(into: KeyModifiers()) { $0.formUnion(Self.modifier(of: $1)) }
            finish(VoiceKey.Key(keyCode: last, modifiers: others.subtracting(Self.modifier(of: last))))
        }
    }

    private func finish(_ key: VoiceKey.Key?) {
        done?(key)
        stop()
    }

    private static let modifierFlags: [UInt16: NSEvent.ModifierFlags] = [
        59: .control, 62: .control, 58: .option, 61: .option, 56: .shift, 60: .shift, 55: .command, 54: .command, 63: .function,
    ]
    private static let allModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command, .function]

    private static func modifier(of keyCode: UInt16) -> KeyModifiers {
        modifiers(of: modifierFlags[keyCode] ?? [])
    }

    private static func modifiers(of flags: NSEvent.ModifierFlags) -> KeyModifiers {
        var modifiers: KeyModifiers = []
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.command) { modifiers.insert(.command) }
        return modifiers
    }
}
