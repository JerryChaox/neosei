CONFIGURATION ?= Release
DERIVED_DATA ?= DerivedData
TEAM_ID ?=
BUNDLE_ID ?=

XCODE_OVERRIDES := $(if $(TEAM_ID),DEVELOPMENT_TEAM=$(TEAM_ID)) $(if $(BUNDLE_ID),PRODUCT_BUNDLE_IDENTIFIER=$(BUNDLE_ID))

.PHONY: help bootstrap tsnet tsnet-force xcodeproj open macos ios dmg install-macos test clean

help:
	@echo "Neosei build targets:"
	@echo "  make open          Build tsnet XCFramework (if needed), generate Xcode project, and open Xcode"
	@echo "  make bootstrap     Build tsnet XCFramework (if needed) and generate Neosei.xcodeproj"
	@echo "  make macos         Build macOS Neosei.app (supports TEAM_ID=... BUNDLE_ID=...)"
	@echo "  make ios           Build iOS Neosei.app   (supports TEAM_ID=... BUNDLE_ID=...)"
	@echo "  make dmg           Build macOS Release app and package dist/Neosei.dmg"
	@echo "  make install-macos Build macOS Release app, install to /Applications, and launch"
	@echo "  make test          Run Swift package tests (auto-builds tsnet if needed)"
	@echo "  make tsnet-force   Force rebuild Vendor/NeoseiTailscale.xcframework"
	@echo "  make clean         Remove DerivedData, dist, and generated Xcode project"

tsnet:
	@./Vendor/neosei-tsnet/build_xcframework.sh --if-needed

tsnet-force:
	@./Vendor/neosei-tsnet/build_xcframework.sh

xcodeproj: tsnet
	@command -v xcodegen >/dev/null 2>&1 || { echo "error: xcodegen not found. Install with: brew install xcodegen" >&2; exit 1; }
	@xcodegen generate

bootstrap: xcodeproj

open: xcodeproj
	@open Neosei.xcodeproj

macos: xcodeproj
	xcodebuild -project Neosei.xcodeproj \
		-scheme Neosei_macOS \
		-configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED_DATA) \
		$(XCODE_OVERRIDES) \
		build

ios: xcodeproj
	xcodebuild -project Neosei.xcodeproj \
		-scheme Neosei_iOS \
		-configuration $(CONFIGURATION) \
		-destination 'generic/platform=iOS' \
		-derivedDataPath $(DERIVED_DATA) \
		$(XCODE_OVERRIDES) \
		build

dmg: macos
	@mkdir -p dist /tmp/neosei-dmg-stage
	@rm -rf /tmp/neosei-dmg-stage/* dist/Neosei.dmg
	@ditto "$(DERIVED_DATA)/Build/Products/$(CONFIGURATION)/Neosei.app" /tmp/neosei-dmg-stage/Neosei.app
	@ln -s /Applications /tmp/neosei-dmg-stage/Applications
	@hdiutil create -volname "Neosei" -srcfolder /tmp/neosei-dmg-stage -ov -format UDZO dist/Neosei.dmg
	@rm -rf /tmp/neosei-dmg-stage
	@ls -lh dist/Neosei.dmg

install-macos: macos
	@pkill -x Neosei 2>/dev/null || true
	@rm -rf /Applications/Neosei.app
	@ditto "$(DERIVED_DATA)/Build/Products/$(CONFIGURATION)/Neosei.app" /Applications/Neosei.app
	@open -a /Applications/Neosei.app

test: tsnet
	swift test

clean:
	rm -rf $(DERIVED_DATA) dist Neosei.xcodeproj
