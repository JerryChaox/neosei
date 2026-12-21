#if os(iOS)
import SharedCore
import SwiftUI

enum VoiceKeyPrompt { case keys, custom }

/// The key the Mac presses for its own voice app (Voxt, Superwhisper…) while the microphone is on.
struct VoiceKeyMenu: View {
    let session: ClientSession

    var body: some View {
        if session.hostMicrophoneReady == true, let current = session.hostVoiceKey {
            Menu {
                Picker("Key", selection: Binding(
                    get: { current.key },
                    set: { session.setVoiceKey(VoiceKey(key: $0, trigger: current.trigger)) }
                )) {
                    Text("None").tag(VoiceKey.Key?.none)
                    ForEach(VoiceKey.Key.presets, id: \.self) { key in
                        Label(key.title, systemImage: key.symbol).tag(Optional(key))
                    }
                    if let key = current.key, !VoiceKey.Key.presets.contains(key) {
                        Label(key.title, systemImage: key.symbol).tag(Optional(key))
                    }
                }
                .pickerStyle(.inline)
                Button("Custom…", systemImage: "keyboard") { session.voiceKeyPrompt = .custom }
                if current.key != nil {
                    Picker("Trigger", selection: Binding(
                        get: { current.trigger },
                        set: { session.setVoiceKey(VoiceKey(key: current.key, trigger: $0)) }
                    )) {
                        Text("Tap to Start and Stop").tag(VoiceKey.Trigger.tap)
                        Text("Hold While Talking").tag(VoiceKey.Trigger.hold)
                    }
                    .pickerStyle(.inline)
                }
            } label: {
                Label("Voice Key", systemImage: "waveform")
                Text(current.key?.title ?? "None")
            }
        }
    }
}

/// Any shortcut a voice app listens for, typed: a key from the keyboard, with modifiers and the keys it lacks
/// above it; or modifiers alone.
struct VoiceKeyEditor: View {
    let session: ClientSession
    @Environment(\.dismiss) private var dismiss
    @State private var modifiers: KeyModifiers = []
    @State private var keyCode: UInt16?
    @State private var typed = ""
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            VStack {
                Text(key?.shortcut ?? "Type Shortcut")
                    .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                    .foregroundStyle(key == nil ? .tertiary : .primary)
                    .frame(maxWidth: .infinity, minHeight: 160)
                    .contentShape(.rect)
                    .onTapGesture { typing = true }
                // Vertical, so Return is typed rather than submitting and taking the keyboard away.
                TextField("", text: $typed, axis: .vertical)
                    .focused($typing)
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                    .onChange(of: typed) { _, text in
                        guard let char = text.last else { return }
                        typed = ""
                        type(char)
                    }
                Spacer()
            }
            .navigationTitle("Custom Shortcut")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        session.setVoiceKey(VoiceKey(key: key, trigger: session.hostVoiceKey?.trigger ?? .tap))
                        dismiss()
                    }
                    .disabled(key == nil)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    ForEach(Self.modifierKeys, id: \.keyCode) { modifier in
                        Toggle(modifier.symbol, isOn: Binding(
                            get: { modifiers.contains(modifier.modifier) },
                            set: { if $0 { modifiers.insert(modifier.modifier) } else { modifiers.remove(modifier.modifier) } }
                        ))
                        .toggleStyle(.button)
                    }
                    Spacer()
                    Menu("More Keys", systemImage: "fn") {
                        ForEach(Self.moreKeys, id: \.self) { code in
                            Button(VoiceKey.Key.names[code] ?? "") { keyCode = code }
                        }
                    }
                    Button("Clear", systemImage: "delete.left") {
                        modifiers = []
                        keyCode = nil
                    }
                }
            }
        }
        .onAppear {
            load()
            typing = true
        }
    }

    /// A character the keyboard typed, as the Mac key that types it: a capital or a shifted symbol adds ⇧.
    private func type(_ typed: Character) {
        // iOS's smart punctuation types ' as a curly quote.
        let char: Character = typed == "‘" || typed == "’" ? "'" : typed
        if char == "\n" {
            keyCode = MacKeyCode.returnKey
        } else if let code = MacKeyCode.forCharacter[char] {
            keyCode = code
        } else if let base = Self.unshifted[char] ?? (char.isUppercase ? Character(char.lowercased()) : nil),
                  let code = MacKeyCode.forCharacter[base] {
            keyCode = code
            modifiers.insert(.shift)
        }
    }

    /// Each symbol typed with ⇧, as the key under it; " may come as a curly quote.
    private static let unshifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
        "“": "'", "”": "'",
    ]

    /// Modifiers alone are pressed as the last of them, held with the rest.
    private var key: VoiceKey.Key? {
        if let keyCode { return VoiceKey.Key(keyCode: keyCode, modifiers: modifiers) }
        guard let last = Self.modifierKeys.last(where: { modifiers.contains($0.modifier) }) else { return nil }
        return VoiceKey.Key(keyCode: last.keyCode, modifiers: modifiers.subtracting(last.modifier))
    }

    private func load() {
        guard let current = session.hostVoiceKey?.key, !VoiceKey.Key.presets.contains(current) else { return }
        if let alone = Self.modifierKeys.first(where: { $0.keyCode == current.keyCode }) {
            modifiers = current.modifiers.union(alone.modifier)
        } else {
            modifiers = current.modifiers
            keyCode = current.keyCode
        }
    }

    /// In the order a Mac writes them, each with the left-hand key that holds it.
    static let modifierKeys: [(modifier: KeyModifiers, symbol: String, name: String, keyCode: UInt16)] = [
        (.control, "⌃", "Control", 59), (.option, "⌥", "Option", 58), (.shift, "⇧", "Shift", 56), (.command, "⌘", "Command", 55),
    ]

    static let functionKeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
    /// What the iPhone's keyboard can't type.
    private static let moreKeys: [UInt16] = [MacKeyCode.escape, MacKeyCode.tab] + functionKeys
}

@MainActor extension VoiceKey.Key {
    var title: String {
        switch self {
        case .fn: "Fn"
        case .rightOption: "Right Option"
        case .leftOption: "Left Option"
        case .rightCommand: "Right Command"
        case .rightControl: "Right Control"
        default: shortcut
        }
    }

    var symbol: String {
        switch self {
        case .fn: "globe"
        case .rightOption, .leftOption: "option"
        case .rightCommand: "command"
        case .rightControl: "control"
        default: "keyboard"
        }
    }

    /// As a Mac menu writes it, such as ⌃⌥Space.
    var shortcut: String {
        VoiceKeyEditor.modifierKeys.filter { modifiers.contains($0.modifier) }.map(\.symbol).joined() + (Self.names[keyCode] ?? "")
    }

    static let names: [UInt16: String] = {
        var names: [UInt16: String] = [49: "Space", 36: "Return", 48: "Tab", 53: "Escape", 63: "Fn"]
        for (char, code) in MacKeyCode.forCharacter where char != " " { names[code] = char.uppercased() }
        for (number, code) in VoiceKeyEditor.functionKeys.enumerated() { names[code] = "F\(number + 1)" }
        for modifier in VoiceKeyEditor.modifierKeys { names[modifier.keyCode] = modifier.symbol }
        return names
    }()
}
#endif
