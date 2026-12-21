import AVFoundation
import CoreAudio
import Foundation
import os
import Security
import SharedCore

/// Plays the phone's voice into the "Neosei Microphone" audio driver, which other apps on this Mac record from.
@MainActor
final class VirtualMicrophone {
    private static let micUID = "com.jerrychaox.neosei.microphone"
    private static let feedUID = "com.jerrychaox.neosei.microphone.feed"
    private nonisolated static let installedDriver = "/Library/Audio/Plug-Ins/HAL/NeoseiMicrophone.driver"
    private static let previousInputKey = "neosei.microphone.previousInput"

    let voiceKey = VoiceKeyPresser()
    private let voice = VoiceBuffer()
    private var converter = VoiceConverter()
    private var feed: (device: AudioObjectID, proc: AudioDeviceIOProcID)?
    private var stopTask: Task<Void, Never>?
    private var pressTask: Task<Void, Never>?
    private var installing = false

    init() {
        // Left behind by a process that never got to end its session.
        restoreDefaultInput()
    }

    /// The driver this app ships is installed and loaded.
    var isReady: Bool {
        Self.driverVersion(at: Self.installedDriver) == Self.bundledDriver.flatMap(Self.driverVersion)
            && Self.device(uid: Self.feedUID) != nil
    }

    /// One chunk of `MicrophoneFormat` audio; an empty one ends the utterance.
    func receive(_ pcm: Data) {
        stopTask?.cancel()
        guard !pcm.isEmpty else {
            voice.finish()
            stopTask = Task { [weak self] in
                // Whatever is still buffered is heard before the voice app is told the user is done.
                let deadline = ContinuousClock.now + .seconds(VoiceBuffer.maxSeconds + VoiceBuffer.maxLeadSeconds)
                while !Task.isCancelled, self?.voice.isDrained == false, ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self else { return }
                pressTask?.cancel()
                voiceKey.release()
                stopFeed()
            }
            return
        }
        guard startFeed() else { return }
        voice.append(converter?.convert(pcm) ?? [])
    }

    /// The session is over: the Mac gets its own microphone back.
    func endSession() {
        stopTask?.cancel()
        pressTask?.cancel()
        voiceKey.release()
        stopFeed()
        restoreDefaultInput()
    }

    // MARK: Feed

    private func startFeed() -> Bool {
        if feed != nil { return true }
        guard let device = Self.device(uid: Self.feedUID), let mic = Self.device(uid: Self.micUID) else { return false }
        var proc: AudioDeviceIOProcID?
        let voice = voice
        // A voice app opens the default input as its key goes down, and reads that input's format first: a switch
        // just before can crash it (Voxt). The key waits for the switch to settle, and the first word for the app.
        let keyDelay = max(Self.defaultInput == mic ? 0 : 0.35, voiceKey.settleSeconds)
        voice.reset(primeSeconds: voiceKey.setting.key == nil ? 0.1 : min(keyDelay + 0.4, VoiceBuffer.maxLeadSeconds))
        converter = VoiceConverter()
        // @Sendable: without it the block is main-actor isolated, and traps on Core Audio's thread.
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { @Sendable _, _, _, output, _ in
            let buffer = UnsafeMutableAudioBufferListPointer(output)[0]
            guard let data = buffer.mData else { return }
            voice.render(into: UnsafeMutableBufferPointer(
                start: data.assumingMemoryBound(to: Float.self), count: Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            ))
        }
        guard status == noErr, let proc else {
            hostLog.error("Microphone feed failed: \(status, privacy: .public)")
            return false
        }
        guard AudioDeviceStart(device, proc) == noErr else {
            AudioDeviceDestroyIOProcID(device, proc)
            return false
        }
        feed = (device, proc)
        makeDefaultInput(mic)
        pressTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(keyDelay))
            if !Task.isCancelled { self?.voiceKey.press() }
        }
        return true
    }

    private func stopFeed() {
        guard let feed else { return }
        AudioDeviceStop(feed.device, feed.proc)
        AudioDeviceDestroyIOProcID(feed.device, feed.proc)
        self.feed = nil
    }

    // MARK: Default input

    /// Voice apps mostly record from the default input, so talking makes the phone that input until the session ends.
    private func makeDefaultInput(_ mic: AudioObjectID) {
        let current = Self.defaultInput
        guard current != mic else { return }
        if let current, let uid = Self.uid(of: current) {
            UserDefaults.standard.set(uid, forKey: Self.previousInputKey)
        }
        Self.defaultInput = mic
    }

    private func restoreDefaultInput() {
        guard let previous = UserDefaults.standard.string(forKey: Self.previousInputKey) else { return }
        // Someone who has picked another input meanwhile keeps it.
        if let current = Self.defaultInput, Self.uid(of: current) == Self.micUID {
            // Headphones may be gone by now; left on the phone's microphone, the Mac would hear only silence.
            guard let device = Self.device(uid: previous) ?? Self.fallbackInput else { return }
            Self.defaultInput = device
        }
        UserDefaults.standard.removeObject(forKey: Self.previousInputKey)
    }

    // MARK: Driver

    private static var bundledDriver: String? {
        Bundle.main.builtInPlugInsURL?.appending(path: "NeoseiMicrophone.driver").path
    }

    private static func driverVersion(at path: String) -> String? {
        NSDictionary(contentsOfFile: path + "/Contents/Info.plist")?["CFBundleVersion"] as? String
    }

    /// Asks for an administrator password on this Mac's screen, copies the driver in and restarts Core Audio.
    func install() async {
        guard !installing, !isReady, let source = Self.bundledDriver else { return }
        installing = true
        defer { installing = false }
        // Off the main queue, which has to keep streaming the password prompt to the phone.
        // Root trusts neither this app's environment nor a bundle the user can write to, so the copy is checked
        // where only root can reach it. `kill`, because `killall` goes by the real user, still the one logged in,
        // and finds nothing.
        let script = """
            export PATH=/usr/bin:/bin:/usr/sbin:/sbin
            stage=$(mktemp -d /var/root/neosei.XXXXXX) &&
            ditto --noqtn --noacl "$1" "$stage/new" &&
            chown -R root:wheel "$stage/new" && chmod -R u=rwX,go=rX "$stage/new" &&
            codesign --verify --strict -R='anchor apple generic and certificate leaf[subject.OU] = "ZYLPX62WWQ"' "$stage/new" &&
            rm -rf "$2" && mv "$stage/new" "$2" && kill $(pgrep -x coreaudiod) || echo failed
            rm -rf "$stage"
            """
        let (status, output) = await Task.detached { Self.runAsRoot(script, source, Self.installedDriver) }.value
        guard status == errAuthorizationSuccess, output.isEmpty else {
            hostLog.error("Microphone driver not installed: \(status, privacy: .public) \(output, privacy: .public)")
            return
        }
        for _ in 0..<50 where !isReady { try? await Task.sleep(for: .milliseconds(200)) }
        hostLog.info("Microphone driver installed, ready=\(self.isReady, privacy: .public)")
    }

    /// Runs a shell script as root, waits for it and returns what it printed, errors included: its exit status is
    /// not to be had. The prompt names Neosei; asked for through `osascript`, it warns of an unverified script
    /// instead. Swift hides the call as deprecated, but its replacements are all persistent helpers, too much for
    /// one copy.
    private nonisolated static func runAsRoot(_ script: String, _ arguments: String...) -> (status: OSStatus, output: String) {
        typealias Execute = @convention(c) (
            AuthorizationRef, UnsafePointer<CChar>, AuthorizationFlags,
            UnsafePointer<UnsafeMutablePointer<CChar>?>, UnsafeMutablePointer<UnsafeMutablePointer<FILE>?>
        ) -> OSStatus
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "AuthorizationExecuteWithPrivileges") else {
            return (errAuthorizationToolExecuteFailure, "")
        }
        let execute = unsafeBitCast(symbol, to: Execute.self)

        var authorization: AuthorizationRef?
        var status = AuthorizationCreate(nil, nil, [], &authorization)
        guard status == errAuthorizationSuccess, let authorization else { return (status, "") }
        defer { AuthorizationFree(authorization, .destroyRights) }
        status = kAuthorizationRightExecute.withCString { name in
            var right = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &right) {
                var rights = AuthorizationRights(count: 1, items: $0)
                return AuthorizationCopyRights(authorization, &rights, nil, [.interactionAllowed, .extendRights, .preAuthorize], nil)
            }
        }
        guard status == errAuthorizationSuccess else { return (status, "") }

        // -p: a shell that is root only in effect drops that privilege by default.
        let argv = (["-p", "-c", "exec 2>&1; " + script, "sh"] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pipe: UnsafeMutablePointer<FILE>?
        status = execute(authorization, "/bin/sh", [], argv, &pipe)
        guard status == errAuthorizationSuccess, let pipe else { return (status, "") }
        defer { fclose(pipe) }
        // The tool isn't our child, so its end shows only as the end of its output.
        let output = try? FileHandle(fileDescriptor: fileno(pipe), closeOnDealloc: false).readToEnd()
        return (status, String(decoding: output ?? Data(), as: UTF8.self))
    }

    // MARK: Core Audio

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// Finds hidden devices too, which the device list leaves out.
    private static func device(uid: String) -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var uid = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &uid) {
            AudioObjectGetPropertyData(system, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    /// The built-in microphone, or any other real one on a Mac without it.
    private static var fallbackInput: AudioObjectID? {
        let inputs = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
            .filter { $0.transportType != Int32(bitPattern: kAudioDeviceTransportTypeVirtual) }
        return (inputs.first { $0.transportType == Int32(bitPattern: kAudioDeviceTransportTypeBuiltIn) } ?? inputs.first)
            .flatMap { device(uid: $0.uniqueID) }
    }

    private static func uid(of device: AudioObjectID) -> String? {
        var address = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }

    private static var defaultInput: AudioObjectID? {
        get {
            var address = address(kAudioHardwarePropertyDefaultInputDevice)
            var device = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            let status = AudioObjectGetPropertyData(system, &address, 0, nil, &size, &device)
            return status == noErr && device != kAudioObjectUnknown ? device : nil
        }
        set {
            guard var device = newValue else { return }
            var address = address(kAudioHardwarePropertyDefaultInputDevice)
            AudioObjectSetPropertyData(system, &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &device)
        }
    }
}

/// Absorbs network jitter between the control channel and the audio thread. A late word is still worth hearing,
/// so it waits rather than drops, up to `maxSeconds`.
private final class VoiceBuffer: Sendable {
    static let maxSeconds = 1.0
    /// The longest lead a voice key asks for before the first word: the key's own wait plus the voice app's start.
    static let maxLeadSeconds = 1.4
    private static let maxFrames = Int(maxSeconds * 48_000)
    private static let rebufferFrames = 4_800 // 100 ms at 48 kHz

    private struct State {
        var frames: [Float] = []
        var read = 0
        /// Held back before the first word plays; after that, only `rebufferFrames` after running dry.
        var primeFrames = rebufferFrames
        var started = false
        /// Enough is buffered, or nothing more is coming: play it.
        var playing = false

        mutating func play() {
            playing = true
            started = true
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func reset(primeSeconds: Double) {
        state.withLock { $0 = State(primeFrames: Int(primeSeconds * 48_000)) }
    }

    var isDrained: Bool {
        state.withLock { $0.read >= $0.frames.count }
    }

    func append(_ samples: [Float]) {
        state.withLock { state in
            state.frames.removeFirst(state.read)
            state.read = 0
            state.frames += samples
            // Before the first word plays, the lead is held on top of the jitter allowance, not out of it.
            let limit = Self.maxFrames + (state.started ? 0 : state.primeFrames)
            state.frames.removeFirst(max(0, state.frames.count - limit))
            if state.frames.count >= (state.started ? Self.rebufferFrames : state.primeFrames) { state.play() }
        }
    }

    func finish() {
        state.withLock { state in
            // A short utterance ends before it is primed: the silence keeps its first word for the voice app too.
            if !state.started {
                let missing = state.primeFrames - (state.frames.count - state.read)
                state.frames.insert(contentsOf: repeatElement(0, count: max(0, missing)), at: state.read)
            }
            state.play()
        }
    }

    func render(into output: UnsafeMutableBufferPointer<Float>) {
        output.update(repeating: 0)
        state.withLockUnchecked { state in
            guard state.playing else { return }
            let count = min(output.count, state.frames.count - state.read)
            for i in 0..<count { output[i] = state.frames[state.read + i] }
            state.read += count
            if count < output.count { state.playing = false }
        }
    }
}

/// `MicrophoneFormat` to the driver's 48 kHz mono Float32. Stateful, so chunks join without clicks.
private final class VoiceConverter {
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private let converter: AVAudioConverter

    init?() {
        guard let input = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: MicrophoneFormat.sampleRate, channels: 1, interleaved: true),
              let output = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.input = input
        self.output = output
        self.converter = converter
    }

    func convert(_ pcm: Data) -> [Float] {
        let frames = AVAudioFrameCount(pcm.count / MemoryLayout<Int16>.size)
        guard frames > 0, let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: frames),
              let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: frames * 2 + 64) else { return [] }
        source.frameLength = frames
        pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: source.int16ChannelData![0], count: Int(frames) * MemoryLayout<Int16>.size))
        var supplied = false
        converter.convert(to: result, error: nil) { _, status in
            status.pointee = supplied ? .noDataNow : .haveData
            defer { supplied = true }
            return supplied ? nil : source
        }
        return Array(UnsafeBufferPointer(start: result.floatChannelData![0], count: Int(result.frameLength)))
    }
}
