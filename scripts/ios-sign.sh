#!/bin/bash
# Sign and export an iOS app from a .p12 + provisioning profile (manual signing).
# Everything is installed into a throwaway keychain that is removed on exit.
# Inputs arrive as env vars (the Go wrapper validates them and maps PLUGIN_* names).
set -Eeuo pipefail
set +x

# ---- output helpers -------------------------------------------------------
if [ -z "${NO_COLOR:-}" ]; then
  C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'; C_CYN=$'\033[1;36m'
  C_DIM=$'\033[2m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_CYN=""; C_DIM=""; C_BLD=""; C_OFF=""
fi
STEP="starting"; STEP_START=$SECONDS; STEP_NO=0; TOTAL_STEPS=7
step() {
  STEP_NO=$((STEP_NO + 1)); STEP="$1"; STEP_START=$SECONDS
  printf '%s[%d/%d]%s %s%s%s\n' "$C_CYN" "$STEP_NO" "$TOTAL_STEPS" "$C_OFF" "$C_BLD" "$STEP" "$C_OFF"
}
ok()   { printf '      %s✓%s %s\n' "$C_GRN" "$C_OFF" "$*"; }
warn() { printf '      %s!%s %s%s%s\n' "$C_YEL" "$C_OFF" "$C_YEL" "$*" "$C_OFF"; }
die()  { printf '\n%s✗ %s%s\n' "$C_RED" "$*" "$C_OFF" >&2; exit 1; }
on_error() {
  rc=$?
  printf '\n%s✗ Failed during step %d/%d: %s (exit %d)%s\n' "$C_RED" "$STEP_NO" "$TOTAL_STEPS" "$STEP" "$rc" "$C_OFF" >&2
}
# Run an xcodebuild command, hiding the harmless Xcode framework-duplication noise.
xcb() {
  "$@" 2>&1 | { grep -v -E 'objc\[[0-9]+\]: Class _TtC12DVTDownloads|IDEDistributionLogging|^Exported .* to: |^$' || true; }
  return "${PIPESTATUS[0]}"
}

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
trap on_error ERR

case "${DIST_TYPE:-app-store}" in
  development) EXPORT_METHOD=development ;;
  ad-hoc)      EXPORT_METHOD=ad-hoc ;;
  app-store)   EXPORT_METHOD=app-store ;;
  *) die "DIST_TYPE must be development, ad-hoc or app-store (got '${DIST_TYPE}')" ;;
esac
OUTPUT_DIR="${OUTPUT_DIR:-$PWD/ios-sign-out}"
XCODE_VERSION="$(xcodebuild -version 2>/dev/null || true)"; XCODE_VERSION="${XCODE_VERSION%%$'\n'*}"  # no pipe to head: SIGPIPE under pipefail on newer Xcode
printf '%siOS signing%s  %s · %s · %s · team %s\n' "$C_BLD" "$C_OFF" "$BUNDLE_ID" "$SCHEME" "$EXPORT_METHOD" "$TEAM_ID"
printf '%s%s%s\n\n' "$C_DIM" "$XCODE_VERSION" "$C_OFF"

# ---- 1. signing material --------------------------------------------------
step "Decode signing material"
printf '%s' "$P12_BASE64"     | base64 --decode > "$W/cert.p12"          || die "P12_BASE64 is not valid base64"
printf '%s' "$PROFILE_BASE64" | base64 --decode > "$W/profile.mobileprovision" || die "PROFILE_BASE64 is not valid base64"
[ -s "$W/cert.p12" ] && [ -s "$W/profile.mobileprovision" ] || die "decoded certificate or profile is empty"
ok "certificate and provisioning profile decoded"

# ---- 2. keychain ----------------------------------------------------------
step "Create temporary keychain"
security create-keychain -p "$KC_PASS" "$KC"
security set-keychain-settings -lut 3600 "$KC"
security unlock-keychain -p "$KC_PASS" "$KC"
security list-keychains -d user -s "$KC"
ok "isolated keychain is the only one in the search list (removed on exit)"

# ---- 3. import certificate ------------------------------------------------
step "Import certificate"
security import "$W/cert.p12" -k "$KC" -P "$P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security >/dev/null 2>&1 \
  || die "could not import the .p12 (wrong P12_PASSWORD or corrupt file)"
security set-key-partition-list -S apple-tool:,apple: -s -k "$KC_PASS" "$KC" >/dev/null
IDENTITY_LINE="$(security find-identity -v -p codesigning "$KC" | awk '/^ *1\)/' )"
[ -n "$IDENTITY_LINE" ] || die "no valid code-signing identity in the .p12 (expired, or the Apple WWDR chain is missing)"
SHA="$(echo "$IDENTITY_LINE" | awk '{print $2}')"
IDENTITY_NAME="$(echo "$IDENTITY_LINE" | sed 's/.*"\(.*\)"/\1/')"
ok "identity: $IDENTITY_NAME"

# ---- 4. profile -----------------------------------------------------------
step "Validate provisioning profile"
PLIST="$W/profile.plist"
security cms -D -i "$W/profile.mobileprovision" > "$PLIST" 2>/dev/null || die "PROFILE_BASE64 is not a valid provisioning profile"
P_UUID="$(plutil -extract UUID raw "$PLIST")"
P_NAME="$(plutil -extract Name raw "$PLIST")"
P_TEAM="$(plutil -extract TeamIdentifier.0 raw "$PLIST")"
P_APP="$(plutil -extract Entitlements.application-identifier raw "$PLIST")"
P_EXPIRY="$(plutil -extract ExpirationDate raw "$PLIST" | cut -c1-10)"
[ "$P_TEAM" = "$TEAM_ID" ] || die "profile belongs to team $P_TEAM but TEAM_ID is $TEAM_ID"
[ "$P_APP" = "$TEAM_ID.$BUNDLE_ID" ] || die "profile is for '$P_APP' but BUNDLE_ID is '$BUNDLE_ID' (expected $TEAM_ID.$BUNDLE_ID)"
MATCH=no
N="$(plutil -extract DeveloperCertificates raw "$PLIST")"
for i in $(seq 0 $((N-1))); do
  plutil -extract "DeveloperCertificates.$i" raw -o - "$PLIST" | base64 --decode > "$W/cand.der"
  FP="$(openssl x509 -inform der -noout -fingerprint -sha1 -in "$W/cand.der" | sed 's/.*=//; s/://g' | tr 'a-f' 'A-F')"
  if [ "$FP" = "$SHA" ]; then MATCH=yes; cp "$W/cand.der" "$W/signer.der"; fi
done
[ "$MATCH" = yes ] || die "the .p12 certificate is not one of the certificates in profile '$P_NAME'"
ok "profile '$P_NAME' matches team, bundle id and certificate"
CERT_END="$(openssl x509 -inform der -noout -enddate -in "$W/signer.der" | sed 's/notAfter=//')"
if ! openssl x509 -inform der -noout -checkend 2592000 -in "$W/signer.der" >/dev/null; then warn "certificate expires within 30 days ($CERT_END)"; fi
if [ "$(date -j -f %Y-%m-%d "$P_EXPIRY" +%s 2>/dev/null || echo 9999999999)" -lt "$(( $(date +%s) + 2592000 ))" ]; then warn "profile expires within 30 days ($P_EXPIRY)"; fi
for d in "${PROFILE_DIRS[@]}"; do
  mkdir -p "$d"
  dest="$d/$P_UUID.mobileprovision"
  [ -f "$dest" ] || { cp "$W/profile.mobileprovision" "$dest"; PROFILE_DESTS+=("$dest"); }  # only remove what we added
done

# ---- 5. archive -----------------------------------------------------------
if [ -n "${ARCHIVE_PATH:-}" ]; then
  step "Use prebuilt archive"
  [ -d "$ARCHIVE_PATH" ] || die "ARCHIVE_PATH '$ARCHIVE_PATH' not found (run the build step before this one)"
  ARCHIVE="$ARCHIVE_PATH"
  ok "re-signing $(basename "$ARCHIVE") from the build step"
else
  step "Archive"
  [ -d "$PROJECT_DIR" ] || die "project folder '$PROJECT_DIR' not found (add a clone step before this one)"
  ARCHIVE="$W/App.xcarchive"
  ( cd "$PROJECT_DIR"
    if [ -f project.yml ] && ! ls -d ./*.xcodeproj >/dev/null 2>&1; then
      if ! command -v xcodegen >/dev/null; then
        ok "installing xcodegen"
        HOMEBREW_NO_AUTO_UPDATE=1 brew install xcodegen >/dev/null 2>&1 || die "brew install xcodegen failed"
      fi
      xcodegen >/dev/null && ok "generated Xcode project from project.yml"
    fi
    xcb xcodebuild archive -scheme "$SCHEME" -destination 'generic/platform=iOS' \
      -archivePath "$ARCHIVE" \
      CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="$TEAM_ID" \
      CODE_SIGN_IDENTITY="$SHA" PROVISIONING_PROFILE_SPECIFIER="$P_NAME" \
      OTHER_CODE_SIGN_FLAGS="--keychain $KC" -quiet )
  ok "archived scheme $SCHEME ($((SECONDS - STEP_START))s)"
fi

# ---- 6. export ------------------------------------------------------------
step "Export .ipa ($EXPORT_METHOD)"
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
xcb xcodebuild -exportArchive -archivePath "$ARCHIVE" \
  -exportOptionsPlist "$W/ExportOptions.plist" -exportPath "$W/export" -quiet
IPA="$(ls "$W"/export/*.ipa 2>/dev/null | head -1)"
[ -n "$IPA" ] || die "export produced no .ipa"
ok "exported $(basename "$IPA")"

# ---- 7. verify ------------------------------------------------------------
step "Verify signature"
mkdir -p "$W/v"; unzip -q "$IPA" -d "$W/v"
APP="$(ls -d "$W"/v/Payload/*.app | head -1)"
codesign --verify --strict "$APP" 2>/dev/null || die "codesign verification failed for $(basename "$APP")"
ok "codesign: valid, satisfies its Designated Requirement"
APP_NAME="$(plutil -extract CFBundleDisplayName raw "$APP/Info.plist" 2>/dev/null || plutil -extract CFBundleName raw "$APP/Info.plist")"
APP_VER="$(plutil -extract CFBundleShortVersionString raw "$APP/Info.plist" 2>/dev/null || echo '?')"
APP_BUILD="$(plutil -extract CFBundleVersion raw "$APP/Info.plist" 2>/dev/null || echo '?')"
SIGNED_BUNDLE="$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Identifier=//p')"
SIGNED_AUTH="$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
SIGNED_TEAM="$(codesign -dvv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
ENT="$W/entitlements.plist"; codesign -d --entitlements :- "$APP" > "$ENT" 2>/dev/null || true
ent_get() { local v; v="$({ plutil -p "$ENT" 2>/dev/null || true; } | sed -n "s/^ *\"$1\" => //p" | tr -d '"' | head -1)"; printf '%s' "${v:-$2}"; }
GTA="$(ent_get get-task-allow n/a)"; case "$GTA" in 1) GTA=true;; 0) GTA=false;; esac
APS="$(ent_get aps-environment none)"
[ "$SIGNED_BUNDLE" = "$BUNDLE_ID" ] || die "signed bundle id '$SIGNED_BUNDLE' != '$BUNDLE_ID'"
[ "$SIGNED_TEAM" = "$TEAM_ID" ] || die "signed team '$SIGNED_TEAM' != '$TEAM_ID'"
mkdir -p "$OUTPUT_DIR"; cp "$IPA" "$OUTPUT_DIR/"
OUT_IPA="$OUTPUT_DIR/$(basename "$IPA")"
IPA_SIZE="$(du -h "$OUT_IPA" | awk '{print $1}')"
IPA_SHA="$(shasum -a 256 "$OUT_IPA" | awk '{print $1}')"
[ "$GTA" = "true" ] && [ "$EXPORT_METHOD" = app-store ] && warn "get-task-allow is true in an app-store build"

# ---- summary --------------------------------------------------------------
# Build the summary in one buffer and write it once, then print it line by line with a short pause: the Harness log viewer reorders lines that share a millisecond.
SUMMARY=""
row() { SUMMARY+="$(printf '  %s%-13s%s %s%s%s' "$C_CYN" "$1" "$C_OFF" "$C_BLD" "$2" "$C_OFF")"$'\n'; }
W=60; TITLE=" SIGNED ARTIFACT "; L=$(( (W - ${#TITLE}) / 2 )); R=$(( W - ${#TITLE} - L ))
rule() { local n=$1 out=""; while [ "$n" -gt 0 ]; do out+="━"; n=$((n-1)); done; printf '%s' "$out"; }
SUMMARY="$(printf '\n%s%s%s%s%s' "$C_GRN" "$(rule $L)" "$TITLE" "$(rule $R)" "$C_OFF")"$'\n'
row "App"          "$APP_NAME $APP_VER ($APP_BUILD)"
row "Bundle ID"    "$SIGNED_BUNDLE"
row "Team"         "$SIGNED_TEAM"
row "Distribution" "$EXPORT_METHOD"
row "Certificate"  "$SIGNED_AUTH"
row "  expires"    "$CERT_END"
row "Profile"      "$P_NAME ($P_UUID)"
row "  expires"    "$P_EXPIRY"
row "Entitlements" "get-task-allow=$GTA, aps-environment=$APS"
row "Toolchain"    "$XCODE_VERSION"
row "IPA"          "$OUT_IPA ($IPA_SIZE)"
row "SHA-256"      "$IPA_SHA"
SUMMARY+="$(printf '%s%s%s' "$C_GRN" "$(rule $W)" "$C_OFF")"
while IFS= read -r line; do printf '%s\n' "$line"; sleep 0.03; done <<< "$SUMMARY"
printf '%s✓ Signed in %ds%s\n' "$C_GRN" "$SECONDS" "$C_OFF"
