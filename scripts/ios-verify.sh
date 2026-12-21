#!/bin/bash
# Verify a signed .ipa (ACTION=ios-verify): every .app and .appex in it, whatever built it.
# For each bundle: strict codesign verify, team, bundle id vs embedded profile, profile expiry,
# distribution type vs get-task-allow, and every signed entitlement against the profile.
# Inputs (env): IPA_PATH (required), TEAM_ID and EXPECTED_BUNDLE_IDS (comma-separated) optional.
set -Eeuo pipefail
set +x

if [ -z "${NO_COLOR:-}" ]; then
  C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'; C_CYN=$'\033[1;36m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_CYN=""; C_BLD=""; C_OFF=""
fi
STEP_NO=0; TOTAL_STEPS=3; STEP="starting"
step() { STEP_NO=$((STEP_NO + 1)); STEP="$1"; printf '%s[%d/%d]%s %s%s%s\n' "$C_CYN" "$STEP_NO" "$TOTAL_STEPS" "$C_OFF" "$C_BLD" "$STEP" "$C_OFF"; }
ok()   { printf '      %s✓%s %s\n' "$C_GRN" "$C_OFF" "$*"; }
warn() { printf '      %s!%s %s%s%s\n' "$C_YEL" "$C_OFF" "$C_YEL" "$*" "$C_OFF"; }
die()  { printf '\n%s✗ %s%s\n' "$C_RED" "$*" "$C_OFF" >&2; exit 1; }
trap 'rc=$?; printf "\n%s✗ Failed during step %d/%d: %s (exit %d)%s\n" "$C_RED" "$STEP_NO" "$TOTAL_STEPS" "$STEP" "$rc" "$C_OFF" >&2' ERR

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
TEAM_ID="${TEAM_ID:-}"; EXPECTED_BUNDLE_IDS="${EXPECTED_BUNDLE_IDS:-}"

# Top-level "key => scalar" pairs of a plist, one per line as "key<TAB>value" (arrays and dicts are listed with value "[]"/"{}").
top() { { plutil -p "$1" 2>/dev/null || true; } | sed -n 's/^  "\([^"]*\)" => \(.*\)$/\1\t\2/p' | sed -E 's/\t\[$/\t[]/; s/\t\{$/\t{}/'; }

step "Unpack the .ipa"
IPA="$(ls $IPA_PATH 2>/dev/null | head -1 || true)"
[ -n "$IPA" ] && [ -f "$IPA" ] || die "IPA_PATH '$IPA_PATH' matched no file"
unzip -q "$IPA" -d "$W/ipa" || die "could not unzip $IPA"
MAIN="$(ls -d "$W"/ipa/Payload/*.app 2>/dev/null | head -1)"
[ -n "$MAIN" ] || die "no Payload/*.app inside $(basename "$IPA")"
{ echo "$MAIN"; find "$MAIN" -type d \( -name '*.appex' -o -name '*.app' \) -not -path "$MAIN"; } > "$W/bundles"
NB="$(grep -c . "$W/bundles")"
ok "$(basename "$IPA"): $NB signed bundle(s) (app + extensions/watch apps)"

step "Verify each bundle"
FOUND=""; FAILS=0; SUMROWS=""
fail() { printf '      %s✗%s %s%s%s\n' "$C_RED" "$C_OFF" "$C_RED" "$*" "$C_OFF"; FAILS=$((FAILS+1)); }
i=0
while IFS= read -r B; do
  i=$((i+1)); NAME="$(basename "$B")"
  if ! codesign --verify --strict "$B" 2>"$W/cs.err"; then fail "$NAME: codesign verification failed: $(head -1 "$W/cs.err")"; continue; fi
  INFO="$(codesign -dvv "$B" 2>&1)"
  BID="$(printf '%s\n' "$INFO" | sed -n 's/^Identifier=//p')"; TEAM="$(printf '%s\n' "$INFO" | sed -n 's/^TeamIdentifier=//p')"
  FOUND+="$BID "
  if [ -n "$TEAM_ID" ] && [ "$TEAM" != "$TEAM_ID" ]; then fail "$NAME ($BID): signed by team $TEAM, expected $TEAM_ID"; continue; fi
  PROF="$B/embedded.mobileprovision"
  if [ ! -f "$PROF" ]; then fail "$NAME ($BID): no embedded.mobileprovision"; continue; fi
  security cms -D -i "$PROF" > "$W/prof$i.plist" 2>/dev/null || { fail "$NAME ($BID): embedded profile cannot be decoded"; continue; }
  PL="$W/prof$i.plist"
  P_NAME="$(plutil -extract Name raw "$PL")"; P_TEAM="$(plutil -extract TeamIdentifier.0 raw "$PL")"
  P_APP="$(plutil -extract Entitlements.application-identifier raw "$PL")"
  P_EXP="$(plutil -extract ExpirationDate raw "$PL" | cut -c1-10)"
  BAD=0
  [ "$P_TEAM" = "$TEAM" ] || { fail "$NAME ($BID): profile '$P_NAME' is for team $P_TEAM but the bundle is signed by $TEAM"; BAD=1; }
  case "$P_APP" in
    "$TEAM.$BID") ;;
    "$TEAM."*"*") PFX="${P_APP%\*}"; case "$TEAM.$BID" in "$PFX"*) ;; *) fail "$NAME ($BID): wildcard profile '$P_NAME' ($P_APP) does not cover this bundle id"; BAD=1 ;; esac ;;
    *) fail "$NAME ($BID): profile '$P_NAME' is for '$P_APP', not $TEAM.$BID"; BAD=1 ;;
  esac
  EXP_EPOCH="$(date -j -f %Y-%m-%d "$P_EXP" +%s 2>/dev/null || echo 9999999999)"
  [ "$EXP_EPOCH" -gt "$(date +%s)" ] || { fail "$NAME ($BID): profile '$P_NAME' expired on $P_EXP"; BAD=1; }
  # signed entitlements vs profile entitlements
  codesign -d --entitlements :- "$B" > "$W/ent$i.plist" 2>/dev/null || true
  top "$W/ent$i.plist" > "$W/ent$i.kv"; plutil -extract Entitlements xml1 -o "$W/pent$i.plist" "$PL"; top "$W/pent$i.plist" > "$W/pent$i.kv"
  MISSING=""; DIFF=""
  while IFS=$'\t' read -r K V; do
    [ -n "$K" ] || continue
    PV="$(awk -F'\t' -v k="$K" '$1==k{print $2; exit}' "$W/pent$i.kv")"
    if ! awk -F'\t' -v k="$K" '$1==k{f=1} END{exit !f}' "$W/pent$i.kv"; then
      # these are legitimately derived at signing time
      case "$K" in application-identifier|com.apple.developer.team-identifier) ;; *) MISSING+="$K " ;; esac
    elif [ "$V" != "[]" ] && [ "$V" != "{}" ] && [ "$PV" != "[]" ] && [ "$PV" != "{}" ] && [ "$V" != "$PV" ]; then
      case "$K" in application-identifier) ;; *) DIFF+="$K ($V vs profile $PV) " ;; esac
    fi
  done < "$W/ent$i.kv"
  [ -z "$MISSING" ] || { fail "$NAME ($BID): signed with entitlement(s) the profile does not grant: $MISSING"; BAD=1; }
  [ -z "$DIFF" ] || { fail "$NAME ($BID): entitlement value differs from the profile: $DIFF"; BAD=1; }
  GTA="$(awk -F'\t' '$1=="get-task-allow"{print $2; exit}' "$W/ent$i.kv")"; GTA="${GTA:-n/a}"
  HAS_DEV=no; plutil -extract ProvisionedDevices raw "$PL" >/dev/null 2>&1 && HAS_DEV=yes
  PGTA="$(plutil -extract Entitlements.get-task-allow raw "$PL" 2>/dev/null || echo false)"
  case "$PGTA/$HAS_DEV" in true/yes) KIND=development ;; false/yes) KIND=ad-hoc ;; false/no) KIND=app-store ;; *) KIND=development ;; esac
  if [ "$KIND" != development ] && [ "$GTA" = 1 ]; then fail "$NAME ($BID): get-task-allow is set in a $KIND build"; BAD=1; fi
  APS="$(awk -F'\t' '$1=="aps-environment"{gsub(/"/,"",$2); print $2; exit}' "$W/ent$i.kv")"
  if [ "$BAD" = 0 ]; then ok "$NAME  $BID  profile '$P_NAME' ($KIND), $(grep -c . "$W/ent$i.kv") entitlement(s) all granted${APS:+, aps=$APS}"; fi
  SUMROWS+="$BID ($KIND)"$'\n'
done < "$W/bundles"
[ "$FAILS" = 0 ] || die "$FAILS problem(s) found in $(basename "$IPA")"

step "Check expected bundle ids"
if [ -n "$EXPECTED_BUNDLE_IDS" ]; then
  for b in $(printf '%s' "$EXPECTED_BUNDLE_IDS" | tr ',' ' '); do
    case " $FOUND" in *" $b "*) ok "$b is in the .ipa" ;; *) die "expected bundle id '$b' is not in the .ipa (found: $FOUND)" ;; esac
  done
else
  ok "no EXPECTED_BUNDLE_IDS given, skipped (found: $FOUND)"
fi
printf '\n%s✓ %s verified: %d bundle(s)%s\n' "$C_GRN" "$(basename "$IPA")" "$NB" "$C_OFF"
