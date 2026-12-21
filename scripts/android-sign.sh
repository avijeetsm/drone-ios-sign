#!/bin/bash
# Sign an Android App Bundle (.aab) or APK (.apk) with a keystore (JKS/PKCS12).
# Needs a JDK (keytool, jarsigner); APKs also need the Android build-tools (zipalign, apksigner).
# Runs on macOS and Linux. Inputs arrive as env vars (the Go wrapper validates them and maps PLUGIN_* names).
set -Eeuo pipefail
set +x

if [ -z "${NO_COLOR:-}" ]; then
  C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'; C_CYN=$'\033[1;36m'
  C_DIM=$'\033[2m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_CYN=""; C_DIM=""; C_BLD=""; C_OFF=""
fi
STEP="starting"; STEP_NO=0; TOTAL_STEPS=4
step() { STEP_NO=$((STEP_NO + 1)); STEP="$1"; printf '%s[%d/%d]%s %s%s%s\n' "$C_CYN" "$STEP_NO" "$TOTAL_STEPS" "$C_OFF" "$C_BLD" "$STEP" "$C_OFF"; }
ok()   { printf '      %s✓%s %s\n' "$C_GRN" "$C_OFF" "$*"; }
warn() { printf '      %s!%s %s%s%s\n' "$C_YEL" "$C_OFF" "$C_YEL" "$*" "$C_OFF"; }
die()  { printf '\n%s✗ %s%s\n' "$C_RED" "$*" "$C_OFF" >&2; exit 1; }
on_error() { rc=$?; printf '\n%s✗ Failed during step %d/%d: %s (exit %d)%s\n' "$C_RED" "$STEP_NO" "$TOTAL_STEPS" "$STEP" "$rc" "$C_OFF" >&2; }

sha256_of() { if command -v sha256sum >/dev/null; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi; }
human_size() { du -h "$1" | awk '{print $1}'; }

W="$(mktemp -d)"
cleanup() { set +e; rm -rf "$W"; }
trap cleanup EXIT
trap on_error ERR

command -v keytool >/dev/null && command -v jarsigner >/dev/null || die "keytool/jarsigner not found: a JDK is required on the PATH"

# Keystore source: the inputs, or a context prepared earlier by ACTION=android-setup.
CTX="${HARNESS_SIGNING_DIR:-$HOME/.harness-signing}/android/env.sh"
FROM_CTX=0
if [ -z "${ANDROID_KEYSTORE_BASE64:-}" ]; then
  [ -f "$CTX" ] || die "no keystore given: set ANDROID_KEYSTORE_BASE64, ANDROID_KEYSTORE_PASSWORD and ANDROID_KEY_ALIAS, or run an android-setup step first"
  # shellcheck disable=SC1090
  . "$CTX"; FROM_CTX=1
fi
: "${ANDROID_KEYSTORE_PASSWORD:?ANDROID_KEYSTORE_PASSWORD is required}" "${ANDROID_KEY_ALIAS:?ANDROID_KEY_ALIAS is required}"
# Secrets are passed to the JDK tools through environment variables, never on the command line.
export ANDROID_KS_PASS="$ANDROID_KEYSTORE_PASSWORD"
export ANDROID_KEY_PASS="${ANDROID_KEY_PASSWORD:-$ANDROID_KEYSTORE_PASSWORD}"
OUTPUT_DIR="${OUTPUT_DIR:-$PWD/android-sign-out}"

printf '%sAndroid signing%s  alias %s\n' "$C_BLD" "$C_OFF" "$ANDROID_KEY_ALIAS"
printf '%s%s%s\n\n' "$C_DIM" "$(java -version 2>&1 | head -1)" "$C_OFF"

# ---- 1. artifact ----------------------------------------------------------
step "Locate artifact"
ARTIFACT="$ARTIFACT_PATH"
if [ ! -f "$ARTIFACT" ]; then
  # Allow a glob such as app/build/outputs/bundle/release/*.aab
  # shellcheck disable=SC2086
  ARTIFACT="$(ls -t $ARTIFACT_PATH 2>/dev/null | head -1 || true)"
fi
[ -n "$ARTIFACT" ] && [ -f "$ARTIFACT" ] || die "artifact not found: $ARTIFACT_PATH (run the build step first)"
case "$ARTIFACT" in
  *.aab) KIND=aab ;;
  *.apk) KIND=apk ;;
  *) die "artifact must be an .aab or .apk (got $(basename "$ARTIFACT"))" ;;
esac
ok "$(basename "$ARTIFACT") ($KIND, $(human_size "$ARTIFACT"))"

# ---- 2. keystore ----------------------------------------------------------
if [ "$FROM_CTX" = 1 ]; then
  step "Use prepared keystore"
  KS="$ANDROID_KEYSTORE_PATH"
  [ -s "$KS" ] || die "prepared keystore $KS is missing (was android-teardown run already?)"
  ok "reusing the keystore prepared by android-setup"
else
  step "Decode keystore"
  KS="$W/release.keystore"
  printf '%s' "$ANDROID_KEYSTORE_BASE64" | base64 --decode > "$KS" 2>/dev/null || die "ANDROID_KEYSTORE_BASE64 is not valid base64"
  [ -s "$KS" ] || die "keystore decoded to an empty file"
fi
LIST="$(keytool -list -v -keystore "$KS" -storepass:env ANDROID_KS_PASS -alias "$ANDROID_KEY_ALIAS" 2>&1)" \
  || die "cannot read alias '$ANDROID_KEY_ALIAS' from the keystore (wrong keystore password or alias): $(printf '%s' "$LIST" | head -2 | tr '\n' ' ')"
field() { printf '%s\n' "$LIST" | sed -n "s/^[[:space:]]*$1:[[:space:]]*//p" | head -1; }
CERT_OWNER="$(field 'Owner')"
CERT_SHA1="$(field 'SHA1')"
CERT_SHA256="$(field 'SHA256')"
CERT_FROM="$(printf '%s\n' "$LIST" | sed -n 's/^Valid from: \(.*\) until: .*/\1/p' | head -1)"
CERT_UNTIL="$(printf '%s\n' "$LIST" | sed -n 's/^Valid from: .* until: \(.*\)/\1/p' | head -1)"
[ -n "$CERT_SHA256" ] || die "alias '$ANDROID_KEY_ALIAS' has no certificate (is it a private key entry?)"
ok "keystore opened, alias '$ANDROID_KEY_ALIAS' found"

# ---- 3. sign --------------------------------------------------------------
step "Sign ($KIND)"
FINAL="$OUTPUT_DIR/$(basename "${ARTIFACT%.*}")-signed.$KIND"
OUT="$W/signed.$KIND"   # moved to $FINAL only after every check passes
START=$SECONDS
if [ "$KIND" = aab ]; then
  cp "$ARTIFACT" "$OUT"
  # Play expects an AAB signed with SHA256withRSA; jarsigner signs in place.
  SIGN_OUT="$(jarsigner -keystore "$KS" -storepass:env ANDROID_KS_PASS -keypass:env ANDROID_KEY_PASS \
    -sigalg SHA256withRSA -digestalg SHA-256 "$OUT" "$ANDROID_KEY_ALIAS" 2>&1)" \
    || die "jarsigner failed (wrong key password?): $(printf '%s' "$SIGN_OUT" | tail -2 | tr '\n' ' ')"
else
  BT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}/build-tools"
  BT_DIR="$(ls -d "$BT"/* 2>/dev/null | sort -V | tail -1 || true)"
  [ -n "$BT_DIR" ] && [ -x "$BT_DIR/apksigner" ] || die "apksigner not found: set ANDROID_HOME to an SDK with build-tools to sign .apk files"
  "$BT_DIR/zipalign" -f -p 4 "$ARTIFACT" "$W/aligned.apk"
  "$BT_DIR/apksigner" sign --ks "$KS" --ks-key-alias "$ANDROID_KEY_ALIAS" \
    --ks-pass env:ANDROID_KS_PASS --key-pass env:ANDROID_KEY_PASS --out "$OUT" "$W/aligned.apk" \
    || die "apksigner failed (wrong key password?)"
fi
ok "signed in $((SECONDS - START))s"

# ---- 4. verify ------------------------------------------------------------
step "Verify signature"
if [ "$KIND" = aab ]; then
  jarsigner -verify "$OUT" >/dev/null 2>&1 || die "jarsigner verification failed for $(basename "$OUT")"
  SIGNED_SHA256="$(keytool -printcert -jarfile "$OUT" 2>/dev/null | sed -n 's/^[[:space:]]*SHA256:[[:space:]]*//p' | head -1)"
else
  "$BT_DIR/apksigner" verify "$OUT" >/dev/null 2>&1 || die "apksigner verification failed for $(basename "$OUT")"
  SIGNED_SHA256="$("$BT_DIR/apksigner" verify --print-certs "$OUT" 2>/dev/null | sed -n -e 's/^Signer #1 certificate SHA-256 digest: //p' -e 's/^V[0-9.]* Signer: certificate SHA-256 digest: //p' | head -1)"
  SIGNED_SHA256="$(printf '%s' "$SIGNED_SHA256" | tr 'a-f' 'A-F' | sed 's/../&:/g; s/:$//')"
fi
[ -n "$SIGNED_SHA256" ] || die "could not read the signer certificate from $(basename "$OUT")"
[ "$SIGNED_SHA256" = "$CERT_SHA256" ] || die "signed with an unexpected certificate ($SIGNED_SHA256, expected $CERT_SHA256)"
ok "signature valid, signer certificate matches the keystore"
OUT_SHA="$(sha256_of "$OUT")"

# App identity (package, versionName, versionCode) read with aapt2 when the SDK has it.
# Always shown when readable; enforced only when ANDROID_EXPECTED_PACKAGE / ANDROID_EXPECTED_VERSION_CODE are set.
APP_PKG=""; APP_VNAME=""; APP_VCODE=""
AAPT2="$(ls -d "${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/nonexistent}}"/build-tools/*/aapt2 2>/dev/null | sort -V | tail -1 || true)"
if [ -n "$AAPT2" ] && [ -x "$AAPT2" ]; then
  if [ "$KIND" = aab ]; then
    # aapt2 cannot read a bundle directly: wrap its proto manifest in a mini APK and convert it to binary XML.
    MAN=""
    if command -v unzip >/dev/null && command -v zip >/dev/null \
       && unzip -q -o "$OUT" base/manifest/AndroidManifest.xml -d "$W/m" 2>/dev/null; then
      ( cd "$W/m/base/manifest" && zip -q "$W/mini.apk" AndroidManifest.xml ) \
        && "$AAPT2" convert --output-format binary -o "$W/mini-bin.apk" "$W/mini.apk" >/dev/null 2>&1 \
        && MAN="$("$AAPT2" dump xmltree --file AndroidManifest.xml "$W/mini-bin.apk" 2>/dev/null || true)"
    fi
  else
    MAN="$("$AAPT2" dump xmltree --file AndroidManifest.xml "$OUT" 2>/dev/null || true)"
  fi
  # Only the attributes of the root <manifest> element, matched by exact attribute name.
  attr() { printf '%s\n' "$MAN" | awk -v k="$1" '
    /^[[:space:]]*E: / { if (inroot) exit; if ($2 == "manifest") inroot = 1; next }
    inroot && /^[[:space:]]*A: / {
      line = $0; sub(/^[[:space:]]*A: /, "", line)
      eq = index(line, "="); if (eq == 0) next
      name = substr(line, 1, eq - 1); sub(/\(0x[0-9a-f]+\)$/, "", name)
      if (name != k) next
      v = substr(line, eq + 1); sub(/ \(Raw:.*/, "", v); gsub(/"/, "", v); print v; exit
    }'; }
  APP_PKG="$(attr package)"
  APP_VNAME="$(attr 'http://schemas.android.com/apk/res/android:versionName')"
  APP_VCODE="$(attr 'http://schemas.android.com/apk/res/android:versionCode')"
  # artifact-derived text: accept digits only (hex is converted with printf, never evaluated by the shell)
  if [[ "$APP_VCODE" =~ ^0x[0-9a-fA-F]{1,8}$ ]]; then APP_VCODE="$(printf '%d' "$APP_VCODE")"
  elif ! [[ "$APP_VCODE" =~ ^[0-9]{1,10}$ ]]; then APP_VCODE=""; fi
  [[ "$APP_PKG" =~ ^[A-Za-z0-9._]+$ ]] || APP_PKG=""
fi
if [ -n "$APP_PKG" ]; then
  ok "app $APP_PKG, version ${APP_VNAME:-?} (${APP_VCODE:-?})"
elif [ -n "${ANDROID_EXPECTED_PACKAGE:-}${ANDROID_EXPECTED_VERSION_CODE:-}" ]; then
  die "cannot read the app identity (aapt2 from the Android build-tools is required to check ANDROID_EXPECTED_*)"
else
  warn "app identity not shown (aapt2 not found in the Android build-tools)"
fi
if [ -n "${ANDROID_EXPECTED_PACKAGE:-}" ] && [ "$APP_PKG" != "$ANDROID_EXPECTED_PACKAGE" ]; then
  die "package is '$APP_PKG', expected '$ANDROID_EXPECTED_PACKAGE'"
fi
if [ -n "${ANDROID_EXPECTED_VERSION_CODE:-}" ] && [ "$APP_VCODE" != "$ANDROID_EXPECTED_VERSION_CODE" ]; then
  die "versionCode is '$APP_VCODE', expected '$ANDROID_EXPECTED_VERSION_CODE'"
fi

mkdir -p "$OUTPUT_DIR"
mv -f "$OUT" "$FINAL"; OUT="$FINAL"
[ ! -f "$W/signed.$KIND.idsig" ] || mv -f "$W/signed.$KIND.idsig" "$FINAL.idsig"

# ---- summary --------------------------------------------------------------
SUMMARY=""
row() { SUMMARY+="$(printf '  %s%-13s%s %s%s%s' "$C_CYN" "$1" "$C_OFF" "$C_BLD" "$2" "$C_OFF")"$'\n'; }
rule() { local n=$1 out=""; while [ "$n" -gt 0 ]; do out+="━"; n=$((n-1)); done; printf '%s' "$out"; }
WID=60; TITLE=" SIGNED ARTIFACT "; L=$(( (WID - ${#TITLE}) / 2 )); R=$(( WID - ${#TITLE} - L ))
SUMMARY="$(printf '\n%s%s%s%s%s' "$C_GRN" "$(rule $L)" "$TITLE" "$(rule $R)" "$C_OFF")"$'\n'
row "Artifact"    "$(basename "$OUT") ($KIND, $(human_size "$OUT"))"
row "Key alias"   "$ANDROID_KEY_ALIAS"
row "Signer"      "$CERT_OWNER"
row "  valid"     "$CERT_FROM → $CERT_UNTIL"
row "  SHA-256"   "$CERT_SHA256"
row "  SHA-1"     "$CERT_SHA1"
[ -z "$APP_PKG" ] || row "App"         "$APP_PKG  v${APP_VNAME:-?} (${APP_VCODE:-?})"
row "Output"      "$OUT"
row "SHA-256"     "$OUT_SHA"
SUMMARY+="$(printf '%s%s%s' "$C_GRN" "$(rule $WID)" "$C_OFF")"
while IFS= read -r line; do printf '%s\n' "$line"; sleep 0.03; done <<< "$SUMMARY"
printf '%s✓ Signed in %ds%s\n' "$C_GRN" "$SECONDS" "$C_OFF"
