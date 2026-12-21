#!/bin/bash
# Prepare once, consume later: ACTION=android-setup decodes and validates an Android keystore into a
# protected context directory that later steps reuse; ACTION=android-teardown removes it.
# Needs a JDK (keytool, jarsigner). Runs on macOS and Linux.
set -Eeuo pipefail
set +x

if [ -z "${NO_COLOR:-}" ]; then
  C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'; C_CYN=$'\033[1;36m'
  C_DIM=$'\033[2m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_CYN=""; C_DIM=""; C_BLD=""; C_OFF=""
fi
STEP="starting"; STEP_NO=0; TOTAL_STEPS=3
step() { STEP_NO=$((STEP_NO + 1)); STEP="$1"; printf '%s[%d/%d]%s %s%s%s\n' "$C_CYN" "$STEP_NO" "$TOTAL_STEPS" "$C_OFF" "$C_BLD" "$STEP" "$C_OFF"; }
ok()   { printf '      %s✓%s %s\n' "$C_GRN" "$C_OFF" "$*"; }
warn() { printf '      %s!%s %s%s%s\n' "$C_YEL" "$C_OFF" "$C_YEL" "$*" "$C_OFF"; }
die()  { printf '\n%s✗ %s%s\n' "$C_RED" "$*" "$C_OFF" >&2; exit 1; }
on_error() { rc=$?; printf '\n%s✗ Failed during step %d/%d: %s (exit %d)%s\n' "$C_RED" "$STEP_NO" "$TOTAL_STEPS" "$STEP" "$rc" "$C_OFF" >&2; }

STATE="${HARNESS_SIGNING_DIR:-$HOME/.harness-signing}/android"
KS="$STATE/release.keystore"
CREATED=0
W=""
cleanup() { set +e; [ -n "$W" ] && rm -rf "$W"; if [ "$CREATED" = 1 ] && [ "${SETUP_OK:-0}" != 1 ]; then rm -rf "$STATE"; rmdir "$(dirname "$STATE")" 2>/dev/null; fi; }
trap cleanup EXIT
trap on_error ERR

rule() { local n=$1 out=""; while [ "$n" -gt 0 ]; do out+="━"; n=$((n-1)); done; printf '%s' "$out"; }
box() { # box TITLE  (rows on stdin)
  local WID=60 TITLE=" $1 " L R; L=$(( (WID - ${#TITLE}) / 2 )); R=$(( WID - ${#TITLE} - L ))
  printf '\n%s%s%s%s%s\n' "$C_GRN" "$(rule $L)" "$TITLE" "$(rule $R)" "$C_OFF"
  while IFS= read -r line; do printf '%s\n' "$line"; sleep 0.03; done
  printf '%s%s%s\n' "$C_GRN" "$(rule $WID)" "$C_OFF"
}
row() { printf '  %s%-13s%s %s%s%s\n' "$C_CYN" "$1" "$C_OFF" "$C_BLD" "$2" "$C_OFF"; }

# ============================ teardown =======================================
if [ "${ACTION:-}" = android-teardown ]; then
  TOTAL_STEPS=2
  printf '%sAndroid signing teardown%s\n\n' "$C_BLD" "$C_OFF"
  step "Locate signing context"
  if [ ! -d "$STATE" ]; then ok "no signing context found, nothing to remove"; exit 0; fi
  ok "keystore and bindings recorded by android-setup"
  step "Remove keystore and bindings"
  # overwrite before unlinking so the key material does not linger on disk
  [ -f "$KS" ] && { dd if=/dev/zero of="$KS" bs=1k count=64 conv=notrunc 2>/dev/null || true; }
  rm -rf "$STATE"; rmdir "$(dirname "$STATE")" 2>/dev/null || true
  [ ! -e "$STATE" ] || die "could not remove $STATE"
  ok "keystore, bindings and state are gone"
  row "Removed" "keystore + bindings" | box "SIGNING CLEANED UP"
  exit 0
fi

# ============================ setup ==========================================
command -v keytool >/dev/null && command -v jarsigner >/dev/null || die "keytool/jarsigner not found: a JDK is required on the PATH"
export ANDROID_KS_PASS="$ANDROID_KEYSTORE_PASSWORD"
export ANDROID_KEY_PASS="${ANDROID_KEY_PASSWORD:-$ANDROID_KEYSTORE_PASSWORD}"
printf '%sAndroid signing setup%s  alias %s\n\n' "$C_BLD" "$C_OFF" "$ANDROID_KEY_ALIAS"

[ ! -e "$STATE" ] || die "a signing context already exists at $STATE (run android-teardown first)"
umask 077
mkdir -p "$STATE"; CREATED=1
W="$(mktemp -d)"

step "Decode keystore"
printf '%s' "$ANDROID_KEYSTORE_BASE64" | base64 --decode > "$KS" 2>/dev/null || die "ANDROID_KEYSTORE_BASE64 is not valid base64"
[ -s "$KS" ] || die "keystore decoded to an empty file"
chmod 600 "$KS"
ok "keystore decoded ($(du -h "$KS" | awk '{print $1}'))"

step "Validate keystore, alias and key"
LIST="$(keytool -list -v -keystore "$KS" -storepass:env ANDROID_KS_PASS -alias "$ANDROID_KEY_ALIAS" 2>&1)" \
  || die "cannot read alias '$ANDROID_KEY_ALIAS' (wrong keystore password, wrong alias, or not a JKS/PKCS12 keystore): $(printf '%s' "$LIST" | head -2 | tr '\n' ' ')"
field() { printf '%s\n' "$LIST" | sed -n "s/^[[:space:]]*$1:[[:space:]]*//p" | head -1; }
printf '%s\n' "$LIST" | grep -q 'PrivateKeyEntry' || die "alias '$ANDROID_KEY_ALIAS' is not a private key entry (no signing key)"
CERT_OWNER="$(field 'Owner')"; CERT_SHA256="$(field 'SHA256')"
CERT_FROM="$(printf '%s\n' "$LIST" | sed -n 's/^Valid from: \(.*\) until: .*/\1/p' | head -1)"
CERT_UNTIL="$(printf '%s\n' "$LIST" | sed -n 's/^Valid from: .* until: \(.*\)/\1/p' | head -1)"
[ -n "$CERT_SHA256" ] || die "alias '$ANDROID_KEY_ALIAS' has no certificate"
ok "private key entry '$ANDROID_KEY_ALIAS' found"
# the key password is only checked when the key is used, so prove it by signing a tiny jar
( cd "$W" && echo x > f && jar cf probe.jar f 2>/dev/null || zip -q probe.jar f )
jarsigner -keystore "$KS" -storepass:env ANDROID_KS_PASS -keypass:env ANDROID_KEY_PASS "$W/probe.jar" "$ANDROID_KEY_ALIAS" >/dev/null 2>&1 \
  || die "the key password is wrong for alias '$ANDROID_KEY_ALIAS' (set ANDROID_KEY_PASSWORD)"
ok "key password verified by a test signature"
PEM="$(keytool -exportcert -rfc -keystore "$KS" -storepass:env ANDROID_KS_PASS -alias "$ANDROID_KEY_ALIAS" 2>/dev/null)" || die "could not export the certificate for alias '$ANDROID_KEY_ALIAS'"
printf '%s\n' "$PEM" | openssl x509 -noout -checkend 0 >/dev/null 2>&1 || die "the signing certificate has expired ($CERT_UNTIL)"
printf '%s\n' "$PEM" | openssl x509 -noout -checkend 2592000 >/dev/null 2>&1 || warn "the signing certificate expires within 30 days ($CERT_UNTIL)"
ok "certificate valid until $CERT_UNTIL"

step "Save signing context"
{
  echo "export ANDROID_KEYSTORE_PATH='$KS'"
  echo "export ANDROID_KEY_ALIAS='$ANDROID_KEY_ALIAS'"
  echo "export ANDROID_KEYSTORE_PASSWORD='$ANDROID_KEYSTORE_PASSWORD'"
  echo "export ANDROID_KEY_PASSWORD='$ANDROID_KEY_PASS'"
  echo "export ANDROID_KEYSTORE_SHA256='$CERT_SHA256'"
} > "$STATE/env.sh"
{
  echo "storeFile=$KS"
  echo "storePassword=$ANDROID_KEYSTORE_PASSWORD"
  echo "keyAlias=$ANDROID_KEY_ALIAS"
  echo "keyPassword=$ANDROID_KEY_PASS"
} > "$STATE/signing.properties"
chmod 600 "$STATE/env.sh" "$STATE/signing.properties"
SETUP_OK=1
ok "context saved to $STATE (left in place for later steps)"

{
  row "Keystore" "$KS"
  row "Alias" "$ANDROID_KEY_ALIAS"
  row "Signer" "$CERT_OWNER"
  row "  valid" "$CERT_FROM → $CERT_UNTIL"
  row "  SHA-256" "$CERT_SHA256"
  row "Cleanup" "run the android-teardown step (or the VM is destroyed)"
} | box "SIGNING READY"
printf '\n%sLater steps: source %s/env.sh, then use $ANDROID_KEYSTORE_PATH, $ANDROID_KEY_ALIAS, $ANDROID_KEYSTORE_PASSWORD, $ANDROID_KEY_PASSWORD; or run android-sign with no secrets.%s\n' "$C_DIM" "$STATE" "$C_OFF"
