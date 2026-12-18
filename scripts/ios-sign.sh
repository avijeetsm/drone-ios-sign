#!/bin/bash
# Sign and export an iOS app from a .p12 + provisioning profile (manual signing).
# Everything is installed into a throwaway keychain that is removed on exit.
# Inputs arrive as env vars (the Go wrapper validates them and maps PLUGIN_* names).
set -euo pipefail
set +x

W="$(mktemp -d)"
KC="$W/ci.keychain-db"
KC_PASS="$(uuidgen)"
# Xcode 16+ reads UserData/Provisioning Profiles, Xcode 15 and older read MobileDevice/Provisioning Profiles.
PROFILE_DIRS=("$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" "$HOME/Library/MobileDevice/Provisioning Profiles")
PROFILE_DESTS=()
ORIG_LIST="$(security list-keychains -d user | tr -d '"' | sed 's/^ *//')"
cleanup() {
  set +e
  # shellcheck disable=SC2086
  security list-keychains -d user -s $ORIG_LIST
  security delete-keychain "$KC" 2>/dev/null
  for f in "${PROFILE_DESTS[@]+"${PROFILE_DESTS[@]}"}"; do rm -f "$f"; done
  rm -rf "$W"
}
trap cleanup EXIT

case "${DIST_TYPE:-app-store}" in
  development) EXPORT_METHOD=development ;;
  ad-hoc)      EXPORT_METHOD=release-testing ;;
  app-store)   EXPORT_METHOD=app-store-connect ;;
  *) echo "DIST_TYPE must be development|ad-hoc|app-store"; exit 2 ;;
esac
OUTPUT_DIR="${OUTPUT_DIR:-$PWD/ios-sign-out}"

echo "== xcodebuild"; xcodebuild -version

echo "== 1. decode secrets"
printf '%s' "$P12_BASE64"     | base64 --decode > "$W/cert.p12"
printf '%s' "$PROFILE_BASE64" | base64 --decode > "$W/profile.mobileprovision"
echo "p12: $(wc -c < "$W/cert.p12" | tr -d ' ') bytes, profile: $(wc -c < "$W/profile.mobileprovision" | tr -d ' ') bytes"

echo "== 2. temporary keychain (only keychain in the search list)"
security create-keychain -p "$KC_PASS" "$KC"
security set-keychain-settings -lut 3600 "$KC"
security unlock-keychain -p "$KC_PASS" "$KC"
security list-keychains -d user -s "$KC"

echo "== 3. import .p12"
security import "$W/cert.p12" -k "$KC" -P "$P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security
security set-key-partition-list -S apple-tool:,apple: -s -k "$KC_PASS" "$KC" >/dev/null
SHA="$(security find-identity -v -p codesigning "$KC" | awk '/^ *1\)/{print $2}')"
[ -n "$SHA" ] || { echo "NO VALID IDENTITY in the .p12 (certificate chain missing or expired?)"; exit 1; }
echo "using identity: $SHA"

echo "== 4. profile checks"
PLIST="$W/profile.plist"
security cms -D -i "$W/profile.mobileprovision" > "$PLIST"
P_UUID="$(plutil -extract UUID raw "$PLIST")"
P_NAME="$(plutil -extract Name raw "$PLIST")"
P_TEAM="$(plutil -extract TeamIdentifier.0 raw "$PLIST")"
P_APP="$(plutil -extract Entitlements.application-identifier raw "$PLIST")"
echo "profile: $P_NAME / team $P_TEAM / app $P_APP"
[ "$P_TEAM" = "$TEAM_ID" ] || { echo "profile team $P_TEAM != $TEAM_ID"; exit 1; }
[ "$P_APP" = "$TEAM_ID.$BUNDLE_ID" ] || { echo "profile app id $P_APP != $TEAM_ID.$BUNDLE_ID"; exit 1; }
MATCH=no
N="$(plutil -extract DeveloperCertificates raw "$PLIST")"
for i in $(seq 0 $((N-1))); do
  FP="$(plutil -extract DeveloperCertificates.$i raw -o - "$PLIST" | base64 --decode | openssl x509 -inform der -noout -fingerprint -sha1 | sed 's/.*=//; s/://g' | tr 'a-f' 'A-F')"
  [ "$FP" = "$SHA" ] && MATCH=yes
done
[ "$MATCH" = yes ] || { echo "the .p12 certificate is not one of the profile's certificates"; exit 1; }
for d in "${PROFILE_DIRS[@]}"; do
  mkdir -p "$d"
  dest="$d/$P_UUID.mobileprovision"
  [ -f "$dest" ] || { cp "$W/profile.mobileprovision" "$dest"; PROFILE_DESTS+=("$dest"); }  # only remove what we added
done

echo "== 5. archive"
[ -d "$PROJECT_DIR" ] || { echo "project folder '$PROJECT_DIR' not found (add a clone step before this one)"; exit 1; }
( cd "$PROJECT_DIR"
  if [ -f project.yml ] && ! ls -d ./*.xcodeproj >/dev/null 2>&1; then
    command -v xcodegen >/dev/null || brew install xcodegen
    xcodegen
  fi
  xcodebuild archive -scheme "$SCHEME" -destination 'generic/platform=iOS' \
    -archivePath "$W/App.xcarchive" \
    CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="$TEAM_ID" \
    CODE_SIGN_IDENTITY="$SHA" PROVISIONING_PROFILE_SPECIFIER="$P_NAME" \
    OTHER_CODE_SIGN_FLAGS="--keychain $KC" -quiet )

echo "== 6. export"
cat > "$W/ExportOptions.plist" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>$EXPORT_METHOD</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>$SHA</string>
  <key>provisioningProfiles</key><dict><key>$BUNDLE_ID</key><string>$P_NAME</string></dict>
</dict></plist>
PLISTEOF
xcodebuild -exportArchive -archivePath "$W/App.xcarchive" \
  -exportOptionsPlist "$W/ExportOptions.plist" -exportPath "$W/export" -quiet

echo "== 7. verify"
IPA="$(ls "$W"/export/*.ipa)"
mkdir -p "$W/v"; unzip -q "$IPA" -d "$W/v"
codesign --verify --strict --verbose=2 "$W"/v/Payload/*.app
codesign -dvv "$W"/v/Payload/*.app 2>&1 | grep -E "Identifier=|Authority=Apple Dist|TeamIdentifier=" || true

mkdir -p "$OUTPUT_DIR"
cp "$IPA" "$OUTPUT_DIR/"
echo "OK: signed ipa at $OUTPUT_DIR/$(basename "$IPA")"
