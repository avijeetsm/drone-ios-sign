#!/bin/bash
# Prepare (ACTION=ios-setup) or remove (ACTION=ios-teardown) an iOS signing context.
# Setup imports a .p12 into a dedicated keychain and installs provisioning profiles, then LEAVES THEM IN PLACE
# so later steps (xcodebuild, fastlane) can sign with them. Teardown removes only what setup installed.
# Inputs arrive as env vars (the Go wrapper validates them and maps PLUGIN_* names).
set -Eeuo pipefail
set +x

if [ -z "${NO_COLOR:-}" ]; then
  C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'; C_CYN=$'\033[1;36m'
  C_DIM=$'\033[2m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_CYN=""; C_DIM=""; C_BLD=""; C_OFF=""
fi
STEP="starting"; STEP_NO=0; TOTAL_STEPS=4
[ "${ACTION:-}" = ios-teardown ] && TOTAL_STEPS=3
step() { STEP_NO=$((STEP_NO + 1)); STEP="$1"; printf '%s[%d/%d]%s %s%s%s\n' "$C_CYN" "$STEP_NO" "$TOTAL_STEPS" "$C_OFF" "$C_BLD" "$STEP" "$C_OFF"; }
ok()   { printf '      %s✓%s %s\n' "$C_GRN" "$C_OFF" "$*"; }
warn() { printf '      %s!%s %s%s%s\n' "$C_YEL" "$C_OFF" "$C_YEL" "$*" "$C_OFF"; }
die()  { printf '\n%s✗ %s%s\n' "$C_RED" "$*" "$C_OFF" >&2; exit 1; }
on_error() { rc=$?; printf '\n%s✗ Failed during step %d/%d: %s (exit %d)%s\n' "$C_RED" "$STEP_NO" "$TOTAL_STEPS" "$STEP" "$rc" "$C_OFF" >&2; }

# State lives outside the workspace so it can never be collected as an artifact or cache entry.
STATE="${HARNESS_SIGNING_DIR:-$HOME/.harness-signing}/ios"
KC="$STATE/signing.keychain-db"
# Xcode 16+ reads UserData/Provisioning Profiles, Xcode 15 and older read MobileDevice/Provisioning Profiles.
PROFILE_DIRS=("$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" "$HOME/Library/MobileDevice/Provisioning Profiles")

box() { # box <title> then rows on stdin
  local WID=60 title=" $1 " rule="" n i
  n=$(( (WID - ${#title}) / 2 )); for ((i=0;i<n;i++)); do rule+="━"; done
  local right=""; for ((i=0;i<WID-${#title}-n;i++)); do right+="━"; done
  { printf '\n%s%s%s%s%s\n' "$C_GRN" "$rule" "$title" "$right" "$C_OFF"; cat
    local line=""; for ((i=0;i<WID;i++)); do line+="━"; done; printf '%s%s%s\n' "$C_GRN" "$line" "$C_OFF"; } |
  while IFS= read -r l; do printf '%s\n' "$l"; sleep 0.03; done
}
row() { printf '  %s%-13s%s %s%s%s\n' "$C_CYN" "$1" "$C_OFF" "$C_BLD" "$2" "$C_OFF"; }

# Remove exactly what a previous setup recorded. Safe to call twice.
remove_context() {
  set +e
  if [ -f "$STATE/keychains.orig" ]; then
    # shellcheck disable=SC2046
    security list-keychains -d user -s $(cat "$STATE/keychains.orig")
  fi
  [ -f "$KC" ] && security delete-keychain "$KC" 2>/dev/null
  rm -f "$KC"
  if [ -f "$STATE/profiles.installed" ]; then
    while IFS= read -r f; do [ -n "$f" ] && rm -f "$f"; done < "$STATE/profiles.installed"
  fi
  rm -rf "$STATE"
  rmdir "$(dirname "$STATE")" 2>/dev/null   # parent, only if empty
  set -e
}

trap on_error ERR

# ============================ teardown =======================================
if [ "${ACTION:-}" = ios-teardown ]; then
  printf '%siOS signing teardown%s\n\n' "$C_BLD" "$C_OFF"
  step "Locate signing context"
  if [ ! -d "$STATE" ]; then
    ok "no signing context found, nothing to remove"
    exit 0
  fi
  NPROF=0; [ -f "$STATE/profiles.installed" ] && NPROF="$(grep -c . "$STATE/profiles.installed" || true)"
  ok "keychain and $NPROF installed profile file(s) recorded by ios-setup"
  step "Remove keychain and profiles"
  remove_context
  ok "restored the original keychain search list"
  step "Verify removal"
  [ ! -e "$KC" ] || die "keychain file still exists: $KC"
  security list-keychains -d user | grep -q "signing.keychain" && die "signing keychain is still in the search list"
  [ ! -d "$STATE" ] || die "signing state directory still exists"
  ok "keychain, profiles and state are gone"
  { row "Removed" "keychain + $NPROF profile file(s)"; row "Left alone" "pre-existing keychains and profiles"; } | box "SIGNING CLEANED UP"
  exit 0
fi

# ============================ setup ==========================================
SETUP_OK=0; CREATED=0   # CREATED guards rollback so a pre-existing context is never removed
on_exit() { [ "$SETUP_OK" = 1 ] || [ "$CREATED" = 0 ] || { set +e; remove_context; }; }
trap on_exit EXIT

DIST_TYPE="${DIST_TYPE:-}"
case "$DIST_TYPE" in ""|development|ad-hoc|app-store) ;; *) die "DIST_TYPE must be development, ad-hoc or app-store (got '$DIST_TYPE')" ;; esac
[ ! -e "$STATE" ] || die "a signing context already exists ($STATE): run the ios-teardown step first"

W="$(mktemp -d)"; trap 'rm -rf "$W"; on_exit' EXIT
printf '%siOS signing setup%s  team %s%s\n\n' "$C_BLD" "$C_OFF" "$TEAM_ID" "${DIST_TYPE:+ · $DIST_TYPE}"

step "Decode signing material"
printf '%s' "$P12_BASE64" | base64 --decode > "$W/cert.p12" 2>/dev/null || die "P12_BASE64 is not valid base64"
[ -s "$W/cert.p12" ] || die "decoded certificate is empty"
NP=0
while IFS= read -r b64; do
  b64="$(printf '%s' "$b64" | tr -d '[:space:]')"; [ -n "$b64" ] || continue
  NP=$((NP+1))
  printf '%s' "$b64" | base64 --decode > "$W/p$NP.mobileprovision" 2>/dev/null && [ -s "$W/p$NP.mobileprovision" ] || die "PROFILE_BASE64 entry $NP is not valid base64"
done < <(printf '%s\n' "$PROFILE_BASE64" | tr ',' '\n')
[ "$NP" -ge 1 ] || die "PROFILE_BASE64 has no profiles"
ok "certificate and $NP provisioning profile(s) decoded"

step "Create keychain and import certificate"
mkdir -p "$STATE"; chmod 700 "$STATE"; CREATED=1
security list-keychains -d user | tr -d '"' | sed 's/^ *//' > "$STATE/keychains.orig"
KC_PASS="$(uuidgen)"
security create-keychain -p "$KC_PASS" "$KC"
security set-keychain-settings -lut 21600 "$KC"   # auto-lock after 6h, longer than any build job
security unlock-keychain -p "$KC_PASS" "$KC"
security list-keychains -d user -s "$KC" $(cat "$STATE/keychains.orig")
security import "$W/cert.p12" -k "$KC" -P "$P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security >/dev/null 2>&1 \
  || die "could not import the .p12 (wrong P12_PASSWORD or corrupt file)"
security set-key-partition-list -S apple-tool:,apple: -s -k "$KC_PASS" "$KC" >/dev/null
IDENTITY_LINE="$(security find-identity -v -p codesigning "$KC" | awk '/^ *1\)/')"
[ -n "$IDENTITY_LINE" ] || die "no valid code-signing identity in the .p12 (no private key, expired, or the Apple WWDR chain is missing)"
SHA="$(echo "$IDENTITY_LINE" | awk '{print $2}')"
IDENTITY_NAME="$(echo "$IDENTITY_LINE" | sed 's/.*"\(.*\)"/\1/')"
ok "identity: $IDENTITY_NAME"

step "Validate and install provisioning profiles"
: > "$STATE/profiles.installed"; : > "$STATE/profiles.map"
COVERED=""
for i in $(seq 1 "$NP"); do
  f="$W/p$i.mobileprovision"; PL="$W/p$i.plist"
  security cms -D -i "$f" > "$PL" 2>/dev/null || die "profile $i is not a valid provisioning profile"
  P_UUID="$(plutil -extract UUID raw "$PL")"; P_NAME="$(plutil -extract Name raw "$PL")"
  P_TEAM="$(plutil -extract TeamIdentifier.0 raw "$PL")"
  P_APP="$(plutil -extract Entitlements.application-identifier raw "$PL")"
  P_BUNDLE="${P_APP#"$P_TEAM".}"
  P_EXPIRY="$(plutil -extract ExpirationDate raw "$PL" | cut -c1-10)"
  [ "$P_TEAM" = "$TEAM_ID" ] || die "profile '$P_NAME' belongs to team $P_TEAM but TEAM_ID is $TEAM_ID"
  EXP_EPOCH="$(date -j -f %Y-%m-%d "$P_EXPIRY" +%s 2>/dev/null || echo 9999999999)"
  [ "$EXP_EPOCH" -gt "$(date +%s)" ] || die "profile '$P_NAME' expired on $P_EXPIRY"
  [ "$EXP_EPOCH" -gt "$(( $(date +%s) + 2592000 ))" ] || warn "profile '$P_NAME' expires within 30 days ($P_EXPIRY)"
  # certificate must be one of the profile's certificates
  MATCH=no; N="$(plutil -extract DeveloperCertificates raw "$PL")"
  for c in $(seq 0 $((N-1))); do
    plutil -extract "DeveloperCertificates.$c" raw -o - "$PL" | base64 --decode > "$W/cand.der"
    FP="$(openssl x509 -inform der -noout -fingerprint -sha1 -in "$W/cand.der" | sed 's/.*=//; s/://g' | tr 'a-f' 'A-F')"
    [ "$FP" = "$SHA" ] && MATCH=yes
  done
  [ "$MATCH" = yes ] || die "the .p12 certificate is not one of the certificates in profile '$P_NAME'"
  # profile purpose vs requested distribution type
  GTA="$(plutil -extract Entitlements.get-task-allow raw "$PL" 2>/dev/null || echo false)"
  HAS_DEVICES=no; plutil -extract ProvisionedDevices raw "$PL" >/dev/null 2>&1 && HAS_DEVICES=yes
  case "$GTA/$HAS_DEVICES" in true/yes) P_KIND=development ;; false/yes) P_KIND=ad-hoc ;; false/no) P_KIND=app-store ;; *) P_KIND=development ;; esac
  [ -z "$DIST_TYPE" ] || [ "$P_KIND" = "$DIST_TYPE" ] || die "profile '$P_NAME' is a $P_KIND profile but DIST_TYPE is $DIST_TYPE"
  # install, remembering only what we add
  for d in "${PROFILE_DIRS[@]}"; do
    mkdir -p "$d"; dest="$d/$P_UUID.mobileprovision"
    [ -f "$dest" ] || { cp "$f" "$dest"; echo "$dest" >> "$STATE/profiles.installed"; }
  done
  printf '%s\t%s\t%s\n' "$P_BUNDLE" "$P_NAME" "$P_KIND" >> "$STATE/profiles.map"
  COVERED+="$P_BUNDLE "
  ok "$P_NAME ($P_KIND) for $P_BUNDLE"
done
# every requested bundle id must be covered by a profile
if [ -n "${BUNDLE_ID:-}" ]; then
  for b in $(printf '%s' "$BUNDLE_ID" | tr ',' ' '); do
    case " $COVERED" in *" $b "*) ;; *) die "no provisioning profile covers bundle id '$b' (profiles cover: $COVERED)" ;; esac
  done
fi

step "Save signing context"
{
  echo "export HARNESS_SIGNING_KEYCHAIN='$KC'"
  echo "export HARNESS_SIGNING_IDENTITY='$SHA'"
  echo "export HARNESS_SIGNING_IDENTITY_NAME='$IDENTITY_NAME'"
  echo "export HARNESS_SIGNING_TEAM='$TEAM_ID'"
} > "$STATE/env.sh"
chmod 600 "$STATE/env.sh"
SETUP_OK=1
ok "context saved to $STATE (left in place for later steps)"

{
  row "Identity" "$IDENTITY_NAME"
  row "Keychain" "$KC"
  while IFS=$'\t' read -r b n k; do row "Profile" "$n ($k)"; row "  bundle id" "$b"; done < "$STATE/profiles.map"
  row "Cleanup" "run the ios-teardown step (or the VM is destroyed)"
} | box "SIGNING READY"
printf '\n%sLater steps: source %s/env.sh, then pass CODE_SIGN_IDENTITY=$HARNESS_SIGNING_IDENTITY, PROVISIONING_PROFILE_SPECIFIER=<profile name>, OTHER_CODE_SIGN_FLAGS="--keychain $HARNESS_SIGNING_KEYCHAIN" to xcodebuild.%s\n' "$C_DIM" "$STATE" "$C_OFF"
