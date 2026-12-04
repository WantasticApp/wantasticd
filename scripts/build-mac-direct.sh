#!/bin/sh
# Builds, checks, notarizes and packages the direct (Developer ID) Wantastic
# app for one release tag (docs/macos-native-migration.md 4.1):
#
#   sh scripts/build-mac-direct.sh v1.0.105 [build]
#
# build is 99 for a release (default) and 1-98 for test builds of the coming
# version (4.2). Run by release.yml's build-mac-direct job, which installs the
# Developer ID identity and the two Developer ID profiles first. Needs:
#   MACOS_APP_IDENTITY       Developer ID Application identity (keychain)
#   NOTARY_KEY_PATH, NOTARY_KEY_ID, NOTARY_ISSUER   notarytool API key
#   SPARKLE_PUBLIC_ED_KEY    SUPublicEDKey (not secret)
#   SPARKLE_ED_PRIVATE_KEY   only for the appcast item (stdin of macfeed)
# Writes dist-mac/: Wantastic-macos-<version>.zip (the stapled app, for
# Sparkle and the migrating daemons), Wantastic.dmg (the website) and
# appcast-item.xml.
set -eu

TAG="${1:?usage: build-mac-direct.sh vX.Y.Z [build]}"
B="${2:-99}"
SHORT="${TAG#v}"
SHORT="${SHORT%%+*}"
: "${MACOS_APP_IDENTITY:?}" "${NOTARY_KEY_PATH:?}" "${NOTARY_KEY_ID:?}" "${NOTARY_ISSUER:?}" "${SPARKLE_PUBLIC_ED_KEY:?}"

BUILD=$(go run ./tools/macfeed bundle-version --tag "$TAG" --build "$B")
WORK="build/mac-direct"
OUT="dist-mac"
rm -rf "$WORK" "$OUT"
mkdir -p "$WORK" "$OUT"

make apple-core
# The direct flavour's own project (only it resolves Sparkle), with the
# pinned resolution: -disableAutomaticPackageResolution builds exactly the
# Sparkle revision in apple/Direct/Package.resolved or fails.
(cd apple && xcodegen generate --spec project-direct.yml)
SWIFTPM_DIR=apple/WantasticDirect.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
mkdir -p "$SWIFTPM_DIR"
cp apple/Direct/Package.resolved "$SWIFTPM_DIR/Package.resolved"

xcodebuild archive -project apple/WantasticDirect.xcodeproj -scheme WantasticDirect -configuration Release \
  -disableAutomaticPackageResolution \
  -archivePath "$WORK/Wantastic.xcarchive" -destination 'generic/platform=macOS' \
  MARKETING_VERSION="$SHORT" CURRENT_PROJECT_VERSION="$BUILD" SPARKLE_PUBLIC_ED_KEY="$SPARKLE_PUBLIC_ED_KEY"

cat > "$WORK/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>manual</string>
  <key>teamID</key><string>7R6PNABZ7H</string>
  <key>signingCertificate</key><string>Developer ID Application</string>
  <key>provisioningProfiles</key><dict>
    <key>app.wantastic.mac.direct</key><string>Wantastic Direct Developer ID</string>
    <key>app.wantastic.mac.direct.tunnel</key><string>Wantastic Direct Tunnel Developer ID</string>
  </dict>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$WORK/Wantastic.xcarchive" -exportPath "$WORK/export" \
  -exportOptionsPlist "$WORK/ExportOptions.plist"

APP="$WORK/export/Wantastic.app"
SYSEX="$APP/Contents/Library/SystemExtensions/app.wantastic.mac.direct.tunnel.systemextension"
fail() { echo "::error::$*"; exit 1; }

# Checks (4.1 step 4): any miss fails the release of the Mac app only.
[ -d "$SYSEX" ] || fail "no system extension in Contents/Library/SystemExtensions"
codesign -d --entitlements - --xml "$APP" 2>/dev/null | grep -q 'packet-tunnel-provider-systemextension' || fail "app lacks packet-tunnel-provider-systemextension"
codesign -d --entitlements - --xml "$APP" 2>/dev/null | grep -q 'com.apple.developer.system-extension.install' || fail "app lacks system-extension.install"
codesign -d --entitlements - --xml "$SYSEX" 2>/dev/null | grep -q 'packet-tunnel-provider-systemextension' || fail "sysex lacks packet-tunnel-provider-systemextension"
codesign --verify --deep --strict "$APP" || fail "codesign --verify failed"
for id in app.wantastic.mac.direct:"$APP" app.wantastic.mac.direct.tunnel:"$SYSEX"; do
  path="${id#*:}"; ident="${id%%:*}"
  codesign --verify -R "=anchor apple generic and identifier \"$ident\" and certificate leaf[subject.OU] = \"7R6PNABZ7H\" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]" "$path" \
    || fail "$ident is not Developer ID by 7R6PNABZ7H"
done
# The Go core links only system libraries (as build-darwin.sh checks).
SYSEX_BIN="$SYSEX/Contents/MacOS/app.wantastic.mac.direct.tunnel"
if otool -L "$SYSEX_BIN" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/Library/|@rpath/)'; then
  fail "the system extension links non-system libraries"
fi

notarize() {
  xcrun notarytool submit "$1" --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait --timeout 30m
}

# Notarize (step 5): zip, submit, staple the app, then zip again so the
# shipped archive holds the stapled app.
ditto -c -k --keepParent "$APP" "$WORK/notarize.zip"
notarize "$WORK/notarize.zip"
xcrun stapler staple "$APP"
spctl --assess --type execute -vv "$APP" 2>&1 | grep -q 'source=Notarized Developer ID' || fail "spctl: not Notarized Developer ID"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/Wantastic-macos-$SHORT.zip"

# The website DMG (step 6), signed, notarized and stapled.
hdiutil create -volname Wantastic -srcfolder "$APP" -fs APFS -format ULFO -ov "$OUT/Wantastic.dmg"
codesign --force --sign "$MACOS_APP_IDENTITY" --timestamp "$OUT/Wantastic.dmg"
notarize "$OUT/Wantastic.dmg"
xcrun stapler staple "$OUT/Wantastic.dmg"

# The appcast item (step 7). Pre-release tags go to the beta channel.
CHANNEL=""
case "$TAG" in *-*) CHANNEL="beta" ;; esac
[ "$B" = "99" ] || CHANNEL="beta"
go run ./tools/macfeed item --short "$SHORT" --build "$BUILD" --min-os 14.0 \
  --url "https://get.wantastic.app/$TAG/Wantastic-macos-$SHORT.zip" \
  --archive "$OUT/Wantastic-macos-$SHORT.zip" --channel "$CHANNEL" --phased 21600 > "$OUT/appcast-item.xml"
ls -l "$OUT"
