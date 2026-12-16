# Neosei

Native Apple-ecosystem remote desktop (`CGVirtualDisplay` + `ScreenCaptureKit` + `VideoToolbox` + embedded `libtailscale` + Liquid Glass UI).

## Download

- **macOS (Apple Silicon, macOS 26+)**: [Download Latest Neosei.dmg](https://github.com/JerryChaox/neosei/releases/latest/download/Neosei.dmg) *(Signed & Apple Notarized — drag to Applications and open)*
- **All Releases**: [GitHub Releases](https://github.com/JerryChaox/neosei/releases)
- **iOS / iPadOS 26+**: [App Store](https://apps.apple.com/app/neosei/id6846370761)

## Build from Source

### Requirements

- macOS 26+ (Apple Silicon), Xcode 26+
- `brew install go xcodegen`

### Quick Start

```bash
git clone https://github.com/JerryChaox/neosei.git
cd neosei

# Build embedded Tailscale XCFramework (if needed), generate Neosei.xcodeproj, and open in Xcode:
make open
```

### CLI Build & Release Targets

```bash
make macos                                                  # Build macOS Release app
make dmg                                                    # Package dist/Neosei.dmg
make notarize-dmg                                           # Developer ID sign + Apple Notarize + staple dist/Neosei.dmg
make release-macos VERSION=1.0.0                            # Notarize DMG & publish GitHub Release
make testflight BUILD_NUMBER=2                              # Archive & upload iOS build to TestFlight
make install-macos                                          # Build & install to /Applications/Neosei.app
make ios TEAM_ID=YOUR_TEAM BUNDLE_ID=com.yourname.neosei    # Build iOS Release app
make test                                                   # Run Swift tests
```

> `Vendor/NeoseiTailscale.xcframework` is built automatically on first build and whenever `Vendor/neosei-tsnet/` changes (both via `make` and Xcode's pre-build script).
