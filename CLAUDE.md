# Neosei — Engineering & Design Contract

Native Apple-ecosystem remote desktop over Tailscale (inspired by Yosei).
Host: macOS 26+ (Apple Silicon). Clients: iOS 26+ / iPadOS 26+ / macOS 26+.

## Architecture (Monorepo)

```
neosei/
├── Package.swift                 # SwiftPM shared libraries & CLI tools
├── project.yml                   # XcodeGen spec (MacHost + AppleClient apps)
├── Sources/
│   ├── CVirtualDisplayBridge/    # ObjC declarations for CGVirtualDisplay
│   ├── SharedCore/               # Wire protocol, frame headers, control messages, crypto
│   ├── TransportKit/             # Network.framework (QUIC control + UDP/QUIC media), Bonjour, Tailscale
│   ├── DisplayProbe/             # CLI probe & benchmark (virtual display + SCK + VT)
│   ├── MacHost/                  # macOS menu bar host app (owned by claude-host)
│   ├── MicDriver/                # Core Audio driver: the "Neosei Microphone" input Mac apps record from
│   └── AppleClient/              # iOS/iPadOS/macOS SwiftUI client (owned by claude-client)
└── Tests/
    └── SharedCoreTests/
```

### Module Ownership (Multi-Agent Collaboration)
- `SharedCore` & `TransportKit` & `project.yml` & `Package.swift`: **Contract files** — coordinate before changing wire types or target names.
- `Sources/MacHost/**`: Owned by `claude-host` (work on branch `feat/mac-host` when doing parallel work).
- `Sources/AppleClient/**`: Owned by `claude-client` (work on branch `feat/apple-client` when doing parallel work).
- `Sources/DisplayProbe/**` & `macmini` remote verification: Driven by coordinator (`Antigravity`).

## Wire Protocol v1 (`SharedCore`)

1. **Authentication & E2EE Handshake (LOCKED — P1)**:
   - Immediately on TCP accept (`47910`), Host generates 32B `nonce` + ephemeral `Curve25519.KeyAgreement.PrivateKey` and sends plaintext `.authChallenge(hostID, hostName, nonce, ephemeralPublicKey)`.
   - Client replies plaintext `.authResponse(clientID, clientName, publicKey, ephemeralPublicKey, signature, autoTrustProof, pairingCode)`:
     - `signature` signs `DeviceIdentity.authTranscript(nonce:hostEphemeral:clientEphemeral:)`.
     - `autoTrustProof` is `DeviceIdentity.autoTrustProof(token:nonce:)` if `DeviceIdentity.clientLookupAutoTrustToken(for: hostID)` succeeded (same Apple ID iCloud Keychain → zero-code pairing!).
     - `pairingCode` is optional 6-digit code entered by user for cross-Apple-ID machines.
   - Host verifies signature + checks (a) Trusted Clients whitelist, OR (b) `autoTrustProof`, OR (c) current 6-digit `pairingCode` (auto-adding to whitelist on (b)/(c)).
   - If accepted: Host sends plaintext `.authResult(accepted: true, reason: nil)` then IMMEDIATELY derives `(controlCipher, mediaCipher) = SessionCipher.derivePair(sharedSecret:nonce:isHost:true)` and enables encryption on `ControlSession` (`enableEncryption(tx: controlCipher, rx: controlCipher)`). Client does the exact same on receiving `.authResult(accepted: true)` (`isHost: false`), passing `mediaCipher` to `MediaStreamClient` (and Host calls `mediaServer.setCipher(mediaCipher)` on `.hello`).
   - If rejected: Host sends `.authResult(accepted: false, reason: "pairing_required" | "invalid_code")` and refuses `.requestPreview` / `.hello` (zero screen leakage to untrusted devices!).

2. **Control Channel** (encrypted length-prefixed JSON `ControlMessage` after auth):
   - `hello` / `welcome`: protocol version, device name, capabilities, display spec (logical width/height, scale, refreshRate).
   - `displayResize`: dynamic virtual display rebuild on device rotation or window resize.
   - `input`: pointer move/down/up (direct touch & relative trackpad), scroll, pinch, key down/up with modifiers.
   - `clipboard`: bidirectional UTF-8 text sync.
   - `requestIDR`: client requests immediate keyframe on packet loss / foreground resume.
   - `microphone` / `installMicrophone`: the iPhone's or iPad's voice as `MicrophoneFormat` PCM (empty = end of utterance), and the request to install the driver Mac apps hear it through (`hostState.microphoneReady`: nil = unsupported host, false = not installed).
   - `ping` / `pong`: RTT & clock telemetry.
2. **Media Channel** (low-latency framed HEVC over `MediaUDPSender` / `MediaUDPReceiver` in `TransportKit`):
   - `MediaPacketHeader` (24B) handles UDP fragmentation safely under WireGuard/Tailscale MTU (1180B chunks).
   - **Wire Video Format (LOCKED)**:
     - Before every keyframe, Host sends a `kind: .video, flags: [.config]` packet containing `HEVCParameterSetCodec.encode([vps, sps, pps])`.
     - Video frames (`kind: .video`, with `.keyframe` on sync frames) contain raw **HVCC 4-byte big-endian length-prefixed NALUs** copied directly from VideoToolbox `CMBlockBuffer`, so Client feeds them straight into `CMVideoFormatDescriptionCreateFromHEVCParameterSets` + `AVSampleBufferDisplayLayer` with zero Annex-B conversion.
   - **Wire Audio Format (LOCKED — P2)**:
     - `kind: .audio`, `flags: [.audioAAC]`: Apple native **AAC-LC (`kAudioFormatMPEG4AAC`, 48000 Hz, 2-channel, ~96kbps)** raw AAC access unit frames (1024 PCM samples per frame) encoded/decoded via `AVAudioConverter`. Keep the 250ms silence gate on Host.
     - `kind: .audio`, `flags: []`: Legacy fallback — raw **48000 Hz, 2-channel interleaved signed 16-bit little-endian PCM** (`Int16`, 4 bytes per stereo frame). Client `AudioPlayer` MUST support both `.audioAAC` and legacy uncompressed PCM seamlessly.
3. **Embedded Tailscale (`TransportKit.EmbeddedTailscale` — LOCKED — P2)**:
   - Built-in userspace WireGuard (`tsnet`) compiled into `Vendor/NeoseiTailscale.xcframework` (macOS + iOS arm64). Never claims the OS VPN slot → coexists with Clash / Surge / Shadowrocket on iOS & macOS.
   - `EmbeddedTailscale.shared` (`@MainActor @Observable`):
     - `state`: `.stopped | .starting | .needsLogin(URL) | .running(ip:loginName:) | .error(String)`
     - `isEnabled`, `isRunning`, `selfIP`, `loginName`, `peers`, `neoseiMacPeers`, `onlineMacPeers`
     - `start(hostname: String, hostMode: Bool)`, `stop()`, `logout()`
     - `EmbeddedTailscale.openProxy(targetIP:targetPort:) -> UInt16?` & `closeProxy(_ localPort: UInt16)`: opens/closes a local `127.0.0.1:<localPort>` TCP forwarder over the embedded WireGuard tunnel (use whenever `EmbeddedTailscale.shared.isRunning` and `EmbeddedTailscale.isTailscaleAddress(host)` is true).
     - `EmbeddedTailscale.isTrustedLocalEndpoint(_ endpoint: String) -> Bool`: Host checks `source.remoteEndpointString` (from `ControlSession`) for Tier-3 same-Tailscale-account auto-trust on connections arriving through `tsnet`.

## UI Design Rules (STRICT — Apple Liquid Glass, Zero AI Slop)

Every view in `MacHost` and `AppleClient` MUST follow these rules:

1. **Native Apple Liquid Glass (iOS/macOS 26+ SDK)**:
   - Use `.glassEffect(.regular.interactive(), in: .capsule)` / `GlassEffectContainer` / `glassEffectID(_:in:)` morphing for floating controls, pills, and overlays.
   - Reserve Liquid Glass **strictly for the floating navigation/control layer** — never coat lists, content backgrounds, or settings rows in glass.
   - Use SF Symbols exclusively for icons; follow system dynamic type, spacing, and automatic Light/Dark Mode.
2. **Zero AI Slop / Zero Filler Copy**:
   - **NEVER** add welcome screens, marketing taglines, explanatory paragraphs, "How it works" cards, security reassurance banners ("End-to-end encrypted for your privacy!"), decorative gradients, or multi-line settings footers.
   - **Exception — guidance the user asks for**: a few short lines behind an ⓘ popover, and one-line steps of a first-run guide (shown only while there is nothing to show, e.g. no Macs yet), are allowed. Keep each to what the user gets or must do; key security words may be bold, names of outside services may link to their sites.
   - **One icon + 1–3 words max** wherever an icon + label already communicates intent.
3. **Stream Canvas (`AppleClient`)**:
   - Remote Mac desktop fills **100% edge-to-edge** (`.ignoresSafeArea()`), zero letterbox bars, save for the iOS control bar's strip.
   - macOS chrome is **one minimal draggable/dockable Liquid Glass handle** (side edge / top / floating / hidden) that morphs (`glassEffectID`) into a compact glass icon bar.
   - iOS has one `ControlBar` everywhere: three groups across the foot of a roomy screen (iPad, unfolded Duo), in a strip of its own below the Mac until hidden; floating on an iPhone held sideways, shown in full on turning and folded after 6 s of no touch into a handle in a black side margin, which drags to any corner and unfolds the bar along that corner's edge; one capsule between the Mac and the trackpad upright; above the keyboard whenever that is up.
4. **Home Stage (`AppleClient` — Jobs-Grade Liquid Glass Preview Gallery)**:
   - **NEVER** use a boring Settings-style grey `List` for Macs.
   - Show each Mac as a **tactile, rounded-corner Liquid Glass display preview frame** displaying a **real live/cached screenshot of that Mac's screen** (fetched via `ControlMessage.requestPreview` / `.previewFrame`, cached locally for 0ms instant open).
   - Minimal floating glass caption on/below the frame: `[SF Symbol] + [Mac Name] + [tiny LAN/Tailscale/offline dot]`. No IPs, no subtitles, no "Tap to connect" text.
   - iPhone: smooth vertical preview stack (centered hero card when 1 Mac, vertical `LazyVStack` when 2+ Macs); iPad/macOS: centered hero glass preview when 1 Mac, adaptive glass preview grid when 2+ Macs.
   - Subtle ambient backdrop derived from the active preview (ultra-low opacity blur, Apple-grade restraint).
   - Floating circular Liquid Glass buttons top-right: Network, `+`, and on macOS a gear (Settings… ⌘,) that slides this Mac's host settings in as a trailing inspector, with an orange dot while a permission is missing (green while an update waits). Context menu for Refresh / Remove.
   - Tapping the preview card transitions seamlessly into full-screen edge-to-edge `StreamView`.
   - A Mac's Copy (`PairingInvite`) is noticed by its pasteboard type alone, which asks no paste permission, and offered in a bottom `Copied Mac` pill whose system `PasteButton` adds that Mac and opens it with the invite's code; a stale code falls back once to an uninvited connection.
5. **Mac Menu Bar & Permissions Onboarding (`MacHost`)**:
   - `HostSettings`, shared by the compact menu bar popover and the main window's inspector, in groups split by dividers: status dot + connected client name + live FPS/Mbps + Hosting toggle, with Disconnect; missing permissions only (`Screen`, `Control`, or Relaunch), in orange with their button — granted ones are not listed; pairing code with the address under it and one Copy for both (`PairingInvite`: through Universal Clipboard, the phone's Add Mac takes the address out of the paste, its code card's Paste the code) + Devices; `Voice Key` once the microphone is installed (press the voice app's shortcut to set it, plus its trigger), else `Voice Input` Install; Tailscale (+ its status and Auto-Detect while on); Keep Awake, Open at Login. Switches sit at the trailing edge. `UpdateButton` has a corner of its own (the inspector's bottom trailing corner; the popover's footer between Open Neosei and Quit): the running version, which checks when clicked, turning into a green Update once there is one.
   - **Onboarding Checklist Window**: Auto-opens on launch ONLY when Screen Recording or Accessibility is missing. Compact Liquid Glass checklist with clickable `Allow` buttons (calling system API + opening exact `x-apple.systempreferences` Privacy pane), live 1s polling that animates rows to green checkmarks, a `Relaunch` button if Screen Recording was just granted, and auto-dismiss when all granted. Zero filler paragraphs.

## Hardware Test Rig
- **Host test machine**: `macmini` (`ssh://macmini`, Apple M6, macOS 27.0, Tailscale Direct `100.75.204.89`).
- **Dev & macOS Client**: local MacBook (`jiawei-macbook`, macOS 26.6.2, Xcode 27.2, Tailscale `100.91.2.97`).
- **iOS Client**: paired physical iPhone (`00008150-001E611C1439401C`).

## Release Checklist
- **App Store Connect API credentials** (never commit or store plaintext JSON):
  - **macOS Keychain (for local CLI / agent releases)**: Issuer ID is stored in Keychain under service `neosei-asc-issuer-id`, account `54HDGYKH29` (`security find-generic-password -s neosei-asc-issuer-id -a 54HDGYKH29 -w`), paired with `~/.appstoreconnect/private_keys/AuthKey_54HDGYKH29.p8`.
  - **Cloudflare Secrets Store** (`default_secrets_store`, store ID `16d51b403f21414c849e295dd7b5c686`, write-only from CLI / readable by bound Workers): `neosei_asc_issuer_id`, `neosei_asc_key_id`, `neosei_asc_private_key_p8_b64` (base64-encoded `.p8`).
- **TestFlight → always update external `Beta` group**: Every time a new iOS/iPadOS build is uploaded (`make testflight`) and finishes processing (`VALID`), **always** update its `en-US` "What to Test" (`betaBuildLocalizations`), add the build to the external **`Beta`** TestFlight group (not just internal `Team`), and submit it to Beta App Review (`betaAppReviewSubmissions`) so public-link testers stay on the latest build.
- **macOS release**: Run `make release-macos VERSION=x.y.z` (Developer ID sign + Apple notarize + staple + upload `Neosei.dmg` & `SHA256SUMS.txt` to GitHub Release `v<VERSION>`), update release notes, and install the notarized DMG on both the local MacBook and `macmini`.
- **iOS App Store release**: Attach the latest verified build to the target `appStoreVersion`, update `en-US` `whatsNew`, and submit for review (`releaseType: AFTER_APPROVAL`).
