#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/local/go/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
OUT_DIR="$ROOT_DIR/Vendor/NeoseiTailscale.xcframework"
BUILD_DIR="$SCRIPT_DIR/.out"

IF_NEEDED=0
for arg in "$@"; do
  case "$arg" in
    --if-needed) IF_NEEDED=1 ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done

is_up_to_date() {
  local marker="$OUT_DIR/Info.plist"
  [[ -f "$marker" ]] || return 1
  [[ -f "$OUT_DIR/macos-arm64/libneosei_tsnet.a" ]] || return 1
  [[ -f "$OUT_DIR/ios-arm64/libneosei_tsnet.a" ]] || return 1
  [[ -f "$OUT_DIR/ios-arm64-simulator/libneosei_tsnet.a" ]] || return 1
  [[ -f "$OUT_DIR/macos-arm64/Headers/CNeoseiTailscale/module.modulemap" ]] || return 1

  local src
  for src in "$SCRIPT_DIR"/*.go "$SCRIPT_DIR"/go.mod "$SCRIPT_DIR"/go.sum "$SCRIPT_DIR"/build_xcframework.sh; do
    if [[ -f "$src" && "$src" -nt "$marker" ]]; then
      return 1
    fi
  done
  return 0
}

if [[ "$IF_NEEDED" -eq 1 ]] && is_up_to_date; then
  echo "NeoseiTailscale.xcframework is up to date — skipping rebuild."
  exit 0
fi

if ! command -v go >/dev/null 2>&1; then
  echo "error: Go is required to build NeoseiTailscale.xcframework. Install with: brew install go" >&2
  exit 1
fi

rm -rf "$BUILD_DIR" "$OUT_DIR"
mkdir -p "$BUILD_DIR/macos/include" "$BUILD_DIR/ios/include" "$BUILD_DIR/ios-sim/include"

cd "$SCRIPT_DIR"
if [[ ! -f go.sum ]]; then
  go mod tidy
fi

TS_OMIT_TAGS="ts_omit_aws,ts_omit_bird,ts_omit_tap,ts_omit_kube,ts_omit_ssh,ts_omit_webclient,ts_omit_taildrop,ts_omit_drive,ts_omit_capture,ts_omit_debug,ts_omit_serve"

echo "=== Building macOS arm64 static library ==="
MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path)"
CGO_ENABLED=1 \
GOOS=darwin \
GOARCH=arm64 \
CC="$(xcrun --sdk macosx --find clang)" \
CGO_CFLAGS="-isysroot $MACOS_SDK -mmacosx-version-min=15.0" \
CGO_LDFLAGS="-isysroot $MACOS_SDK -mmacosx-version-min=15.0" \
go build -tags "$TS_OMIT_TAGS" \
  -trimpath -ldflags="-s -w" \
  -buildmode=c-archive \
  -o "$BUILD_DIR/macos/libneosei_tsnet.a" .

# Its own folder: a second binary library's top-level module.modulemap would collide with this one.
mkdir -p "$BUILD_DIR/macos/include/CNeoseiTailscale"
mv "$BUILD_DIR/macos/libneosei_tsnet.h" "$BUILD_DIR/macos/include/CNeoseiTailscale/neosei_tsnet.h"
cat > "$BUILD_DIR/macos/include/CNeoseiTailscale/module.modulemap" <<'EOF'
module CNeoseiTailscale {
    header "neosei_tsnet.h"
    export *
}
EOF

echo "=== Building iOS arm64 static library ==="
IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CGO_ENABLED=1 \
GOOS=ios \
GOARCH=arm64 \
CC="$(xcrun --sdk iphoneos --find clang)" \
CGO_CFLAGS="-isysroot $IOS_SDK -miphoneos-version-min=18.0 -fembed-bitcode=off" \
CGO_LDFLAGS="-isysroot $IOS_SDK -miphoneos-version-min=18.0" \
go build -tags "$TS_OMIT_TAGS" \
  -trimpath -ldflags="-s -w" \
  -buildmode=c-archive \
  -o "$BUILD_DIR/ios/libneosei_tsnet.a" .

# Its own folder: a second binary library's top-level module.modulemap would collide with this one.
mkdir -p "$BUILD_DIR/ios/include/CNeoseiTailscale"
mv "$BUILD_DIR/ios/libneosei_tsnet.h" "$BUILD_DIR/ios/include/CNeoseiTailscale/neosei_tsnet.h"
cat > "$BUILD_DIR/ios/include/CNeoseiTailscale/module.modulemap" <<'EOF'
module CNeoseiTailscale {
    header "neosei_tsnet.h"
    export *
}
EOF

echo "=== Building iOS Simulator arm64 static library ==="
IOS_SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
CGO_ENABLED=1 \
GOOS=ios \
GOARCH=arm64 \
CC="$(xcrun --sdk iphonesimulator --find clang)" \
CGO_CFLAGS="-isysroot $IOS_SIM_SDK -mios-simulator-version-min=18.0 -target arm64-apple-ios18.0-simulator" \
CGO_LDFLAGS="-isysroot $IOS_SIM_SDK -mios-simulator-version-min=18.0 -target arm64-apple-ios18.0-simulator" \
go build -tags "$TS_OMIT_TAGS" \
  -trimpath -ldflags="-s -w" \
  -buildmode=c-archive \
  -o "$BUILD_DIR/ios-sim/libneosei_tsnet.a" .

# Its own folder: a second binary library's top-level module.modulemap would collide with this one.
mkdir -p "$BUILD_DIR/ios-sim/include/CNeoseiTailscale"
mv "$BUILD_DIR/ios-sim/libneosei_tsnet.h" "$BUILD_DIR/ios-sim/include/CNeoseiTailscale/neosei_tsnet.h"
cat > "$BUILD_DIR/ios-sim/include/CNeoseiTailscale/module.modulemap" <<'EOF'
module CNeoseiTailscale {
    header "neosei_tsnet.h"
    export *
}
EOF

echo "=== Creating NeoseiTailscale.xcframework ==="
xcodebuild -create-xcframework \
  -library "$BUILD_DIR/macos/libneosei_tsnet.a" -headers "$BUILD_DIR/macos/include" \
  -library "$BUILD_DIR/ios/libneosei_tsnet.a" -headers "$BUILD_DIR/ios/include" \
  -library "$BUILD_DIR/ios-sim/libneosei_tsnet.a" -headers "$BUILD_DIR/ios-sim/include" \
  -output "$OUT_DIR"

ls -lh "$BUILD_DIR/macos/libneosei_tsnet.a" "$BUILD_DIR/ios/libneosei_tsnet.a" "$BUILD_DIR/ios-sim/libneosei_tsnet.a"
echo "=== DONE: $OUT_DIR ==="
