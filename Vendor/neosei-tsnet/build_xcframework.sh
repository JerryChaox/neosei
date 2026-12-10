#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
OUT_DIR="$ROOT_DIR/Vendor/NeoseiTailscale.xcframework"
BUILD_DIR="$SCRIPT_DIR/.out"

rm -rf "$BUILD_DIR" "$OUT_DIR"
mkdir -p "$BUILD_DIR/macos/include" "$BUILD_DIR/ios/include"

cd "$SCRIPT_DIR"
go mod tidy

echo "=== Building macOS arm64 static library ==="
MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path)"
CGO_ENABLED=1 \
GOOS=darwin \
GOARCH=arm64 \
CC="$(xcrun --sdk macosx --find clang)" \
CGO_CFLAGS="-isysroot $MACOS_SDK -mmacosx-version-min=15.0" \
CGO_LDFLAGS="-isysroot $MACOS_SDK -mmacosx-version-min=15.0" \
go build -tags "ts_omit_aws,ts_omit_bird,ts_omit_tap,ts_omit_kube,ts_omit_ssh,ts_omit_webclient,ts_omit_taildrop,ts_omit_drive,ts_omit_capture,ts_omit_debug,ts_omit_serve" \
  -trimpath -ldflags="-s -w" \
  -buildmode=c-archive \
  -o "$BUILD_DIR/macos/libneosei_tsnet.a" .

mv "$BUILD_DIR/macos/libneosei_tsnet.h" "$BUILD_DIR/macos/include/neosei_tsnet.h"
cat > "$BUILD_DIR/macos/include/module.modulemap" <<'EOF'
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
go build -tags "ts_omit_aws,ts_omit_bird,ts_omit_tap,ts_omit_kube,ts_omit_ssh,ts_omit_webclient,ts_omit_taildrop,ts_omit_drive,ts_omit_capture,ts_omit_debug,ts_omit_serve" \
  -trimpath -ldflags="-s -w" \
  -buildmode=c-archive \
  -o "$BUILD_DIR/ios/libneosei_tsnet.a" .

mv "$BUILD_DIR/ios/libneosei_tsnet.h" "$BUILD_DIR/ios/include/neosei_tsnet.h"
cat > "$BUILD_DIR/ios/include/module.modulemap" <<'EOF'
module CNeoseiTailscale {
    header "neosei_tsnet.h"
    export *
}
EOF

echo "=== Creating NeoseiTailscale.xcframework ==="
xcodebuild -create-xcframework \
  -library "$BUILD_DIR/macos/libneosei_tsnet.a" -headers "$BUILD_DIR/macos/include" \
  -library "$BUILD_DIR/ios/libneosei_tsnet.a" -headers "$BUILD_DIR/ios/include" \
  -output "$OUT_DIR"

ls -lh "$BUILD_DIR/macos/libneosei_tsnet.a" "$BUILD_DIR/ios/libneosei_tsnet.a"
echo "=== DONE: $OUT_DIR ==="
