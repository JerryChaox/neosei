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
            if recorder.isRecording {
                Button("Press Keys…", action: recorder.stop)
                    .buttonStyle(.glass)
                    .controlSize(.small)
            } else {
                Menu(current.key?.title ?? "None") {
                    Button("Record Shortcut…", action: record)
                    if current.key != nil {
                        Picker("Trigger", selection: Binding(
                            get: { current.trigger },
                            set: { host.setVoiceKey(VoiceKey(key: current.key, trigger: $0)) }
                        )) {
                            Text("Tap to Start and Stop").tag(VoiceKey.Trigger.tap)
                            Text("Hold While Talking").tag(VoiceKey.Trigger.hold)
                        }
                        .pickerStyle(.inline)
                        Button("Clear") { host.setVoiceKey(VoiceKey(key: nil, trigger: current.trigger)) }
                    }
                } primaryAction: {
                    record()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .fixedSize()
            }
        }
        .onDisappear(perform: recorder.stop)
    }

    private func record() {
        recorder.start { host.setVoiceKey(VoiceKey(key: $0, trigger: host.voiceKey.trigger)) }
    }
}

/// Reads the next shortcut pressed on this Mac's keyboard: a key with its modifiers, or modifiers alone once they
/// are all let go, keeping which side each was on. Delete clears, Escape cancels.
///
/// An event tap, not an app-level monitor: a shortcut another app has registered, likely the voice app's own, never
/// reaches this app otherwise. While it records, the keys it reads go nowhere else, so it gives up after a while.
@MainActor @Observable
final class ShortcutRecorder {
    private(set) var isRecording = false
    @ObservationIgnored private var tap: CFMachPort?
    @ObservationIgnored private var runLoopSource: CFRunLoopSource?
    @ObservationIgnored private var retained: Unmanaged<ShortcutRecorder>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var down: [UInt16] = []
    @ObservationIgnored private var done: ((VoiceKey.Key?) -> Void)?

    func start(_ done: @escaping (VoiceKey.Key?) -> Void) {
        stop()
        let events: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        let retained = Unmanaged.passRetained(self)
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: events.reduce(0) { $0 | 1 << $1.rawValue },
            callback: { _, type, event, info in
                let recorder = Unmanaged<ShortcutRecorder>.fromOpaque(info!).takeUnretainedValue()
                let swallow = MainActor.assumeIsolated { recorder.handle(type, event) }
                return swallow ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: retained.toOpaque()
        ) else {
            retained.release()
            return
        }
        self.tap = tap
        self.retained = retained
        runLoopSource = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.done = done
        isRecording = true
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { self?.stop() }
        }
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            CFMachPortInvalidate(tap)
        }
        tap = nil
        runLoopSource = nil
        timeout?.cancel()
        timeout = nil
        down = []
        done = nil
        isRecording = false
        retained?.release()
        retained = nil
    }

    /// Whether to swallow the event.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        // What this app posts itself, such as a phone's typing, is not the person at this Mac.
        guard isRecording, event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else { return false }
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        switch type {
        case .keyDown:
            let held = Self.modifiers(of: event.flags)
            switch (keyCode, held.isEmpty) {
            case (MacKeyCode.escape, true): stop()
            case (MacKeyCode.delete, true): finish(nil)
            default: finish(VoiceKey.Key(keyCode: keyCode, modifiers: held))
            }
        case .flagsChanged:
            guard let side = Self.sides[keyCode] else { break }
            if !event.flags.intersection(side).isEmpty {
                down.append(keyCode)
            } else if event.flags.intersection(Self.anyModifier).isEmpty, let last = down.last {
                // Fn has no place among a shortcut's held modifiers, so it is the key when it is in the chord.
                let key = down.contains(63) ? 63 : last
                let others = down.filter { $0 != key }.reduce(into: KeyModifiers()) { $0.formUnion(Self.modifiers(of: Self.sides[$1] ?? [])) }
                finish(VoiceKey.Key(keyCode: key, modifiers: others.subtracting(Self.modifiers(of: Self.sides[key] ?? []))))
            }
        default:
            break
        }
        return true
    }

    private func finish(_ key: VoiceKey.Key?) {
        done?(key)
        stop()
    }

    /// Each modifier key's side (IOKit's NX_DEVICE…KEYMASK bits); Fn has only its flag.
    private static let sides: [UInt16: CGEventFlags] = [
        59: CGEventFlags(rawValue: 0x1), 62: CGEventFlags(rawValue: 0x2000),
        56: CGEventFlags(rawValue: 0x2), 60: CGEventFlags(rawValue: 0x4),
        58: CGEventFlags(rawValue: 0x20), 61: CGEventFlags(rawValue: 0x40),
        55: CGEventFlags(rawValue: 0x8), 54: CGEventFlags(rawValue: 0x10),
        63: .maskSecondaryFn,
    ]
    private static let anyModifier: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand, .maskSecondaryFn]

    private static func modifiers(of flags: CGEventFlags) -> KeyModifiers {
        var modifiers: KeyModifiers = []
        let device = flags.rawValue
        if flags.contains(.maskControl) || device & 0x2001 != 0 { modifiers.insert(.control) }
        if flags.contains(.maskAlternate) || device & 0x60 != 0 { modifiers.insert(.option) }
        if flags.contains(.maskShift) || device & 0x6 != 0 { modifiers.insert(.shift) }
        if flags.contains(.maskCommand) || device & 0x18 != 0 { modifiers.insert(.command) }
        return modifiers
    }
}
