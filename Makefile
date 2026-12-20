CONFIGURATION ?= Release
DERIVED_DATA ?= DerivedData
TEAM_ID ?=
BUNDLE_ID ?=
DEV_ID_SIGN ?= Developer ID Application: Jiawei Chen (ZYLPX62WWQ)
NOTARY_PROFILE ?= neosei-notary
# Developer ID profile for com.jerrychaox.neosei: the keychain-access-groups entitlement won't launch without it.
DEV_ID_TEAM ?= ZYLPX62WWQ
DEV_ID_PROFILE ?= $(HOME)/Library/Developer/Xcode/UserData/Provisioning Profiles/25aaa225-74cd-4f2e-98d8-bfdb47249c16.provisionprofile
BUILD_NUMBER ?=
VERSION ?= 1.0.0

XCODE_OVERRIDES := $(if $(TEAM_ID),DEVELOPMENT_TEAM=$(TEAM_ID)) $(if $(BUNDLE_ID),PRODUCT_BUNDLE_IDENTIFIER=$(BUNDLE_ID)) $(if $(BUILD_NUMBER),CURRENT_PROJECT_VERSION=$(BUILD_NUMBER))

.PHONY: help bootstrap tsnet tsnet-force xcodeproj open macos ios dmg notarize-dmg release-macos testflight install-macos test clean

help:
	@echo "Neosei build targets:"
	@echo "  make open          Build tsnet XCFramework (if needed), generate Xcode project, and open Xcode"
	@echo "  make bootstrap     Build tsnet XCFramework (if needed) and generate Neosei.xcodeproj"
	@echo "  make macos         Build macOS Neosei.app (supports TEAM_ID=... BUNDLE_ID=...)"
	@echo "  make ios           Build iOS Neosei.app   (supports TEAM_ID=... BUNDLE_ID=...)"
	@echo "  make dmg           Build macOS Release app and package dist/Neosei.dmg"
	@echo "  make notarize-dmg  Build, Developer ID sign, Apple-notarize, and staple dist/Neosei.dmg"
	@echo "  make release-macos Notarize DMG and publish GitHub Release v$(VERSION) (with Neosei.dmg + SHA256SUMS)"
	@echo "  make testflight    Archive iOS Release app and upload to TestFlight (optional BUILD_NUMBER=N)"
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

notarize-dmg: macos
	@mkdir -p dist /tmp/neosei-notarize-stage
	@rm -rf /tmp/neosei-notarize-stage/* dist/Neosei.dmg
	@ditto "$(DERIVED_DATA)/Build/Products/$(CONFIGURATION)/Neosei.app" /tmp/neosei-notarize-stage/Neosei.app
	cp "$(DEV_ID_PROFILE)" /tmp/neosei-notarize-stage/Neosei.app/Contents/embedded.provisionprofile
	codesign --force --deep --options runtime --timestamp --sign "$(DEV_ID_SIGN)" /tmp/neosei-notarize-stage/Neosei.app
	sed 's/$$(AppIdentifierPrefix)/$(DEV_ID_TEAM)./' Resources/Neosei-macOS.entitlements > /tmp/neosei-notarize-stage/entitlements.plist
	/usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $(DEV_ID_TEAM).$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' /tmp/neosei-notarize-stage/Neosei.app/Contents/Info.plist)" \
		-c "Add :com.apple.developer.team-identifier string $(DEV_ID_TEAM)" /tmp/neosei-notarize-stage/entitlements.plist
	codesign --force --options runtime --timestamp --entitlements /tmp/neosei-notarize-stage/entitlements.plist --sign "$(DEV_ID_SIGN)" /tmp/neosei-notarize-stage/Neosei.app
	rm /tmp/neosei-notarize-stage/entitlements.plist
	codesign --verify --deep --strict /tmp/neosei-notarize-stage/Neosei.app
	@ln -s /Applications /tmp/neosei-notarize-stage/Applications
	@hdiutil create -volname "Neosei" -srcfolder /tmp/neosei-notarize-stage -ov -format UDZO dist/Neosei.dmg
	@rm -rf /tmp/neosei-notarize-stage
	codesign --force --timestamp --sign "$(DEV_ID_SIGN)" dist/Neosei.dmg
	xcrun notarytool submit dist/Neosei.dmg --keychain-profile "$(NOTARY_PROFILE)" --wait
	xcrun stapler staple dist/Neosei.dmg
	xcrun stapler validate dist/Neosei.dmg
	@(cd dist && shasum -a 256 Neosei.dmg > SHA256SUMS.txt)
	@ls -lh dist/Neosei.dmg dist/SHA256SUMS.txt

release-macos: notarize-dmg
	@echo "Publishing GitHub Release v$(VERSION)..."
	git tag -f "v$(VERSION)"
	git -c http.proxy= -c https.proxy= push -f origin "v$(VERSION)"
	env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
		gh release create "v$(VERSION)" dist/Neosei.dmg dist/SHA256SUMS.txt \
		--title "Neosei v$(VERSION)" \
		--generate-notes \
		--latest || \
	env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
		gh release upload "v$(VERSION)" dist/Neosei.dmg dist/SHA256SUMS.txt --clobber

testflight: xcodeproj
	@rm -rf dist/Neosei-iOS.xcarchive dist/tf-export
	@mkdir -p dist
	xcodebuild -project Neosei.xcodeproj \
		-scheme Neosei_iOS \
		-configuration Release \
		-destination 'generic/platform=iOS' \
		-derivedDataPath $(DERIVED_DATA) \
		-archivePath dist/Neosei-iOS.xcarchive \
		-allowProvisioningUpdates \
		$(XCODE_OVERRIDES) \
		archive
	@printf '%s\n' \
		'<?xml version="1.0" encoding="UTF-8"?>' \
		'<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
		'<plist version="1.0"><dict>' \
		'<key>method</key><string>app-store-connect</string>' \
		'<key>destination</key><string>upload</string>' \
		'<key>signingStyle</key><string>automatic</string>' \
		'<key>uploadSymbols</key><true/>' \
		'<key>manageAppVersionAndBuildNumber</key><true/>' \
		'</dict></plist>' > dist/ExportOptions-TestFlight.plist
	xcodebuild -exportArchive \
		-archivePath dist/Neosei-iOS.xcarchive \
		-exportOptionsPlist dist/ExportOptions-TestFlight.plist \
		-exportPath dist/tf-export \
		-allowProvisioningUpdates

install-macos: macos
	@pkill -x Neosei 2>/dev/null || true
	@rm -rf /Applications/Neosei.app
	@ditto "$(DERIVED_DATA)/Build/Products/$(CONFIGURATION)/Neosei.app" /Applications/Neosei.app
	@open -a /Applications/Neosei.app

test: tsnet
	swift test

clean:
	rm -rf $(DERIVED_DATA) dist Neosei.xcodeproj
