# Neosei

Native Apple-ecosystem remote desktop (`CGVirtualDisplay` + `ScreenCaptureKit` + `VideoToolbox` + embedded `libtailscale` + Liquid Glass UI).

## Requirements

- macOS 26+ (Apple Silicon), Xcode 26+
- `brew install go xcodegen`

## Quick Start

```bash
git clone https://github.com/JerryChaox/neosei.git
cd neosei

# Build embedded Tailscale XCFramework (if needed), generate Neosei.xcodeproj, and open in Xcode:
make open
```

### CLI Build Targets

```bash
make macos                              # Build macOS Release app
make dmg                                # Package dist/Neosei.dmg
make install-macos                      # Build & install to /Applications/Neosei.app
make ios TEAM_ID=YOUR_TEAM BUNDLE_ID=com.yourname.neosei   # Build iOS Release app
make test                               # Run Swift tests
```

> `Vendor/NeoseiTailscale.xcframework` is built automatically on first build and whenever `Vendor/neosei-tsnet/` changes (both via `make` and Xcode's pre-build script).
