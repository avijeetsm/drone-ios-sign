#!/bin/bash
# Upload a signed .ipa to App Store Connect (TestFlight) with an App Store Connect API key.
# Inputs arrive as env vars (the Go wrapper validates them and maps PLUGIN_* names).
set -Eeuo pipefail
set +x

if [ -z "${NO_COLOR:-}" ]; then
  C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_CYN=$'\033[1;36m'
  C_DIM=$'\033[2m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_CYN=""; C_DIM=""; C_BLD=""; C_OFF=""
fi
STEP="starting"; STEP_NO=0; TOTAL_STEPS=3
step() { STEP_NO=$((STEP_NO + 1)); STEP="$1"; printf '%s[%d/%d]%s %s%s%s\n' "$C_CYN" "$STEP_NO" "$TOTAL_STEPS" "$C_OFF" "$C_BLD" "$STEP" "$C_OFF"; }
ok()  { printf '      %s✓%s %s\n' "$C_GRN" "$C_OFF" "$*"; }
die() { printf '\n%s✗ %s%s\n' "$C_RED" "$*" "$C_OFF" >&2; exit 1; }
on_error() { rc=$?; printf '\n%s✗ Failed during step %d/%d: %s (exit %d)%s\n' "$C_RED" "$STEP_NO" "$TOTAL_STEPS" "$STEP" "$rc" "$C_OFF" >&2; }

KEY_DIR="$HOME/.appstoreconnect/private_keys"
KEY_FILE="$KEY_DIR/AuthKey_${ASC_KEY_ID}.p8"
W="$(mktemp -d)"
cleanup() { set +e; rm -f "$KEY_FILE"; rm -rf "$W"; }
trap cleanup EXIT
trap on_error ERR

printf '%sTestFlight upload%s  key %s\n' "$C_BLD" "$C_OFF" "$ASC_KEY_ID"
printf '%s%s%s\n\n' "$C_DIM" "$(xcodebuild -version 2>/dev/null | sed -n 1p)" "$C_OFF"

step "Locate .ipa"
if [ -n "${IPA_PATH:-}" ]; then
  IPA="$IPA_PATH"
else
  IPA="$(ls -t "$PWD"/ios-sign-out/*.ipa 2>/dev/null | head -1 || true)"
fi
[ -n "$IPA" ] && [ -f "$IPA" ] || die "no .ipa found (set IPA_PATH, or run the signing step first so ios-sign-out/*.ipa exists)"
mkdir -p "$W/v"; unzip -q "$IPA" -d "$W/v"
APP="$(ls -d "$W"/v/Payload/*.app | head -1)"
APP_NAME="$(plutil -extract CFBundleDisplayName raw "$APP/Info.plist" 2>/dev/null || plutil -extract CFBundleName raw "$APP/Info.plist")"
BUNDLE="$(plutil -extract CFBundleIdentifier raw "$APP/Info.plist")"
VER="$(plutil -extract CFBundleShortVersionString raw "$APP/Info.plist" 2>/dev/null || echo '?')"
BUILD="$(plutil -extract CFBundleVersion raw "$APP/Info.plist" 2>/dev/null || echo '?')"
ok "$(basename "$IPA"): $APP_NAME $VER ($BUILD), $BUNDLE"

step "Install API key"
mkdir -p "$KEY_DIR"; chmod 700 "$KEY_DIR"
printf '%s' "$ASC_KEY_BASE64" | base64 --decode > "$KEY_FILE"
chmod 600 "$KEY_FILE"
grep -q "BEGIN PRIVATE KEY" "$KEY_FILE" || die "ASC_KEY_BASE64 did not decode to a .p8 private key"
ok "AuthKey_${ASC_KEY_ID}.p8 (removed when the step ends)"

step "Upload to App Store Connect"
START=$SECONDS
set +e
OUT="$(xcrun altool --upload-app -f "$IPA" -t ios --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID" 2>&1)"
RC=$?
set -e
OUT="$(printf '%s\n' "$OUT" | grep -v -E 'objc\[[0-9]+\]: Class|^$' || true)"
if [ "$RC" -ne 0 ]; then
  printf '%s\n' "$OUT" >&2
  die "upload rejected by App Store Connect (exit $RC)"
fi
ok "uploaded in $((SECONDS - START))s"

printf '\n%s━━━━━━━━━━━━━━━━━━━━ TESTFLIGHT UPLOAD ━━━━━━━━━━━━━━━━━━━━%s\n' "$C_GRN" "$C_OFF"
sleep 0.03; printf '  %s%-10s%s %s%s%s\n' "$C_CYN" "App" "$C_OFF" "$C_BLD" "$APP_NAME $VER ($BUILD)" "$C_OFF"
sleep 0.03; printf '  %s%-10s%s %s%s%s\n' "$C_CYN" "Bundle ID" "$C_OFF" "$C_BLD" "$BUNDLE" "$C_OFF"
sleep 0.03; printf '  %s%-10s%s %s%s%s\n' "$C_CYN" "IPA" "$C_OFF" "$C_BLD" "$(basename "$IPA") ($(du -h "$IPA" | awk '{print $1}'))" "$C_OFF"
sleep 0.03; printf '  %s%-10s%s %s%s%s\n' "$C_CYN" "Key" "$C_OFF" "$C_BLD" "$ASC_KEY_ID" "$C_OFF"
sleep 0.03; printf '%s%s%s\n' "$C_GRN" "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" "$C_OFF"
printf '%s✓ Uploaded in %ds. Processing in App Store Connect usually takes 5-15 minutes before it appears in TestFlight.%s\n' "$C_GRN" "$SECONDS" "$C_OFF"
