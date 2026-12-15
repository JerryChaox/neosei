import AppKit
import IOKit.pwr_mgt
import Observation
import SharedCore
import TransportKit

/// Keeps the Mac awake for hosting, carries out remote power actions, and tracks whether the screen is locked.
@MainActor @Observable
final class PowerManager {
    var keepAwakeEnabled: Bool {
        didSet {
            guard keepAwakeEnabled != oldValue else { return }
            UserDefaults.standard.set(keepAwakeEnabled, forKey: Self.keepAwakeKey)
            updateAssertions()
            onStateChanged?()
        }
    }
    private(set) var isScreenLocked = PowerManager.queryScreenLocked() {
        didSet { if isScreenLocked != oldValue { onStateChanged?() } }
    }
    /// Read live: the primary interface, and with a private Wi-Fi address its MAC, changes with the network.
    var primaryMACAddress: String? { Self.primaryMACAddress() }

    /// Fires when the lock state or Keep Awake changes.
    @ObservationIgnored var onStateChanged: (@MainActor () -> Void)?

    @ObservationIgnored private var isStreamingActive = false
    @ObservationIgnored private var systemSleepAssertion: IOPMAssertionID?
    @ObservationIgnored private var displaySleepAssertion: IOPMAssertionID?
    /// Reused across calls, as IOPMAssertionDeclareUserActivity asks.
    @ObservationIgnored private var userActivityAssertion = IOPMAssertionID(0)
    @ObservationIgnored private var lockObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var lockRecheck: Task<Void, Never>?
    @ObservationIgnored private var unlockTask: Task<Void, Never>?

    private static let keepAwakeKey = "keepAwakeEnabled"

    init() {
        keepAwakeEnabled = UserDefaults.standard.bool(forKey: Self.keepAwakeKey)
        updateAssertions()
        lockObservers = [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)].map { name, locked in
            DistributedNotificationCenter.default().addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Reconcile against live CGSession state rather than blindly latching `true`:
                    // macOS can post `screenIsLocked` for idle screen savers or missed unlock transitions.
                    self.isScreenLocked = locked ? Self.queryScreenLocked() : false
                    self.recheckLockState(restart: true)
                }
            }
        }
    }

    isolated deinit {
        lockObservers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        [systemSleepAssertion, displaySleepAssertion].compactMap { $0 }.forEach { IOPMAssertionRelease($0) }
    }

    func setStreamingActive(_ active: Bool) {
        guard active != isStreamingActive else { return }
        isStreamingActive = active
        updateAssertions()
    }

    // MARK: - Remote Actions

    func perform(_ action: PowerAction) {
        switch action {
        case .lock:
            lockScreen()
            recheckLockState(restart: true)
        case .displaySleep: Self.pmset("displaysleepnow")
        case .sleep: Self.pmset("sleepnow")
        case .wake:
            wakeDisplay()
            recheckLockState(restart: true)
        case .setKeepAwakeOn: keepAwakeEnabled = true
        case .setKeepAwakeOff: keepAwakeEnabled = false
        }
    }

    /// The password is only ever handed to the event stream — never logged or stored.
    func unlockSession(password: String) {
        // A second request while the first is still being typed would land in the same password field.
        guard unlockTask == nil else { return }
        let displayWasAsleep = Self.isDisplayAsleep
        unlockTask = Task {
            defer { unlockTask = nil }
            await wakeDisplayAndWait()
            if displayWasAsleep {
                // A sleeping display takes far longer than a screen saver to bring up the password field, and
                // keys typed before it is up are lost.
                try? await Task.sleep(for: .milliseconds(600))
            }
            // Otherwise the password's first character does it, and without a lock the rest goes to the frontmost app.
            if refreshLockState() { InputInjector.endScreenSaver() }
            // The lock screen's password field takes focus a moment after the display wakes.
            try? await Task.sleep(for: .milliseconds(400))
            // Typed into an unlocked session, the password would land in whatever app is frontmost.
            guard refreshLockState() else { return }
            InputInjector.unlockWithPassword(password)
            recheckLockState(restart: true)
            // loginwindow needs a moment to act on it before another attempt makes sense.
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Input reached a Mac believed locked: it may just have dismissed a screen saver or completed the password.
    func reconcileLockStateAfterInput() {
        guard lockRecheck == nil else { return }
        refreshLockState()
        recheckLockState(restart: false)
    }

    /// The session dictionary can trail the event that changes it (a lock notification, the input that dismisses
    /// a screen saver, a typed password) by a second or more, and the matching notification doesn't always come.
    private func recheckLockState(restart: Bool) {
        if restart {
            lockRecheck?.cancel()
            lockRecheck = nil
        }
        guard lockRecheck == nil else { return }
        lockRecheck = Task { [weak self] in
            for delay in [300, 1200, 2000] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, let self else { return }
                self.refreshLockState()
            }
            self?.lockRecheck = nil
        }
    }

    /// Reconciles `isScreenLocked` directly against WindowServer's live `CGSessionCopyCurrentDictionary()`.
    /// Returns the authoritative current lock state so stale/missed distributed notifications never linger.
    @discardableResult
    func refreshLockState() -> Bool {
        let actual = Self.queryScreenLocked()
        isScreenLocked = actual
        return actual
    }

    /// Declares local user activity to wake the display.
    func wakeDisplay() {
        IOPMAssertionDeclareUserActivity("Neosei remote wake" as CFString, kIOPMUserActiveLocal, &userActivityAssertion)
    }

    /// Not simply nonzero: a display that can't be queried reads -1.
    private static var isDisplayAsleep: Bool { CGDisplayIsAsleep(CGMainDisplayID()) == 1 }

    /// No virtual display can be created while the display sleeps.
    func wakeDisplayAndWait() async {
        wakeDisplay()
        for _ in 0..<30 where Self.isDisplayAsleep {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Wakes the display on client connect and checks whether the session is genuinely password-locked.
    /// macOS reports `CGSSessionScreenIsLocked` for an idle screen saver even when no password is required, and
    /// declared user activity doesn't end the saver: only a key press or click does, within ~50ms.
    func wakeAndRefreshLockState() async -> Bool {
        wakeDisplay()
        guard refreshLockState() else { return false }
        InputInjector.endScreenSaver()
        for _ in 0..<5 {
            try? await Task.sleep(for: .milliseconds(100))
            if !refreshLockState() { return false }
        }
        recheckLockState(restart: true)
        return true
    }

    private func lockScreen() {
        // What the Apple menu's Lock Screen calls; private, so resolved at runtime with the ⌃⌘Q shortcut as fallback.
        if let login = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/A/login", RTLD_LAZY),
           let symbol = dlsym(login, "SACLockScreenImmediate") {
            unsafeBitCast(symbol, to: (@convention(c) () -> Void).self)()
        } else {
            InputInjector.tap(12, flags: [.maskControl, .maskCommand])
        }
    }

    private static func pmset(_ verb: String) {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/pmset")
        process.arguments = [verb]
        do {
            try process.run()
        } catch {
            hostLog.error("pmset \(verb, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Sleep Assertions

    private func updateAssertions() {
        Self.hold(kIOPMAssertionTypePreventUserIdleSystemSleep, if: keepAwakeEnabled || isStreamingActive, in: &systemSleepAssertion)
        Self.hold(kIOPMAssertionTypePreventUserIdleDisplaySleep, if: isStreamingActive, in: &displaySleepAssertion)
    }

    private static func hold(_ type: String, if wanted: Bool, in assertion: inout IOPMAssertionID?) {
        if wanted, assertion == nil {
            var id = IOPMAssertionID(0)
            if IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Neosei" as CFString, &id) == kIOReturnSuccess {
                assertion = id
            } else {
                hostLog.error("Failed to create \(type, privacy: .public) assertion")
            }
        } else if !wanted, let id = assertion {
            IOPMAssertionRelease(id)
            assertion = nil
        }
    }

    // MARK: - System State

    /// Authoritative screen-lock check from `CGSessionCopyCurrentDictionary()`.
    /// Returns `true` ONLY when an on-console GUI session explicitly reports `CGSSessionScreenIsLocked == true`.
    static func queryScreenLocked(sessionDictionary: [String: Any]? = CGSessionCopyCurrentDictionary() as? [String: Any]) -> Bool {
        guard let dict = sessionDictionary else { return false }
        if let onConsole = (dict["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue, !onConsole {
            return false
        }
        return (dict["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true
    }

    /// The MAC (`aa:bb:cc:dd:ee:ff`) of the `en*` interface carrying the LAN IPv4, else of the lowest active `en*`.
    static func primaryMACAddress() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return nil }
        defer { freeifaddrs(head) }

        var macs: [String: String] = [:]
        var lanInterfaces: Set<String> = []
        for entry in sequence(first: head, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("en"), flags & IFF_UP != 0, flags & IFF_RUNNING != 0, let addr = entry.pointee.ifa_addr else { continue }
            switch Int32(addr.pointee.sa_family) {
            case AF_LINK:
                macs[name] = addr.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { link -> String? in
                    guard link.pointee.sdl_alen == 6 else { return nil }
                    // LLADDR(): the address follows the interface name inside sdl_data.
                    let offset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data)! + Int(link.pointee.sdl_nlen)
                    let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(link) + offset, count: 6)
                    guard bytes.contains(where: { $0 != 0 }) else { return nil }
                    return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
                }
            case AF_INET:
                let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { String(cString: inet_ntoa($0.pointee.sin_addr)) }
                if !ip.hasPrefix("169.254."), !EmbeddedTailscale.isTailscaleAddress(ip) { lanInterfaces.insert(name) }
            default:
                break
            }
        }
        let candidates = macs.keys.sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        return (candidates.first(where: lanInterfaces.contains) ?? candidates.first).flatMap { macs[$0] }
    }
}
