import Testing
@testable import SharedCore

@Test func hidUsageMapsCoreAndExtendedKeys() {
    // Letters, digits, punctuation
    #expect(MacKeyCode.forHIDUsage[0x04] == 0)   // a
    #expect(MacKeyCode.forHIDUsage[0x1D] == 6)   // z
    #expect(MacKeyCode.forHIDUsage[0x1E] == 18)  // 1
    #expect(MacKeyCode.forHIDUsage[0x27] == 29)  // 0
    #expect(MacKeyCode.forHIDUsage[0x2B] == MacKeyCode.tab)
    #expect(MacKeyCode.forHIDUsage[0x2C] == MacKeyCode.space)
    #expect(MacKeyCode.forHIDUsage[0x29] == MacKeyCode.escape)
    #expect(MacKeyCode.forHIDUsage[0x37] == MacKeyCode.period)

    // Function keys F1..F20
    #expect(MacKeyCode.forHIDUsage[0x3A] == 122) // F1
    #expect(MacKeyCode.forHIDUsage[0x45] == 111) // F12
    #expect(MacKeyCode.forHIDUsage[0x68] == 105) // F13
    #expect(MacKeyCode.forHIDUsage[0x6F] == 90)  // F20

    // ISO, keypad, JIS/Korean, modifiers
    #expect(MacKeyCode.forHIDUsage[0x64] == 10)  // ISO Section
    #expect(MacKeyCode.forHIDUsage[0x58] == 76)  // Keypad Enter
    #expect(MacKeyCode.forHIDUsage[0x62] == 82)  // Keypad 0
    #expect(MacKeyCode.forHIDUsage[0x90] == 104) // LANG1 / Kana
    #expect(MacKeyCode.forHIDUsage[0x91] == 102) // LANG2 / Eisu
    #expect(MacKeyCode.forHIDUsage[0xE0] == MacKeyCode.leftControl)
    #expect(MacKeyCode.forHIDUsage[0xE2] == MacKeyCode.leftOption)
    #expect(MacKeyCode.forHIDUsage[0xE3] == MacKeyCode.leftCommand)
    #expect(MacKeyCode.forHIDUsage[0xE7] == MacKeyCode.rightCommand)
    #expect(MacKeyCode.forHIDUsage[0xFFFF] == nil)
}

@Test func optionModeStatefulAppSwitcherHoldAndCycle() {
    var kb = HardwareKeyboardState(map: .option)

    // 1. Hold Left Option → Mac initially sees Option down (might be ⌥← or ⌥Delete)
    let optDown = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftOption, isDown: true, physicalModifiers: [.option])
    #expect(optDown.events == [.key(keyCode: MacKeyCode.leftOption, isDown: true, modifiers: [.option])])

    // 2. Tap Tab while holding Option → releases Mac Option, presses virtual ⌘, sends Tab with ⌘
    let tab1Down = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.tab, isDown: true, physicalModifiers: [.option])
    #expect(tab1Down.events == [
        .key(keyCode: MacKeyCode.leftOption, isDown: false, modifiers: []),
        .key(keyCode: MacKeyCode.leftCommand, isDown: true, modifiers: [.command]),
        .key(keyCode: MacKeyCode.tab, isDown: true, modifiers: [.command]),
    ])
    #expect(kb.virtualCommandTrigger == .option)

    let tab1Up = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.tab, isDown: false, physicalModifiers: [.option])
    #expect(tab1Up.events == [.key(keyCode: MacKeyCode.tab, isDown: false, modifiers: [.command])])

    // 3. Tap Q while still holding Option → quits highlighted app in Mac App Switcher (⌘Q)
    let qDown = kb.handlePress(hidUsage: 0x14, isDown: true, physicalModifiers: [.option])
    #expect(qDown.events == [.key(keyCode: 12, isDown: true, modifiers: [.command])])
    let qUp = kb.handlePress(hidUsage: 0x14, isDown: false, physicalModifiers: [.option])
    #expect(qUp.events == [.key(keyCode: 12, isDown: false, modifiers: [.command])])

    // 4. Hold Shift + tap Tab while still holding Option → reverse cycle (⌘⇧Tab)
    let shiftDown = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftShift, isDown: true, physicalModifiers: [.option, .shift])
    #expect(shiftDown.events == [.key(keyCode: MacKeyCode.leftShift, isDown: true, modifiers: [.shift, .command])])

    let tab2Down = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.tab, isDown: true, physicalModifiers: [.option, .shift])
    #expect(tab2Down.events == [.key(keyCode: MacKeyCode.tab, isDown: true, modifiers: [.shift, .command])])
    let tab2Up = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.tab, isDown: false, physicalModifiers: [.option, .shift])
    #expect(tab2Up.events == [.key(keyCode: MacKeyCode.tab, isDown: false, modifiers: [.shift, .command])])

    let shiftUp = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftShift, isDown: false, physicalModifiers: [.option])
    #expect(shiftUp.events == [.key(keyCode: MacKeyCode.leftShift, isDown: false, modifiers: [.command])])

    // 5. Release Left Option → releases virtual ⌘, committing the App Switcher selection cleanly
    let optUp = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftOption, isDown: false, physicalModifiers: [])
    #expect(optUp.events == [.key(keyCode: MacKeyCode.leftCommand, isDown: false, modifiers: [])])
    #expect(kb.virtualCommandTrigger == nil)
    #expect(!kb.hasHeldKeys)
}

@Test func optionModeSpotlightOneShotAndDeveloperShortcutsUntouched() {
    var kb = HardwareKeyboardState(map: .option)

    // ⌥Space → ⌘Space (one-shot)
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftOption, isDown: true, physicalModifiers: [.option])
    let spaceDown = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.space, isDown: true, physicalModifiers: [.option])
    #expect(spaceDown.events == [
        .key(keyCode: MacKeyCode.leftOption, isDown: false, modifiers: []),
        .key(keyCode: MacKeyCode.leftCommand, isDown: true, modifiers: [.command]),
        .key(keyCode: MacKeyCode.space, isDown: true, modifiers: [.command]),
        .key(keyCode: MacKeyCode.space, isDown: false, modifiers: [.command]),
        .key(keyCode: MacKeyCode.leftCommand, isDown: false, modifiers: []),
    ])
    // Key-ups for Space and Option produce no stray events
    #expect(kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.space, isDown: false, physicalModifiers: [.option]).events.isEmpty)
    #expect(kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftOption, isDown: false, physicalModifiers: []).events.isEmpty)
    #expect(!kb.hasHeldKeys)

    // ⌃Tab (browser/IDE tab switching) MUST pass through untouched
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftControl, isDown: true, physicalModifiers: [.control])
    let ctrlTab = kb.handleInterceptedCommand(hidUsage: HardwareKeyboardState.HIDUsage.tab, physicalModifiers: [.control])
    #expect(ctrlTab.events == [
        .key(keyCode: MacKeyCode.tab, isDown: true, modifiers: [.control]),
        .key(keyCode: MacKeyCode.tab, isDown: false, modifiers: [.control]),
    ])
    // ⌃Space (IDE autocomplete / Emacs) MUST pass through untouched
    let ctrlSpace = kb.handleInterceptedCommand(hidUsage: HardwareKeyboardState.HIDUsage.space, physicalModifiers: [.control])
    #expect(ctrlSpace.events == [
        .key(keyCode: MacKeyCode.space, isDown: true, modifiers: [.control]),
        .key(keyCode: MacKeyCode.space, isDown: false, modifiers: [.control]),
    ])
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftControl, isDown: false, physicalModifiers: [])

    // ⌥← (word jump) MUST pass through untouched
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftOption, isDown: true, physicalModifiers: [.option])
    let optLeft = kb.handlePress(hidUsage: 0x50, isDown: true, physicalModifiers: [.option])
    #expect(optLeft.events == [.key(keyCode: MacKeyCode.leftArrow, isDown: true, modifiers: [.option])])
    _ = kb.handlePress(hidUsage: 0x50, isDown: false, physicalModifiers: [.option])
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftOption, isDown: false, physicalModifiers: [])

    // ⌥⌘Space (Finder search) MUST pass through untouched
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftOption, isDown: true, physicalModifiers: [.option])
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftCommand, isDown: true, physicalModifiers: [.option, .command])
    let finderSearch = kb.handleInterceptedCommand(hidUsage: HardwareKeyboardState.HIDUsage.space, physicalModifiers: [.option, .command])
    #expect(finderSearch.events == [
        .key(keyCode: MacKeyCode.space, isDown: true, modifiers: [.option, .command]),
        .key(keyCode: MacKeyCode.space, isDown: false, modifiers: [.option, .command]),
    ])
}

@Test func controlModeRemapsControlTabAndControlSpaceViaKeyCommands() {
    var kb = HardwareKeyboardState(map: .control)

    // Hold Control, trigger ⌃Tab via intercepted UIKeyCommand → engages virtual ⌘ App Switcher
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftControl, isDown: true, physicalModifiers: [.control])
    let cmdTab = kb.handleInterceptedCommand(hidUsage: HardwareKeyboardState.HIDUsage.tab, physicalModifiers: [.control])
    #expect(cmdTab.events == [
        .key(keyCode: MacKeyCode.leftControl, isDown: false, modifiers: []),
        .key(keyCode: MacKeyCode.leftCommand, isDown: true, modifiers: [.command]),
        .key(keyCode: MacKeyCode.tab, isDown: true, modifiers: [.command]),
        .key(keyCode: MacKeyCode.tab, isDown: false, modifiers: [.command]),
    ])
    // Stray pressesEnded for Tab after UIKeyCommand must not emit duplicate keyUp
    #expect(kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.tab, isDown: false, physicalModifiers: [.control]).events.isEmpty)
    // Release Control → releases virtual ⌘
    let ctrlUp = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftControl, isDown: false, physicalModifiers: [])
    #expect(ctrlUp.events == [.key(keyCode: MacKeyCode.leftCommand, isDown: false, modifiers: [])])

    // ⌃Space via UIKeyCommand → ⌘Space
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftControl, isDown: true, physicalModifiers: [.control])
    let cmdSpace = kb.handleInterceptedCommand(hidUsage: HardwareKeyboardState.HIDUsage.space, physicalModifiers: [.control])
    #expect(cmdSpace.events == [
        .key(keyCode: MacKeyCode.leftControl, isDown: false, modifiers: []),
        .key(keyCode: MacKeyCode.leftCommand, isDown: true, modifiers: [.command]),
        .key(keyCode: MacKeyCode.space, isDown: true, modifiers: [.command]),
        .key(keyCode: MacKeyCode.space, isDown: false, modifiers: [.command]),
        .key(keyCode: MacKeyCode.leftCommand, isDown: false, modifiers: []),
    ])
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftControl, isDown: false, physicalModifiers: [])

    // ⌥Space stays untouched in Control mode (e.g. Raycast on ⌥Space)
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftOption, isDown: true, physicalModifiers: [.option])
    let optSpace = kb.handleInterceptedCommand(hidUsage: HardwareKeyboardState.HIDUsage.space, physicalModifiers: [.option])
    #expect(optSpace.events == [
        .key(keyCode: MacKeyCode.space, isDown: true, modifiers: [.option]),
        .key(keyCode: MacKeyCode.space, isDown: false, modifiers: [.option]),
    ])
}

@Test func swapControlCommandModeTranslatesModifiersAndKeyCommands() {
    var kb = HardwareKeyboardState(map: .swapControlCommand)

    // Physical Left Control → Mac Left Command
    let ctrlDown = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftControl, isDown: true, physicalModifiers: [.control])
    #expect(ctrlDown.events == [.key(keyCode: MacKeyCode.leftCommand, isDown: true, modifiers: [.command])])

    // Physical ⌃Space (intercepted) → Mac ⌘Space
    let spotlight = kb.handleInterceptedCommand(hidUsage: HardwareKeyboardState.HIDUsage.space, physicalModifiers: [.control])
    #expect(spotlight.events == [
        .key(keyCode: MacKeyCode.space, isDown: true, modifiers: [.command]),
        .key(keyCode: MacKeyCode.space, isDown: false, modifiers: [.command]),
    ])

    // Physical ⌃Tab → Mac ⌘Tab
    let tab = kb.handleInterceptedCommand(hidUsage: HardwareKeyboardState.HIDUsage.tab, physicalModifiers: [.control])
    #expect(tab.events == [
        .key(keyCode: MacKeyCode.tab, isDown: true, modifiers: [.command]),
        .key(keyCode: MacKeyCode.tab, isDown: false, modifiers: [.command]),
    ])

    let ctrlUp = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftControl, isDown: false, physicalModifiers: [])
    #expect(ctrlUp.events == [.key(keyCode: MacKeyCode.leftCommand, isDown: false, modifiers: [])])

    // Physical ⌘W (intercepted) → Mac ⌃W
    let cmdDown = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftCommand, isDown: true, physicalModifiers: [.command])
    #expect(cmdDown.events == [.key(keyCode: MacKeyCode.leftControl, isDown: true, modifiers: [.control])])
    let cmdW = kb.handleInterceptedCommand(hidUsage: 0x1A, physicalModifiers: [.command])
    #expect(cmdW.events == [
        .key(keyCode: 13, isDown: true, modifiers: [.control]),
        .key(keyCode: 13, isDown: false, modifiers: [.control]),
    ])
}

@Test func offModePassesEverythingThroughRaw() {
    var kb = HardwareKeyboardState(map: .off)

    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftOption, isDown: true, physicalModifiers: [.option])
    let optTab = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.tab, isDown: true, physicalModifiers: [.option])
    #expect(optTab.events == [.key(keyCode: MacKeyCode.tab, isDown: true, modifiers: [.option])])
    #expect(kb.virtualCommandTrigger == nil)

    let optSpace = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.space, isDown: true, physicalModifiers: [.option])
    #expect(optSpace.events == [.key(keyCode: MacKeyCode.space, isDown: true, modifiers: [.option])])
}

@Test func releaseAllClearsRegularKeysVirtualCommandAndModifiers() {
    var kb = HardwareKeyboardState(map: .option)

    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftOption, isDown: true, physicalModifiers: [.option])
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.tab, isDown: true, physicalModifiers: [.option])
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftShift, isDown: true, physicalModifiers: [.option, .shift])

    let released = kb.releaseAll()
    #expect(released == [
        .key(keyCode: MacKeyCode.tab, isDown: false, modifiers: [.shift, .command]),
        .key(keyCode: MacKeyCode.leftCommand, isDown: false, modifiers: [.shift]),
        .key(keyCode: MacKeyCode.leftShift, isDown: false, modifiers: []),
    ])
    #expect(!kb.hasHeldKeys)

    // Subsequent stray key-ups after focus returns emit nothing
    #expect(kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.tab, isDown: false, physicalModifiers: []).events.isEmpty)
    #expect(kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftOption, isDown: false, physicalModifiers: []).events.isEmpty)
}

@Test func staleModifiersSelfHealWhileCommandPeriodIsPreserved() {
    var kb = HardwareKeyboardState(map: .option)

    // Simulate iPadOS swallowing ⌘+⇧ key-ups after ⌘⇧3 screenshot without resigning active
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftCommand, isDown: true, physicalModifiers: [.command])
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftShift, isDown: true, physicalModifiers: [.command, .shift])

    // Next regular key arrives with empty physicalModifiers → stale modifiers are released first
    let aDown = kb.handlePress(hidUsage: 0x04, isDown: true, physicalModifiers: [])
    #expect(aDown.events == [
        .key(keyCode: MacKeyCode.leftShift, isDown: false, modifiers: [.command]),
        .key(keyCode: MacKeyCode.leftCommand, isDown: false, modifiers: []),
        .key(keyCode: 0, isDown: true, modifiers: []),
    ])
    _ = kb.handlePress(hidUsage: 0x04, isDown: false, physicalModifiers: [])

    // ⌘-period: iPadOS strips .command from UIKey.modifierFlags on ".", so held ⌘ MUST be preserved
    _ = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.leftCommand, isDown: true, physicalModifiers: [.command])
    let periodDown = kb.handlePress(hidUsage: HardwareKeyboardState.HIDUsage.period, isDown: true, physicalModifiers: [])
    #expect(periodDown.events == [.key(keyCode: MacKeyCode.period, isDown: true, modifiers: [.command])])
    #expect(kb.heldPhysicalKeys[HardwareKeyboardState.HIDUsage.leftCommand] == MacKeyCode.leftCommand)
}

@Test func setMapReleasesHeldKeysAndLatchedModifiersConsumeOnce() {
    var kb = HardwareKeyboardState(map: .option)

    // Latched modifier joins a regular key press and flags consumedLatched
    let press = kb.handlePress(hidUsage: 0x06, isDown: true, physicalModifiers: [], latchedModifiers: [.command])
    #expect(press.events == [.key(keyCode: 8, isDown: true, modifiers: [.command])])
    #expect(press.consumedLatched)

    // Changing map mid-press releases currently held keys cleanly
    let released = kb.setMap(.swapControlCommand)
    #expect(released == [.key(keyCode: 8, isDown: false, modifiers: [])])
    #expect(kb.map == .swapControlCommand)
    #expect(!kb.hasHeldKeys)
}
