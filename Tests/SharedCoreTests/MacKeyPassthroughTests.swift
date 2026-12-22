import Foundation
import SharedCore
import Testing

@Test func macKeyPassthroughForwardsSystemShortcutsWhenFocused() {
    let cmdMask: UInt64 = 0x0010_0000 | 0x0000_0008 // maskCommand + Left Cmd
    let ctrlMask: UInt64 = 0x0004_0000 | 0x0000_0001 // maskControl + Left Ctrl

    // ⌘Tab down/up forwards to remote Mac so App Switcher opens remotely.
    #expect(
        MacKeyPassthrough.classify(
            kind: .keyDown, keyCode: 48, rawFlags: cmdMask,
            isAutorepeat: false, isIntercepting: true, eventSourceUserData: 0
        ) == .forward(keyCode: 48, isDown: true, modifiers: [.command])
    )
    #expect(
        MacKeyPassthrough.classify(
            kind: .keyUp, keyCode: 48, rawFlags: cmdMask,
            isAutorepeat: false, isIntercepting: true, eventSourceUserData: 0
        ) == .forward(keyCode: 48, isDown: false, modifiers: [.command])
    )

    // ⌘Space (Spotlight/Raycast) and ⌃→ (Spaces) forward cleanly.
    #expect(
        MacKeyPassthrough.classify(
            kind: .keyDown, keyCode: 49, rawFlags: cmdMask,
            isAutorepeat: false, isIntercepting: true, eventSourceUserData: 0
        ) == .forward(keyCode: 49, isDown: true, modifiers: [.command])
    )
    #expect(
        MacKeyPassthrough.classify(
            kind: .keyDown, keyCode: 124, rawFlags: ctrlMask,
            isAutorepeat: false, isIntercepting: true, eventSourceUserData: 0
        ) == .forward(keyCode: 124, isDown: true, modifiers: [.control])
    )
}

@Test func macKeyPassthroughPreservesSafetyEscapesChromeToggleAndInactiveWindows() {
    let cmdOpt: UInt64 = 0x0010_0000 | 0x0008_0000
    let ctrlOpt: UInt64 = 0x0004_0000 | 0x0008_0000
    let ctrlOptCmd: UInt64 = ctrlOpt | 0x0010_0000

    // Inactive / unfocused window never intercepts.
    #expect(
        MacKeyPassthrough.classify(
            kind: .keyDown, keyCode: 48, rawFlags: 0x0010_0000,
            isAutorepeat: false, isIntercepting: false, eventSourceUserData: 0
        ) == .passThrough
    )

    // Remote-injected events never loop back.
    #expect(
        MacKeyPassthrough.classify(
            kind: .keyDown, keyCode: 48, rawFlags: 0x0010_0000,
            isAutorepeat: false, isIntercepting: true, eventSourceUserData: MacKeyPassthrough.remoteEventTag
        ) == .passThrough
    )

    // ⌘⌥⎋ (Force Quit) and ⌃⌥⌘⎋ (Curtain escape) always stay local.
    #expect(
        MacKeyPassthrough.classify(
            kind: .keyDown, keyCode: 53, rawFlags: cmdOpt,
            isAutorepeat: false, isIntercepting: true, eventSourceUserData: 0
        ) == .passThrough
    )
    #expect(
        MacKeyPassthrough.classify(
            kind: .keyDown, keyCode: 53, rawFlags: ctrlOptCmd,
            isAutorepeat: false, isIntercepting: true, eventSourceUserData: 0
        ) == .passThrough
    )

    // ⌃⌥H toggles local chrome on non-repeat keyDown, swallows repeat/keyUp.
    #expect(
        MacKeyPassthrough.classify(
            kind: .keyDown, keyCode: 4, rawFlags: ctrlOpt,
            isAutorepeat: false, isIntercepting: true, eventSourceUserData: 0
        ) == .toggleChrome(fireAction: true)
    )
    #expect(
        MacKeyPassthrough.classify(
            kind: .keyDown, keyCode: 4, rawFlags: ctrlOpt,
            isAutorepeat: true, isIntercepting: true, eventSourceUserData: 0
        ) == .toggleChrome(fireAction: false)
    )
    #expect(
        MacKeyPassthrough.classify(
            kind: .keyUp, keyCode: 4, rawFlags: ctrlOpt,
            isAutorepeat: false, isIntercepting: true, eventSourceUserData: 0
        ) == .toggleChrome(fireAction: false)
    )

    // Fn/Globe passes through locally.
    #expect(
        MacKeyPassthrough.classify(
            kind: .flagsChanged, keyCode: 63, rawFlags: 0x0080_0000,
            isAutorepeat: false, isIntercepting: true, eventSourceUserData: 0
        ) == .passThrough
    )
}

@Test func macKeyPassthroughTracksLeftAndRightModifiersIndependently() {
    let maskCmd: UInt64 = 0x0010_0000
    let leftCmd: UInt64 = 0x0000_0008
    let rightCmd: UInt64 = 0x0000_0010

    // Left ⌘ down
    #expect(MacKeyPassthrough.modifierIsDown(keyCode: 55, rawFlags: maskCmd | leftCmd) == true)
    // Both ⌘ down
    #expect(MacKeyPassthrough.modifierIsDown(keyCode: 54, rawFlags: maskCmd | leftCmd | rightCmd) == true)
    // Left ⌘ released while Right ⌘ still held -> Left ⌘ reports false!
    #expect(MacKeyPassthrough.modifierIsDown(keyCode: 55, rawFlags: maskCmd | rightCmd) == false)
    // Right ⌘ released -> false
    #expect(MacKeyPassthrough.modifierIsDown(keyCode: 54, rawFlags: 0) == false)
}
