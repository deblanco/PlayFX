#!/usr/bin/env bash
# Builds PlayFX's Mac App Store edition: the store feature set (no updater, no Steady Wi-Fi, MetricKit crash reports),
# sandboxed, signed with the team's Apple Distribution certificate and its provisioning profile, packed into an
# installer package signed for the store, and uploaded to App Store Connect, where it shows up in TestFlight.
# The GitHub edition is scripts/release.sh; docs/APP_STORE.md explains the two editions and the whole store side.
#
# One-time setup (docs/APP_STORE.md, "One-time setup", has every step in order):
#   1. Two certificates for the team in the login keychain (Xcode → Settings → Accounts → Manage Certificates → +):
#      "Apple Distribution" (signs the app) and "Mac Installer Distribution" (signs the .pkg). Back both up as .p12.
#   2. The explicit App ID com.blankhexadecimal.playfx and a "Mac App Store Connect" distribution provisioning
#      profile for it with the Apple Distribution certificate, downloaded to
#        ~/Library/Application Support/PlayFX-release/PlayFX_Mac_App_Store.provisionprofile
#      It expires with the certificate: renew both together.
#   3. An App Store Connect Team API key with the Developer role (App Store Connect → Users and Access →
#      Integrations → Team Keys; the .p8 downloads once), kept in the login keychain as three generic passwords
#      (account "playfx"):
#        printf 'add-generic-password -a playfx -s playfx-asc-api-key -w %s\n' "$(base64 -i AuthKey_<ID>.p8)" | security -i
#        security add-generic-password -a playfx -s playfx-asc-key-id -w <ID>
#        security add-generic-password -a playfx -s playfx-asc-issuer -w <ISSUER>
#      then delete the .p8. The key goes in as base64 on one line, through `security -i` (the shell's own printf, so
#      it's on no command line; security's -w prompt would keep only 128 characters). The notary profile in
#      release.sh holds a key too, but notarytool can't hand it back, so the store needs its own copy.
#      The upload writes the key to a private temporary folder (mode 600) for altool's --p8-file-path, and removes
#      it when the script ends. Never --auth-string: that would put the key in `ps` output.
#
# Every run checks the certificates, the profile (team, App ID, expiry, macOS, distribution, the certificate) and
# the key before the long part, then runs the same tests and coverage gates as release.sh plus the store edition's,
# builds, and checks the app it made (sandbox and entitlements, bundle ID and build number, the profile inside it,
# arm64 only, one executable, none of the strings App Review would flag). No notarization: Apple re-signs store
# builds. The build number (CFBundleVersion) is the UTC date and time, YYYYMMDD.HHMM without the HHMM's leading
# zeros (20261219.905), so it always grows; one that isn't above the last uploaded build is refused.
#
# --dev builds the same app for a local sandbox check without any distribution certificate, profile or key:
# signed with "Apple Development" (ad hoc without one), as com.blankhexadecimal.playfx.sandboxtest (its own container,
# away from TestFlight's), without the two entitlements that need a profile. Nothing is uploaded or recorded; the
# gates run only with --gates. --run then opens it, waits for its log to appear inside its sandbox container,
# checks the running process is sandboxed, quits it and prints what to check by hand. It never plays, wakes or
# pairs. The .pkg it makes is unsigned and never installed: `installer -store` would put it in /Applications,
# next to (or over) the GitHub copy.
#
# Usage: scripts/release-appstore.sh [--dev [--run] [--gates]] [--no-upload]
#   --no-upload   everything but the upload, for a dry run (the build number isn't recorded)
# Environment overrides: TEAM_ID, STORE_BUNDLE_ID, DEV_BUNDLE_ID, RELEASE_DIR, APPSTORE_PROFILE, APPSTORE_STATE (the
# last uploaded build number), APPSTORE_APP_IDENTITY / APPSTORE_INSTALLER_IDENTITY / APPSTORE_DEV_IDENTITY (else
# found in the keychain), APPSTORE_BUILD (a build number to use as is), APPSTORE_NOW (the clock, YYYYmmddHHMM UTC),
# APPSTORE_API_KEY_ID / APPSTORE_API_ISSUER (else the generic passwords above). scripts/test-release-appstore.sh
# tests every function here with a fake keychain and a fake altool.

# json_field and keep_dsym (release.sh stops at its own guard when sourced).
# shellcheck source=release.sh
source "$(dirname "${BASH_SOURCE[0]}")/release.sh"

TEAM_ID="${TEAM_ID:-K579SJ8947}" # BLANK HEXADECIMAL SL; this Mac also holds other teams' certificates
STORE_BUNDLE_ID="${STORE_BUNDLE_ID:-com.blankhexadecimal.playfx}"
DEV_BUNDLE_ID="${DEV_BUNDLE_ID:-com.blankhexadecimal.playfx.sandboxtest}"
RELEASE_DIR="${RELEASE_DIR:-$HOME/Library/Application Support/PlayFX-release}"
APPSTORE_PROFILE="${APPSTORE_PROFILE:-$RELEASE_DIR/PlayFX_Mac_App_Store.provisionprofile}"
APPSTORE_STATE="${APPSTORE_STATE:-$RELEASE_DIR/appstore-last-build}"
APPSTORE_RUN_WAIT="${APPSTORE_RUN_WAIT:-20}" # seconds --run waits for the app's log
# Tests only: an ad-hoc signed app has no Authority, so its check is turned off there.
CHECK_AUTHORITY="${CHECK_AUTHORITY:-1}"

# Whether the certificate named <name> belongs to TEAM_ID: its subject's OU. Apple Development certificates carry
# the person's own ID in their name ("Apple Development: Jane Doe (A1B2C3D4E5)"), not the team's, so the name can't
# tell; the distribution and installer ones carry the team's.
cert_in_team() {
  local subject
  subject="$(security find-certificate -c "$1" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null)" || subject=""
  [[ "$subject" =~ OU\ ?=\ ?$TEAM_ID([,/[:space:]]|$) ]]
}

# Prints the signing identity of a <kind>: `app` (Apple Distribution, or its older name), `installer` (Mac Installer
# Distribution, or its older name) or `dev` (Apple Development, else "-", ad hoc). Only the team's (TEAM_ID: in the
# name for the first two, in the certificate's OU for Apple Development). The installer certificate isn't a
# code-signing one, so it's looked for without `-p codesigning`. APPSTORE_*_IDENTITY wins when set. Fails, saying
# which certificate to create, when an app or installer one is missing.
find_identity() {
  local kind="$1" override listing pattern line name policy=(-p codesigning) what
  case "$kind" in
    app)
      override="${APPSTORE_APP_IDENTITY:-}"
      pattern="\"((Apple Distribution|3rd Party Mac Developer Application): [^\"]*\\($TEAM_ID\\))\""
      what="Apple Distribution" ;;
    installer)
      override="${APPSTORE_INSTALLER_IDENTITY:-}"
      pattern="\"((3rd Party Mac Developer Installer|Mac Installer Distribution): [^\"]*\\($TEAM_ID\\))\""
      policy=()
      what="Mac Installer Distribution" ;;
    dev)
      override="${APPSTORE_DEV_IDENTITY:-}"
      pattern="\"(Apple Development: [^\"]*)\"" ;;
    *)
      echo "release: unknown identity kind $kind" >&2
      return 1 ;;
  esac
  if [[ -n "$override" ]]; then echo "$override"; return 0; fi
  listing="$(security find-identity -v ${policy[@]+"${policy[@]}"} 2>/dev/null)" || listing=""
  while IFS= read -r line; do
    [[ "$line" =~ $pattern ]] || continue
    name="${BASH_REMATCH[1]}"
    if [[ "$kind" != dev ]] || cert_in_team "$name"; then echo "$name"; return 0; fi
  done <<<"$listing"
  if [[ "$kind" == dev ]]; then echo -; return 0; fi
  echo "release: no \"$what\" certificate for team $TEAM_ID in the keychain: create it in Xcode → Settings →" >&2
  echo "Accounts → Manage Certificates (docs/APP_STORE.md, One-time setup, Apple Developer portal, step 1)" >&2
  return 1
}

# Prints the SHA-1s (40 hex digits, upper case, one a line) of the valid identities named <name>, as `security
# find-identity -v` lists them; a SHA-1 or "-" (ad hoc) is printed as is. A certificate and its renewal have the same
# name, and while both are valid `codesign -s <name>` fails as ambiguous, so the build signs by SHA-1.
identity_sha1() {
  local name="$1" listing line sha1 found=""
  if [[ "$name" == - || "$name" =~ ^[0-9A-Fa-f]{40}$ ]]; then tr a-f A-F <<<"$name"; return 0; fi
  listing="$(security find-identity -v 2>/dev/null)" || listing=""
  while IFS= read -r line; do
    [[ "$line" == *"\"$name\""* && "$line" =~ ([0-9A-Fa-f]{40}) ]] || continue
    sha1="$(tr a-f A-F <<<"${BASH_REMATCH[1]}")"
    [[ "$found" == *"$sha1"* ]] || found+="$sha1"$'\n'
  done <<<"$listing"
  [[ -n "$found" ]] || { echo "release: \"$name\" isn't in the keychain's identities" >&2; return 1; }
  printf '%s' "$found"
}

# Checks the Mac App Store provisioning profile at <profile> is the one this build needs: for <team>.<bundle id>, of
# <team>, not expired, for macOS, a distribution profile (no device list) and holding one of the certificates whose
# SHA-1s follow (the identities of one name: a certificate and its renewal). Prints the first of them it holds, to sign
# with, or each problem it finds; a wrong profile would only fail at upload, after the long part.
check_profile() {
  local profile="$1" bundle_id="$2" team="$3" plist
  [[ -f "$profile" ]] || {
    echo "release: no provisioning profile at $profile: download the Mac App Store Connect profile there" >&2
    echo "(docs/APP_STORE.md, One-time setup, Apple Developer portal, step 3)" >&2
    return 1
  }
  plist="$(security cms -D -i "$profile" 2>/dev/null)" \
    || { echo "release: $profile isn't a provisioning profile (security cms can't read it)" >&2; return 1; }
  python3 -c '
import datetime, hashlib, plistlib, sys
path, bundle, team = sys.argv[1:4]
wanted = [sha1.upper() for sha1 in sys.argv[4:]]
try:
    profile = plistlib.loads(sys.stdin.buffer.read())
except Exception as error:
    sys.exit(f"release: {path} is not a provisioning profile ({error})")
problems = []
want = f"{team}.{bundle}"
got = profile.get("Entitlements", {}).get("com.apple.application-identifier")
if got != want:
    problems.append(f"it is for the App ID {got}, not {want}")
teams = profile.get("TeamIdentifier") or [None]
if teams[0] != team:
    problems.append(f"it belongs to team {teams[0]}, not {team}")
expires = profile.get("ExpirationDate")
now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
if not isinstance(expires, datetime.datetime) or expires.replace(tzinfo=None) <= now:
    problems.append(f"it expired ({expires}): renew it, with its certificate, in the Apple Developer portal")
platforms = profile.get("Platform", [])
if "OSX" not in platforms:
    problems.append(f"it is not a macOS profile (platforms: {platforms})")
if "ProvisionedDevices" in profile or "ProvisionsAllDevices" in profile:
    problems.append("it lists devices: a development profile, not a Mac App Store Connect one")
certificates = [hashlib.sha1(der).hexdigest().upper() for der in profile.get("DeveloperCertificates", [])]
held = [sha1 for sha1 in wanted if sha1 in certificates]
if not held:
    named = " or ".join(wanted)
    problems.append(f"it does not hold the signing certificate {named}: make it with that certificate")
for problem in problems:
    print(f"release: the provisioning profile {path}: {problem}", file=sys.stderr)
if problems:
    sys.exit(1)
print(held[0])
' "$profile" "$bundle_id" "$team" "${@:4}" <<<"$plist"
}

# Prints the build number (CFBundleVersion): APPSTORE_BUILD when set, else the UTC clock (APPSTORE_NOW, else now) as
# YYYYMMDD.HHMM with the second part's leading zeros dropped (TN2420: integers), e.g. 202612190905 → 20261219.905.
build_number() {
  local now
  if [[ -n "${APPSTORE_BUILD:-}" ]]; then echo "$APPSTORE_BUILD"; return 0; fi
  now="${APPSTORE_NOW:-$(date -u +%Y%m%d%H%M)}"
  [[ "$now" =~ ^[0-9]{12}$ ]] || { echo "release: APPSTORE_NOW must be YYYYmmddHHMM (UTC), not $now" >&2; return 1; }
  echo "${now:0:8}.$((10#${now:8:4}))"
}

# Checks <build> is a valid build number (1 to 3 dot-separated integers, at most 18 characters) and above the last
# uploaded one, kept in <state file>, compared part by part. No state file (no upload yet) passes.
check_build_number() {
  local build="$1" state="$2" last
  [[ "$build" =~ ^[0-9]{1,10}(\.[0-9]{1,5}){0,2}$ && ${#build} -le 18 ]] || {
    echo "release: the build number $build isn't 1 to 3 dot-separated numbers of at most 18 characters" >&2
    return 1
  }
  [[ -f "$state" ]] || return 0
  last="$(<"$state")"
  python3 -c '
import sys
def parts(text):
    numbers = [int(part) for part in text.split(".")]
    return numbers + [0] * (3 - len(numbers))
try:
    last = parts(sys.argv[2])
except ValueError:
    sys.exit(2)
sys.exit(0 if parts(sys.argv[1]) > last else 1)
' "$build" "$last" || {
    echo "release: the build number $build isn't above the last uploaded build, ${last:-(empty)} ($state)" >&2
    return 1
  }
}

# Records <build> in <state file> as the last uploaded build. Only after an upload went through.
record_build() {
  mkdir -p "$(dirname "$2")" && printf '%s\n' "$1" >"$2"
}

# Writes <out plist>: the store entitlements of <store plist> without the two that need a provisioning profile
# (application-identifier and team-identifier), for --dev. Fails when the result doesn't turn the sandbox on.
dev_entitlements() {
  python3 -c '
import plistlib, sys
source, out = sys.argv[1:3]
with open(source, "rb") as file:
    entitlements = plistlib.load(file)
for key in ("com.apple.application-identifier", "com.apple.developer.team-identifier"):
    entitlements.pop(key, None)
if entitlements.get("com.apple.security.app-sandbox") is not True:
    sys.exit(f"release: {source} does not turn the App Sandbox on")
with open(out, "wb") as file:
    plistlib.dump(entitlements, file)
' "$1" "$2"
}

# Writes the build's own Tauri config (<out json>), merged over tauri.appstore.conf.json: the build number and, in
# `store` mode, the provisioning profile embedded as Contents/embedded.provisionprofile; in `dev` mode, DEV_BUNDLE_ID
# and the dev entitlements. Paths are made absolute: Tauri reads them relative to src-tauri.
write_build_config() {
  python3 -c '
import json, os, sys
out, build, mode, path, dev_id = sys.argv[1:6]
path = os.path.abspath(path)
if mode == "store":
    config = {"bundle": {"macOS": {"bundleVersion": build, "files": {"embedded.provisionprofile": path}}}}
elif mode == "dev":
    config = {"identifier": dev_id, "bundle": {"macOS": {"bundleVersion": build, "entitlements": path}}}
else:
    sys.exit(f"release: unknown build mode {mode}")
with open(out, "w") as file:
    json.dump(config, file, indent=2)
    file.write("\n")
' "$1" "$2" "$3" "$4" "$DEV_BUNDLE_ID"
}

# Checks the built <app> before it's packed, in `store` or `dev` mode, for <bundle id> and <build> (and, in store
# mode, that it embeds <profile>): what App Review or the upload would otherwise reject, or what would ship broken.
# Everything is read whole before it's matched: `grep -q` on a pipe could SIGPIPE the command and fail a check that
# passed.
check_app() {
  local app="$1" mode="$2" bundle_id="$3" build="$4" profile="${5:-}" info entitlements binary archs file machos=0
  local found
  binary="$app/Contents/MacOS/psrp-desktop"
  codesign --verify --deep --strict "$app" 2>/dev/null \
    || { echo "release: $app isn't validly signed (codesign --verify --deep --strict)" >&2; return 1; }
  if [[ "$mode" == store && "$CHECK_AUTHORITY" != 0 ]]; then
    info="$(codesign -dvv "$app" 2>&1)" || info=""
    [[ "$info" == *"Authority=Apple Distribution"* || "$info" == *"Authority=3rd Party Mac Developer Application"* ]] \
      || { echo "release: $app isn't signed with an Apple Distribution certificate" >&2; return 1; }
  fi
  entitlements="$(codesign -d --entitlements - --xml "$app" 2>/dev/null)" || entitlements=""
  python3 -c '
import plistlib, sys
mode, bundle, build, team, info_path = sys.argv[1:6]
try:
    entitlements = plistlib.loads(sys.stdin.buffer.read())
except Exception:
    entitlements = {}
problems = []
for key in ("app-sandbox", "network.client", "network.server", "device.audio-input", "device.usb"):
    if entitlements.get(f"com.apple.security.{key}") is not True:
        problems.append(f"the entitlement com.apple.security.{key} is missing")
for key in entitlements:
    if key == "com.apple.security.get-task-allow" or "temporary-exception" in key or key.startswith("com.apple.security.cs."):
        problems.append(f"the entitlement {key} must not ship")
app_id = entitlements.get("com.apple.application-identifier")
team_id = entitlements.get("com.apple.developer.team-identifier")
if mode == "store":
    if app_id != f"{team}.{bundle}":
        problems.append(f"com.apple.application-identifier is {app_id}, not {team}.{bundle}")
    if team_id != team:
        problems.append(f"com.apple.developer.team-identifier is {team_id}, not {team}")
elif app_id is not None or team_id is not None:
    problems.append("a --dev build must not carry application-identifier or team-identifier (they need a profile)")
try:
    with open(info_path, "rb") as file:
        info = plistlib.load(file)
except Exception as error:
    info = {}
    problems.append(f"no readable Info.plist ({error})")
got_bundle, got_build = info.get("CFBundleIdentifier"), info.get("CFBundleVersion")
if info and got_bundle != bundle:
    problems.append(f"its bundle ID is {got_bundle}, not {bundle}")
if info and got_build != build:
    problems.append(f"its build number is {got_build}, not {build}")
if info and "ITSAppUsesNonExemptEncryption" not in info:
    print("release: warning: Info.plist has no ITSAppUsesNonExemptEncryption: App Store Connect asks about "
          "encryption for this build (docs/APP_STORE.md, Export compliance)", file=sys.stderr)
for problem in problems:
    print(f"release: {problem}", file=sys.stderr)
sys.exit(1 if problems else 0)
' "$mode" "$bundle_id" "$build" "$TEAM_ID" "$app/Contents/Info.plist" <<<"$entitlements" || return 1
  if [[ "$mode" == store ]]; then
    cmp -s "$app/Contents/embedded.provisionprofile" "$profile" \
      || { echo "release: $app doesn't embed the provisioning profile $profile" >&2; return 1; }
  elif [[ -e "$app/Contents/embedded.provisionprofile" ]]; then
    echo "release: a --dev build must not embed a provisioning profile" >&2
    return 1
  fi
  archs="$(lipo -archs "$binary" 2>/dev/null)" || archs=""
  [[ "$archs" == arm64 ]] || { echo "release: $binary is for ${archs:-no known architecture}, not arm64 only" >&2; return 1; }
  # One executable: anything else (a helper, a dylib) would need its own signature and sandbox entitlements.
  while IFS= read -r -d '' file; do
    [[ "$(file -b "$file")" != Mach-O* ]] || machos=$((machos + 1))
  done < <(find "$app" -type f -print0)
  ((machos == 1)) || { echo "release: $app holds $machos Mach-O files, not just its executable" >&2; return 1; }
  # Strings App Review reads as private API or as installing and escalating outside the store (the GitHub edition's
  # Steady Wi-Fi helper, its updater and .ips scan, malloc_logger), searched in the raw binary (what `strings -a`
  # would show, and more).
  found="$(grep -aoF -e osascript -e "administrator privileges" -e malloc_logger -e Library/Logs/DiagnosticReports \
    -e latest.json -e _setDrawsBackground -e developerExtrasEnabled -e _inspector "$binary" | sort -u)" || found=""
  [[ -z "$found" ]] || {
    echo "release: $binary contains strings the store build must not have:" >&2
    echo "$found" | sed 's/^/  /' >&2
    return 1
  }
}

# Reads the App Store Connect API key (setup step 3) into <dir>/AuthKey_<ID>.p8 (mode 600) and sets ASC_KEY_ID and
# ASC_ISSUER (APPSTORE_API_KEY_ID / APPSTORE_API_ISSUER win). The caller makes <dir> with mktemp -d and removes it
# in an EXIT trap. Never prints the key. Fails, saying how to add them, when any is missing.
read_asc_key() {
  local dir="$1" encoded
  ASC_KEY_ID="${APPSTORE_API_KEY_ID:-$(security find-generic-password -a playfx -s playfx-asc-key-id -w 2>/dev/null)}" \
    || ASC_KEY_ID=""
  ASC_ISSUER="${APPSTORE_API_ISSUER:-$(security find-generic-password -a playfx -s playfx-asc-issuer -w 2>/dev/null)}" \
    || ASC_ISSUER=""
  encoded="$(security find-generic-password -a playfx -s playfx-asc-api-key -w 2>/dev/null)" || encoded=""
  if [[ ! "$ASC_KEY_ID" =~ ^[A-Za-z0-9]+$ || ! "$ASC_ISSUER" =~ ^[A-Za-z0-9-]+$ || -z "$encoded" ]]; then
    echo "release: the App Store Connect API key isn't in the login keychain: add the generic passwords" >&2
    echo "playfx-asc-api-key, playfx-asc-key-id and playfx-asc-issuer (account playfx) as step 3 of the setup at the" >&2
    echo "top of scripts/release-appstore.sh says" >&2
    return 1
  fi
  (umask 077 && base64 -D <<<"$encoded" >"$dir/AuthKey_$ASC_KEY_ID.p8" 2>/dev/null) || true
  [[ "$(head -1 "$dir/AuthKey_$ASC_KEY_ID.p8" 2>/dev/null)" == "-----BEGIN PRIVATE KEY-----" ]] || {
    rm -f "$dir/AuthKey_$ASC_KEY_ID.p8"
    echo "release: playfx-asc-api-key in the keychain isn't a base64 .p8 key: store it again as step 3 says" >&2
    return 1
  }
}

# Packs <app> into the installer package <pkg> that the store takes (installed to /Applications), signed with
# <installer identity> when given, and checks it: the signature, and that its Distribution names the app's bundle
# ID, arm64 and /Applications.
make_pkg() {
  local app="$1" pkg="$2" identity="${3:-}" sign=() work bundle_id distribution
  [[ -z "$identity" ]] || sign=(--sign "$identity")
  rm -f "$pkg"
  xcrun productbuild --component "$app" /Applications ${sign[@]+"${sign[@]}"} "$pkg" >/dev/null 2>&1 \
    || { echo "release: productbuild couldn't pack $app" >&2; return 1; }
  if [[ -n "$identity" ]]; then
    pkgutil --check-signature "$pkg" >/dev/null 2>&1 \
      || { echo "release: $pkg isn't validly signed (pkgutil --check-signature)" >&2; return 1; }
  fi
  bundle_id="$(python3 -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb"))["CFBundleIdentifier"])' \
    "$app/Contents/Info.plist")" || return 1
  work="$(mktemp -d)"
  pkgutil --expand "$pkg" "$work/pkg" >/dev/null 2>&1 && distribution="$(<"$work/pkg/Distribution")" || distribution=""
  rm -rf "$work"
  [[ "$distribution" == *"id=\"$bundle_id\""* && "$distribution" == *'hostArchitectures="arm64"'* \
    && "$distribution" == *'customLocation="/Applications"'* ]] || {
    echo "release: $pkg's Distribution doesn't name $bundle_id, arm64 and /Applications" >&2
    return 1
  }
  echo "Package: $pkg"
}

# Validates <pkg> with App Store Connect, then uploads it, with the API key in <key dir>/AuthKey_<id>.p8, <id> and
# <issuer>; records <build> in <state file> once the upload went through. A failed validation uploads nothing and
# records nothing. The key goes by path only (--p8-file-path), never on the command line.
upload_pkg() {
  local pkg="$1" dir="$2" id="$3" issuer="$4" state="$5" build="$6" action reply
  local auth=(-t macos --api-key "$id" --api-issuer "$issuer" --p8-file-path "$dir/AuthKey_$id.p8" --output-format json)
  for action in validate upload; do
    echo "App Store Connect: $action $(basename "$pkg")…"
    # Its exit status, and no "product-errors" in its JSON (stdout and stderr together, so not parsed).
    reply="$(API_PRIVATE_KEYS_DIR="$dir" xcrun altool "--$action-app" -f "$pkg" "${auth[@]}" 2>&1)" \
      && [[ "$reply" != *'"product-errors"'* ]] || {
      echo "release: altool --$action-app failed:" >&2
      echo "$reply" >&2
      return 1
    }
  done
  record_build "$build" "$state"
  echo "Uploaded build $build."
}

# Opens the --dev <app> (bundle ID <id>) and checks it runs sandboxed: its log appears inside its container within
# APPSTORE_RUN_WAIT seconds, with a new launch line, and the running process carries the sandbox entitlement. Then
# quits it with SIGTERM. Never plays, wakes or pairs.
run_dev_app() {
  local app="$1" id="$2" log before=0 started=0 second pid entitlements
  log="$HOME/Library/Containers/$id/Data/Library/Logs/$id/playfx.log"
  [[ ! -f "$log" ]] || before="$(wc -l <"$log")"
  open -n "$app" || { echo "release: couldn't open $app" >&2; return 1; }
  # Only lines after the ones already there count: an earlier run's launch line proves nothing.
  for ((second = 0; ; second++)); do
    if [[ -f "$log" && "$(tail -n "+$((before + 1))" "$log")" == *" starting"* ]]; then started=1; break; fi
    ((second < APPSTORE_RUN_WAIT)) || break
    sleep 1
  done
  pid="$(pgrep -n -f "$app/Contents/MacOS/psrp-desktop")" || pid=""
  entitlements=""
  [[ -z "$pid" ]] || entitlements="$(codesign -d --entitlements - --xml "$pid" 2>/dev/null)" || entitlements=""
  pkill -TERM -f "$app/Contents/MacOS/psrp-desktop" || true
  ((started == 1)) \
    || { echo "release: no launch line in $log after ${APPSTORE_RUN_WAIT}s: did the sandbox stop it?" >&2; return 1; }
  [[ "$entitlements" == *com.apple.security.app-sandbox* ]] \
    || { echo "release: the running app (pid ${pid:-not found}) isn't sandboxed" >&2; return 1; }
  echo "It ran sandboxed: its log is in its container, $log"
}

# Sourced by scripts/test-release-appstore.sh for the functions above: stop here.
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
export PATH="$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin:$PATH"

usage() { echo "Usage: scripts/release-appstore.sh [--dev [--run] [--gates]] [--no-upload]"; }
MODE=store RUN=0 GATES=0 UPLOAD=1
for arg in "$@"; do
  case "$arg" in
    --dev) MODE=dev ;;
    --run) RUN=1 ;;
    --gates) GATES=1 ;;
    --no-upload) UPLOAD=0 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
if [[ "$MODE" == store ]] && ((RUN == 1 || GATES == 1)); then
  echo "release: --run and --gates go with --dev (a store build always runs the gates)" >&2
  usage >&2
  exit 2
fi
# Tauri notarizes when it finds these, and a store build must not be: Apple re-signs it.
unset APPLE_ID APPLE_PASSWORD APPLE_TEAM_ID APPLE_API_KEY APPLE_API_ISSUER APPLE_API_KEY_PATH

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
T="$ROOT/apps/desktop/src-tauri/target/appstore"
APP="$T/release/bundle/macos/PlayFX.app"
OUT="$T/release/bundle/appstore"
VERSION="$(python3 -c 'import json; print(json.load(open("apps/desktop/src-tauri/tauri.conf.json"))["version"])')"
BUILD="$(build_number)"
DSYM_RETRY=""

if [[ "$MODE" == store ]]; then
  BUNDLE_ID="$STORE_BUNDLE_ID"
  IDENTITY="$(find_identity app)"
  INSTALLER="$(find_identity installer)"
  SHA1S="$(identity_sha1 "$IDENTITY")"
  # The one the profile holds, by SHA-1: never the name, which a renewed certificate shares (see identity_sha1).
  # shellcheck disable=SC2086 # one SHA-1 a word
  SIGNING="$(check_profile "$APPSTORE_PROFILE" "$STORE_BUNDLE_ID" "$TEAM_ID" $SHA1S)"
  echo "Signing as: $IDENTITY ($SIGNING); the package as: $INSTALLER"
  # Read now so a missing key stops the release before the long part. Its folder goes with $WORK.
  if ((UPLOAD == 1)); then
    (umask 077 && mkdir "$WORK/asc")
    read_asc_key "$WORK/asc"
  fi
  check_build_number "$BUILD" "$APPSTORE_STATE"
else
  BUNDLE_ID="$DEV_BUNDLE_ID"
  IDENTITY="$(find_identity dev)"
  SIGNING="$(identity_sha1 "$IDENTITY")"
  SIGNING="${SIGNING%%$'\n'*}" # any of them: a dev build has no profile to match
  echo "Signing as: $IDENTITY ($SIGNING, a --dev build, $DEV_BUNDLE_ID)"
  check_build_number "$BUILD" "" # the format only: a dev build is never uploaded
fi
echo "Version $VERSION, build $BUILD"

if [[ "$MODE" == store || "$GATES" == 1 ]]; then
  echo "Tests and coverage (a release needs >= 80% in every package, in both editions)…"
  packages/streamcore/scripts/coverage.sh --no-parallel
  PLAYFX_APPSTORE=1 packages/streamcore/scripts/test.sh --no-parallel --filter 'PeerWifi|SecretStore|CrashDiagnostic|Bridge'
  bun run --cwd apps/desktop check
  bun run --cwd apps/desktop coverage:rust
  bun run --cwd apps/desktop coverage:rust:appstore
  echo "Coverage gates passed."
fi

if [[ "$MODE" == store ]]; then
  write_build_config "$WORK/build.json" "$BUILD" store "$APPSTORE_PROFILE"
else
  dev_entitlements apps/desktop/src-tauri/Entitlements.appstore.plist "$WORK/Entitlements.dev.plist"
  write_build_config "$WORK/build.json" "$BUILD" dev "$WORK/Entitlements.dev.plist"
fi
# Its own target folder, so the two editions' builds never overwrite each other. The --config files must come
# before the `--`, which is why this isn't `bun run desktop:appstore:build`.
CARGO_TARGET_DIR="$T" APPLE_SIGNING_IDENTITY="$SIGNING" bun run --cwd apps/desktop tauri build --bundles app \
  --features appstore --config "$ROOT/apps/desktop/src-tauri/tauri.appstore.conf.json" --config "$WORK/build.json" \
  -- --no-default-features

if [[ "$MODE" == store ]]; then
  check_app "$APP" store "$BUNDLE_ID" "$BUILD" "$APPSTORE_PROFILE"
else
  check_app "$APP" dev "$BUNDLE_ID" "$BUILD"
fi
echo "The app passed its checks: $APP"
mkdir -p "$OUT"

if [[ "$MODE" == dev ]]; then
  make_pkg "$APP" "$OUT/PlayFX_${VERSION}_${BUILD}_sandboxtest.pkg"
  echo "Not installed: \`installer -store\` would put it in /Applications, where the GitHub copy lives."
  if ((RUN == 1)); then
    run_dev_app "$APP" "$DEV_BUNDLE_ID"
    cat <<CHECKLIST

By hand, in the --dev app (open it again with: open -n "$APP"); never Play, Wake or pair here:
  - Settings › Diagnostics › Open logs folder opens ~/Library/Containers/$DEV_BUNDLE_ID/Data/Library/Logs/$DEV_BUNDLE_ID
  - the Local Network settings button opens System Settings
  - Help opens https://deblanco.github.io/PlayFX/support/
  - the Diagnostics build line says "App Store"; no Steady Wi-Fi and no update check anywhere
  - later, with the console: pairing keys land in the keychain as "PlayFX ($DEV_BUNDLE_ID)"
  - later, the hardware round: DualSense haptics over USB and Bluetooth in the sandbox
  - the crash check (docs/APP_STORE.md, Releasing): kill -SEGV the app, open it again, and within 2 minutes an
    mx-*.json report is pending in ~/Library/Containers/$DEV_BUNDLE_ID/Data/Library/Application Support/$DEV_BUNDLE_ID/reports/pending
CHECKLIST
  fi
  exit 0
fi

# The stripped binary's symbols, as release.sh keeps them (the store binary has its own UUID, so they never collide
# with the GitHub build's), plus an unzipped copy that Xcode Organizer's Spotlight lookup finds for App Store crashes.
keep_dsym "$APP/Contents/MacOS/psrp-desktop" "$T/release/psrp-desktop.dSYM" "$VERSION" "$OUT" "$RELEASE_DIR/symbols"
ORGANIZER="$RELEASE_DIR/symbols/$VERSION/appstore-$BUILD/psrp-desktop.dSYM"
rm -rf "$ORGANIZER" && mkdir -p "$(dirname "$ORGANIZER")"
ditto "$(cd "$T/release/psrp-desktop.dSYM" && pwd -P)" "$ORGANIZER"

PKG="$OUT/PlayFX_${VERSION}_${BUILD}_appstore.pkg"
make_pkg "$APP" "$PKG" "$INSTALLER"

if ((UPLOAD == 0)); then
  echo "Not uploaded (--no-upload); build $BUILD isn't recorded. Upload it by running the script again without it."
else
  upload_pkg "$PKG" "$WORK/asc" "$ASC_KEY_ID" "$ASC_ISSUER" "$APPSTORE_STATE" "$BUILD"
  rm -rf "$WORK/asc"
  cat <<NEXT

PlayFX $VERSION ($BUILD) is in App Store Connect. Next, by hand (docs/APP_STORE.md, Releasing):
  1. Wait for it to finish processing (minutes; App Store Connect emails when it's done).
  2. If TestFlight shows "Missing Compliance", answer the export compliance questions for this build.
  3. Test it from TestFlight on this Mac.
  4. Add it to the version in App Store Connect and submit it for review.
NEXT
fi
if [[ -n "$DSYM_RETRY" ]]; then
  echo "!!! The dSYM still isn't uploaded: $DSYM_RETRY" >&2
fi
