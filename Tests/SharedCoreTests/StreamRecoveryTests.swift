import IrohLib
import Testing
@testable import TransportKit

@Test func resumeRequiresNewPongAndVideoWithinTwoSeconds() {
    let start = ContinuousClock.now
    var controlOnly = StreamWatchdog(firstPing: 12, resuming: true, now: start)
    var videoOnly = controlOnly
    var healthy = controlOnly
    #expect(controlOnly.receivePong(12, now: start) == true)
    #expect(controlOnly.receivePong(12, now: start) == false)
    #expect(videoOnly.receivePong(11, now: start) == false)
    #expect(controlOnly.check(videoAdvanced: false, now: start + .seconds(1)) == .requestKeyframe)
    #expect(controlOnly.check(videoAdvanced: false, now: start + .seconds(2)) == .reconnect)
    #expect(videoOnly.check(videoAdvanced: true, now: start + .seconds(2)) == .reconnect)

    #expect(healthy.check(videoAdvanced: true, now: start + .seconds(1)) == .none)
    #expect(!healthy.hasRecovered)
    #expect(healthy.isProbing)
    #expect(healthy.receivePong(13, now: start + .milliseconds(1500)) == true)
    #expect(healthy.check(videoAdvanced: false, now: start + .seconds(2)) == .none)
    #expect(healthy.hasRecovered)
    #expect(!healthy.isProbing)
}

@Test func liveVideoCannotHideAHalfOpenControlChannel() {
    let start = ContinuousClock.now
    var watchdog = StreamWatchdog(firstPing: 1, resuming: false, now: start)
    watchdog.receivePong(1, now: start)
    #expect(watchdog.check(videoAdvanced: true, now: start + .seconds(4)) == .none)
    #expect(watchdog.check(videoAdvanced: true, now: start + .seconds(5)) == .reconnect)
}

@Test func staticDesktopGetsAKeyframeProbeBeforeGivingUp() {
    let start = ContinuousClock.now
    var watchdog = StreamWatchdog(firstPing: 1, resuming: false, now: start)
    watchdog.receivePong(1, now: start)
    #expect(watchdog.check(videoAdvanced: true, now: start) == .none)
    watchdog.receivePong(9, now: start + .seconds(8))
    #expect(watchdog.check(videoAdvanced: false, now: start + .seconds(8)) == .requestKeyframe)
    #expect(watchdog.check(videoAdvanced: false, now: start + .seconds(9)) == .none)
    var stalled = watchdog
    #expect(watchdog.check(videoAdvanced: true, now: start + .seconds(10)) == .none)
    #expect(watchdog.check(videoAdvanced: false, now: start + .seconds(12)) == .none)
    #expect(stalled.check(videoAdvanced: false, now: start + .seconds(12)) == .reconnect)
}

@Test func coldMediaDialHasTimeButCannotStayBlackForever() {
    let start = ContinuousClock.now
    var watchdog = StreamWatchdog(firstPing: 1, resuming: false, now: start)
    watchdog.receivePong(1, now: start)
    #expect(watchdog.check(videoAdvanced: false, now: start + .seconds(2)) == .requestKeyframe)
    watchdog.receivePong(6, now: start + .seconds(6))
    #expect(watchdog.check(videoAdvanced: false, now: start + .seconds(6)) == .none)
    #expect(watchdog.check(videoAdvanced: false, now: start + .seconds(8)) == .reconnect)
    #expect(!watchdog.hasRecovered)
}

@Test func backgroundPausesRetriesAndForegroundRestoresBudget() {
    var retries = StreamRetries()
    #expect(retries.nextDelay() == .milliseconds(500))
    retries.suspend()
    for _ in 0..<10 { #expect(retries.nextDelay() == nil) }
    retries.resume()
    for ms in [500, 1000, 2000, 4000, 4000, 4000] {
        #expect(retries.nextDelay() == .milliseconds(ms))
    }
    #expect(retries.nextDelay() == nil)
    retries.suspend()
    retries.resume()
    #expect(retries.nextDelay() == .milliseconds(500))
}

// Simulate an FFI connection whose network path has died but whose QUIC idle timer hasn't fired.
private final class OpenConnection: Connection, @unchecked Sendable {
    override func closeReason() -> String? { nil }
}

@Test func irohInvalidationBypassesOpenConnectionForOnlyThatPeer() async throws {
    let peers = IrohPeers()
    let old = OpenConnection(noHandle: .init())
    let fresh = OpenConnection(noHandle: .init())
    _ = try await peers.connection(to: "mac") { old }
    _ = try await peers.connection(to: "other") { old }
    #expect(try await peers.connection(to: "mac") { fresh } === old)
    await peers.invalidate("mac")
    #expect(try await peers.connection(to: "mac") { fresh } === fresh)
    #expect(await peers.established("other") === old)
}

@Test func lateIrohDialCannotOverwriteReplacement() async throws {
    let peers = IrohPeers()
    let (events, started) = AsyncStream.makeStream(of: Void.self)
    let (results, complete) = AsyncStream.makeStream(of: OpenConnection.self)
    let delayed = Task {
        try await peers.connection(to: "mac") {
            started.yield()
            return try #require(await results.first { _ in true })
        }
    }
    _ = await events.first { _ in true }
    await peers.invalidate("mac")
    let fresh = try await peers.connection(to: "mac") { OpenConnection(noHandle: .init()) }
    complete.yield(OpenConnection(noHandle: .init()))
    await #expect(throws: CancellationError.self) { try await delayed.value }
    #expect(await peers.established("mac") === fresh)
}
