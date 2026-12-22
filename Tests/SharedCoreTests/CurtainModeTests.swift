import Foundation
import Testing
@testable import SharedCore

// MARK: - Wire Protocol Compatibility

@Test func curtainProtocolRoundTrip() throws {
    let messages: [ControlMessage] = [
        .hostState(isLocked: false, keepAwake: true, macAddress: "aa:bb:cc:dd:ee:ff", microphoneReady: true, voiceKey: VoiceKey(), curtainMode: true),
        .hostState(isLocked: true, keepAwake: false, macAddress: nil, microphoneReady: false, voiceKey: nil, curtainMode: false),
        .hostState(isLocked: false, keepAwake: false, macAddress: nil, microphoneReady: nil, voiceKey: nil, curtainMode: nil),
        .setCurtainMode(true),
        .setCurtainMode(false),
    ]
    for msg in messages {
        let encoded = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: encoded)
        #expect(decoded == msg)
    }
}

@Test func legacyHostStateWithoutCurtainModeDecodesCleanly() throws {
    // Wire JSON emitted by an older host that predates `curtainMode`.
    let legacyJSON = #"{"hostState":{"isLocked":false,"keepAwake":true,"macAddress":"aa:bb:cc:dd:ee:ff","microphoneReady":true}}"#
    let decoded = try JSONDecoder().decode(ControlMessage.self, from: Data(legacyJSON.utf8))
    #expect(decoded == .hostState(
        isLocked: false,
        keepAwake: true,
        macAddress: "aa:bb:cc:dd:ee:ff",
        microphoneReady: true,
        voiceKey: nil,
        curtainMode: nil
    ))
}

@Test func newHostStateWithCurtainModeDecodesOnLegacyClient() throws {
    // Mirrors the shape of an older client's `hostState` decoder that doesn't know about `curtainMode`.
    enum LegacyControlMessage: Decodable, Equatable {
        case hostState(isLocked: Bool, keepAwake: Bool, macAddress: String?, microphoneReady: Bool? = nil, voiceKey: VoiceKey? = nil)
    }
    let modern = ControlMessage.hostState(
        isLocked: false,
        keepAwake: true,
        macAddress: "11:22:33:44:55:66",
        microphoneReady: true,
        voiceKey: VoiceKey(key: .fn, trigger: .hold),
        curtainMode: true
    )
    let encoded = try JSONEncoder().encode(modern)
    let legacyDecoded = try JSONDecoder().decode(LegacyControlMessage.self, from: encoded)
    #expect(legacyDecoded == .hostState(
        isLocked: false,
        keepAwake: true,
        macAddress: "11:22:33:44:55:66",
        microphoneReady: true,
        voiceKey: VoiceKey(key: .fn, trigger: .hold)
    ))
}

// MARK: - CurtainStateMachine

@Test func headlessMacNeverActivatesCurtain() {
    var sm = CurtainStateMachine(isEnabled: false, isStreaming: false, hasPhysicalDisplay: false)
    #expect(sm.status == .unavailable)
    #expect(sm.wireState == nil)
    #expect(!sm.isShieldActive)

    let enableT = sm.setEnabled(true)
    #expect(sm.status == .unavailable)
    #expect(sm.wireState == nil)
    #expect(!enableT.shouldActivateShield)

    let streamT = sm.setStreaming(true)
    #expect(sm.status == .unavailable)
    #expect(sm.wireState == nil)
    #expect(!streamT.shouldActivateShield)
    #expect(!sm.isShieldActive)
}

@Test func curtainArmsWhileIdleAndEngagesOnStreamAndAutoLiftsOnDisconnect() {
    var sm = CurtainStateMachine(isEnabled: false, isStreaming: false, hasPhysicalDisplay: true)
    #expect(sm.status == .off)
    #expect(sm.wireState == false)

    // Enabling while idle arms Curtain Mode without blacking out the local screen.
    let armed = sm.setEnabled(true)
    #expect(sm.status == .armed)
    #expect(!sm.isShieldActive)
    #expect(!armed.shouldActivateShield)
    #expect(sm.wireState == false)

    // Starting a remote stream engages the shield.
    let started = sm.setStreaming(true)
    #expect(sm.status == .active)
    #expect(sm.isShieldActive)
    #expect(started.shouldActivateShield)
    #expect(!started.shouldDeactivateShield)
    #expect(started.wireStateChanged)
    #expect(sm.wireState == true)

    // Disconnecting immediately lifts the shield while staying armed for the next session.
    let stopped = sm.setStreaming(false)
    #expect(sm.status == .armed)
    #expect(sm.isEnabled)
    #expect(!sm.isShieldActive)
    #expect(stopped.shouldDeactivateShield)
    #expect(stopped.wireStateChanged)
    #expect(sm.wireState == false)
}

@Test func curtainMidStreamToggleAndLocalEscape() {
    var sm = CurtainStateMachine(isEnabled: false, isStreaming: true, hasPhysicalDisplay: true)
    #expect(sm.status == .off)
    #expect(sm.wireState == false)

    let on = sm.setEnabled(true)
    #expect(sm.status == .active)
    #expect(on.shouldActivateShield)
    #expect(sm.wireState == true)

    // Local user presses escape shortcut: shield lifts immediately and preference flips off.
    let escaped = sm.localEscapeTriggered()
    #expect(sm.status == .off)
    #expect(!sm.isEnabled)
    #expect(!sm.isShieldActive)
    #expect(escaped.shouldDeactivateShield)
    #expect(escaped.wireStateChanged)
    #expect(sm.wireState == false)
}

@Test func curtainHandlesMonitorHotplugAndUnplugMidStream() {
    var sm = CurtainStateMachine(isEnabled: true, isStreaming: true, hasPhysicalDisplay: false)
    #expect(sm.status == .unavailable)
    #expect(sm.wireState == nil)

    // Plugging in a physical monitor mid-stream engages the curtain.
    let plugged = sm.setHasPhysicalDisplay(true)
    #expect(sm.status == .active)
    #expect(plugged.shouldActivateShield)
    #expect(plugged.wireStateChanged)
    #expect(sm.wireState == true)

    // Unplugging all physical monitors lifts the curtain and hides the option on wire.
    let unplugged = sm.setHasPhysicalDisplay(false)
    #expect(sm.status == .unavailable)
    #expect(unplugged.shouldDeactivateShield)
    #expect(unplugged.wireStateChanged)
    #expect(sm.wireState == nil)
}

// MARK: - CurtainEscapeDetector

@Test func escapeDetectorChordTriggersImmediately() {
    var detector = CurtainEscapeDetector()

    // Non-matching chords do not trigger.
    let cmdC = detector.handleKeyDown(keyCode: MacKeyCode.c, modifiers: [.command], timestamp: 1.0)
    let ctrlOptC = detector.handleKeyDown(keyCode: MacKeyCode.c, modifiers: [.control, .option], timestamp: 1.1)
    let allModsC = detector.handleKeyDown(keyCode: MacKeyCode.c, modifiers: [.control, .option, .shift, .command], timestamp: 1.2)
    let wrongKey = detector.handleKeyDown(keyCode: MacKeyCode.v, modifiers: [.control, .option, .command], timestamp: 1.3)
    #expect(!cmdC)
    #expect(!ctrlOptC)
    #expect(!allModsC)
    #expect(!wrongKey)

    // Exact ⌃⌥⌘C triggers immediately.
    let matched = detector.handleKeyDown(keyCode: MacKeyCode.c, modifiers: [.control, .option, .command], timestamp: 1.4)
    #expect(matched)
}

@Test func escapeDetectorFiveEscapesWithinWindow() {
    var detector = CurtainEscapeDetector()

    let t1 = detector.handleKeyDown(keyCode: MacKeyCode.escape, modifiers: [], timestamp: 10.0)
    let t2 = detector.handleKeyDown(keyCode: MacKeyCode.escape, modifiers: [], timestamp: 10.3)
    let t3 = detector.handleKeyDown(keyCode: MacKeyCode.escape, modifiers: [], timestamp: 10.6)
    let t4 = detector.handleKeyDown(keyCode: MacKeyCode.escape, modifiers: [], timestamp: 10.9)
    let t5 = detector.handleKeyDown(keyCode: MacKeyCode.escape, modifiers: [], timestamp: 11.2)
    #expect(!t1 && !t2 && !t3 && !t4)
    #expect(t5)

    // After triggering, streak is cleared so a single extra Esc does not re-trigger.
    let t6 = detector.handleKeyDown(keyCode: MacKeyCode.escape, modifiers: [], timestamp: 11.3)
    #expect(!t6)
}

@Test func escapeDetectorResetsOnExpiryOrOtherKey() {
    var detector = CurtainEscapeDetector()

    // 4 taps, then an intervening key breaks the streak.
    for i in 0..<4 {
        let hit = detector.handleKeyDown(keyCode: MacKeyCode.escape, modifiers: [], timestamp: Double(i) * 0.2)
        #expect(!hit)
    }
    let other = detector.handleKeyDown(keyCode: MacKeyCode.returnKey, modifiers: [], timestamp: 0.9)
    let afterOther = detector.handleKeyDown(keyCode: MacKeyCode.escape, modifiers: [], timestamp: 1.0)
    #expect(!other)
    #expect(!afterOther)

    // Taps spaced too far apart expire out of the 2-second window.
    detector.reset()
    for t in [0.0, 0.8, 1.6, 2.4, 3.2] {
        let hit = detector.handleKeyDown(keyCode: MacKeyCode.escape, modifiers: [], timestamp: t)
        #expect(!hit)
    }

    // Modified Esc does not count toward the bare Esc tap streak.
    detector.reset()
    for i in 0..<4 {
        let hit = detector.handleKeyDown(keyCode: MacKeyCode.escape, modifiers: [], timestamp: 20.0 + Double(i) * 0.2)
        #expect(!hit)
    }
    let cmdEsc = detector.handleKeyDown(keyCode: MacKeyCode.escape, modifiers: [.command], timestamp: 20.9)
    let afterCmdEsc = detector.handleKeyDown(keyCode: MacKeyCode.escape, modifiers: [], timestamp: 21.0)
    #expect(!cmdEsc)
    #expect(!afterCmdEsc)
}

@Test func remoteCardCurtainEngagesImmediatelyAndAutoLiftsOnStreamEnd() throws {
    var sm = CurtainStateMachine(isEnabled: false, isStreaming: false, hasPhysicalDisplay: true)
    #expect(sm.status == .off)
    #expect(sm.wireState == false)

    // Turning Curtain Mode on from a remote preview card shields immediately before any stream starts.
    let engage = sm.setRemoteRequested(true)
    #expect(engage.shouldActivateShield)
    #expect(sm.status == .active)
    #expect(sm.wireState == true)

    // Starting a stream keeps the shield active seamlessly; ending the stream lifts it automatically.
    let streamStart = sm.setStreaming(true)
    #expect(!streamStart.shouldDeactivateShield)
    #expect(sm.status == .active)

    let streamEnd = sm.setStreaming(false)
    #expect(streamEnd.shouldDeactivateShield)
    #expect(sm.status == .armed)
    #expect(sm.wireState == false)

    // PreviewFrame wire format carries optional curtainMode and stays backward-compatible.
    let msg = ControlMessage.previewFrame(hostName: "MacBook Pro", width: 960, height: 600, jpegData: Data([1, 2, 3]), activeClientName: nil, curtainMode: true)
    let encoded = try JSONEncoder().encode(msg)
    let decoded = try JSONDecoder().decode(ControlMessage.self, from: encoded)
    #expect(decoded == msg)

    var json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: [String: Any]])
    #expect(json["previewFrame"]?.removeValue(forKey: "curtainMode") != nil)
    let legacyData = try JSONSerialization.data(withJSONObject: json)
    let legacyDecoded = try JSONDecoder().decode(ControlMessage.self, from: legacyData)
    #expect(legacyDecoded == .previewFrame(hostName: "MacBook Pro", width: 960, height: 600, jpegData: Data([1, 2, 3]), activeClientName: nil, curtainMode: nil))
}
