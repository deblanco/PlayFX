#!/usr/bin/env bash
# Tests release-appstore.sh's checks without a keychain, certificates, a provisioning profile, the network or an Apple
# account, so it runs in CI: a fake `security` plays the keychain (identities, profiles, generic passwords), a fake
# `xcrun` plays altool (and records the calls) and signs packages by name only, and the app under check is a real
# one, built here with clang and signed ad hoc with the store's or the dev build's entitlements.
#
# Usage: scripts/test-release-appstore.sh
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=release-appstore.sh
source scripts/release-appstore.sh

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
failures=0
check() { # description, then a command that must succeed
  local what="$1"
  shift
  if "$@"; then echo "ok   $what"; else echo "FAIL $what" >&2; failures=$((failures + 1)); fi
}

FAKE="$TMP/fake"
mkdir -p "$TMP/bin" "$FAKE/keychain"
cat >"$TMP/bin/security" <<'EOF'
#!/usr/bin/env bash
# Fake `security`: find-identity lists $FAKE_DIR/identities (without the installer certificates under
# -p codesigning, as the real one); `find-certificate -c <name> -p` prints $FAKE_DIR/certs/<name>.pem; `cms -D -i <file>`
# prints <file>.plist; find-generic-password -s <service> prints $FAKE_DIR/keychain/<service> or fails with 44.
echo "$*" >>"$FAKE_DIR/security-calls"
case "$1" in
  find-identity)
    listing="$(cat "$FAKE_DIR/identities" 2>/dev/null)"
    [[ "$*" != *"-p codesigning"* ]] || listing="$(grep -v Installer <<<"$listing")"
    [[ -z "$listing" ]] || echo "$listing"
    echo "     $(grep -c '"' <<<"$listing") valid identities found" ;;
  find-certificate)
    while (($#)); do [[ "$1" != -c ]] || name="$2"; shift; done
    [[ -f "$FAKE_DIR/certs/$name.pem" ]] \
      || { echo "security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain." >&2; exit 44; }
    cat "$FAKE_DIR/certs/$name.pem" ;;
  cms)
    [[ -f "${*: -1}.plist" ]] || { echo "security: failed to decode message" >&2; exit 1; }
    cat "${*: -1}.plist" ;;
  find-generic-password)
    while (($#)); do [[ "$1" != -s ]] || service="$2"; shift; done
    [[ -f "$FAKE_DIR/keychain/$service" ]] \
      || { echo "security: The specified item could not be found in the keychain." >&2; exit 44; }
    cat "$FAKE_DIR/keychain/$service"
    echo ;;
  *) exit 99 ;;
esac
EOF
cat >"$TMP/bin/xcrun" <<'EOF'
#!/usr/bin/env bash
# Fake `xcrun`. altool: records its arguments and whether the --p8-file-path key existed with mode 600 during the
# call; --validate-app fails when FAKE_VALIDATE=fail, --upload-app when FAKE_UPLOAD=fail. productbuild: the real
# one; with --sign, it records the identity and packs unsigned (the fake pkgutil then vouches for the signature).
tool="$1"
shift
case "$tool" in
  altool)
    echo "$*" >>"$FAKE_DIR/altool-calls"
    key="" previous=""
    for arg in "$@"; do [[ "$previous" != --p8-file-path ]] || key="$arg"; previous="$arg"; done
    if [[ -f "$key" && "$(stat -f %Lp "$key")" == 600 ]]; then echo seen; else echo missing; fi >>"$FAKE_DIR/p8-seen"
    case "$1" in
      --validate-app)
        [[ "${FAKE_VALIDATE:-}" != fail ]] \
          || { echo '{"product-errors":[{"message":"Invalid Provisioning Profile."}]}'; exit 1; }
        echo '{"success-message":"No errors validating archive"}' ;;
      --upload-app)
        [[ "${FAKE_UPLOAD:-}" != fail ]] || { echo '{"product-errors":[{"message":"Redundant Binary Upload."}]}'; exit 1; }
        echo '{"success-message":"No errors uploading archive"}' ;;
      *) exit 98 ;;
    esac ;;
  productbuild)
    args=()
    while (($#)); do
      if [[ "$1" == --sign ]]; then echo "$2" >>"$FAKE_DIR/productbuild-signed"; shift 2; continue; fi
      args+=("$1")
      shift
    done
    exec /usr/bin/productbuild "${args[@]}" ;;
  *) exit 99 ;;
esac
EOF
cat >"$TMP/bin/pkgutil" <<'EOF'
#!/usr/bin/env bash
# Fake `pkgutil --check-signature` (FAKE_SIGNATURE=bad fails it); everything else is the real pkgutil.
if [[ "$1" == --check-signature ]]; then
  echo "$*" >>"$FAKE_DIR/pkgutil-calls"
  [[ "${FAKE_SIGNATURE:-}" != bad ]] || { echo "Status: no signature"; exit 1; }
  echo "Status: signed by a certificate trusted by macOS"
  exit 0
fi
exec /usr/sbin/pkgutil "$@"
EOF
chmod +x "$TMP/bin"/*

# Runs a command (a function of the script) under the release's `set -euo pipefail`, with the fakes first on PATH and
# leading VAR=value arguments exported: status in $rc, output in $TMP/out.
run() {
  (
    set -euo pipefail
    export PATH="$TMP/bin:$PATH" FAKE_DIR="$FAKE"
    while [[ "${1:-}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do export "${1?}"; shift; done
    "$@"
  ) >"$TMP/out" 2>&1
  rc=$?
}
out_has() { grep -qF -- "$1" "$TMP/out"; }
out_lacks() { ! grep -qF -- "$1" "$TMP/out"; }
out_is() { test "$(cat "$TMP/out")" = "$1"; }

# The keychain's identities: another team's first, so the team filter is what picks.
sha1_of() { printf '%s' "$1" | shasum -a 1 | awk '{print toupper($1)}'; }
DIST="Apple Distribution: BLANK HEXADECIMAL SL ($TEAM_ID)"
INST="Mac Installer Distribution: BLANK HEXADECIMAL SL ($TEAM_ID)"
# Apple Development certificates name the person's own ID, not the team's: the team is in the certificate's OU.
DEVID="Apple Development: Daniel B (P1ERSONAL1)"
DEVOTHER="Apple Development: Daniel B (P2ERSONAL2)"
mkdir -p "$FAKE/certs"
certificate() { # name, team (OU): a real self-signed certificate, as `security find-certificate -p` prints one
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout /dev/null -subj "/CN=$1/OU=$2/O=Some Company" \
    -out "$FAKE/certs/$1.pem" 2>/dev/null
}
certificate "$DEVID" "$TEAM_ID"
certificate "$DEVOTHER" ABCDE12345
DIST_SHA1="$(sha1_of cert-distribution)"
identities() { # lines of: certificate bytes, name
  local n=0 der name
  : >"$FAKE/identities"
  while (($#)); do
    der="$1" name="$2"
    shift 2
    n=$((n + 1))
    echo "  $n) $(sha1_of "$der") \"$name\"" >>"$FAKE/identities"
  done
}
ALL=(cert-other "Apple Distribution: Other Company (ABCDE12345)" cert-devother "$DEVOTHER" cert-distribution "$DIST"
  cert-installer "$INST" cert-development "$DEVID")

echo "Signing identities"
identities "${ALL[@]}"
run find_identity app
check "the app identity: the team's Apple Distribution" out_is "$DIST"
run find_identity installer
check "the installer identity, found without -p codesigning" out_is "$INST"
run find_identity dev
check "the dev identity: the team's Apple Development (by its certificate's OU, not its name)" out_is "$DEVID"
identities cert-other "3rd Party Mac Developer Application: BLANK HEXADECIMAL SL ($TEAM_ID)" \
  cert-x "3rd Party Mac Developer Installer: BLANK HEXADECIMAL SL ($TEAM_ID)"
run find_identity app
check "the older certificate names count too (app)" out_is "3rd Party Mac Developer Application: BLANK HEXADECIMAL SL ($TEAM_ID)"
run find_identity installer
check "  (installer)" out_is "3rd Party Mac Developer Installer: BLANK HEXADECIMAL SL ($TEAM_ID)"
identities cert-other "Apple Distribution: Other Company (ABCDE12345)" cert-development "$DEVID"
run find_identity app
check "no Apple Distribution of the team: fails" test "$rc" -ne 0
check "  saying which certificate to create, and where" out_has "no \"Apple Distribution\" certificate for team $TEAM_ID"
check "  pointing at docs/APP_STORE.md" out_has "docs/APP_STORE.md"
run find_identity installer
check "no Mac Installer Distribution: fails, naming it" bash -c "test $rc -ne 0 && grep -qF 'no \"Mac Installer Distribution\"' '$TMP/out'"
identities cert-other "Apple Distribution: Other Company (ABCDE12345)"
run find_identity dev
check "no Apple Development: ad hoc (-)" out_is -
identities cert-devother "$DEVOTHER" cert-nocert "Apple Development: No Certificate (P3ERSONAL3)"
run find_identity dev
check "only another team's Apple Development, or one without its certificate: ad hoc (-)" out_is -
rm -f "$FAKE/security-calls"
run APPSTORE_APP_IDENTITY="Apple Distribution: Someone (X)" find_identity app
check "APPSTORE_APP_IDENTITY wins, without asking the keychain" bash -c "test $rc -eq 0 && test ! -e '$FAKE/security-calls'"
check "  as given" out_is "Apple Distribution: Someone (X)"
identities "${ALL[@]}"
run identity_sha1 "$DIST"
check "the app identity's SHA-1" out_is "$DIST_SHA1"
run identity_sha1 "Apple Distribution: Nobody ($TEAM_ID)"
check "an identity that isn't there: no SHA-1, fails" test "$rc" -ne 0
RENEWED_SHA1="$(sha1_of cert-renewed)"
identities "${ALL[@]}" cert-renewed "$DIST" cert-distribution "$DIST"
run identity_sha1 "$DIST"
check "a certificate and its renewal (one name): both SHA-1s, each once" \
  test "$(cat "$TMP/out")" = "$DIST_SHA1"$'\n'"$RENEWED_SHA1"
run identity_sha1 "$(echo "$DIST_SHA1" | tr A-F a-f)"
check "a SHA-1 (APPSTORE_*_IDENTITY may be one): as is, upper case" out_is "$DIST_SHA1"
run identity_sha1 -
check "ad hoc (-): as is" out_is -

echo "Provisioning profile"
# Writes a profile <name> (its bytes are the name; the fake `security cms` decodes it to <name>.plist) from a good
# one, with python3 changes applied to the dict `p`.
profile() {
  local name="$1" change="${2:-pass}"
  echo "profile $name" >"$TMP/$name.provisionprofile"
  python3 -c '
import datetime, plistlib, sys
out, team, bundle, change = sys.argv[1:5]
p = {"Entitlements": {"com.apple.application-identifier": f"{team}.{bundle}", "com.apple.developer.team-identifier": team},
     "TeamIdentifier": [team], "Platform": ["OSX"], "ExpirationDate": datetime.datetime(2099, 1, 1),
     "DeveloperCertificates": [b"cert-other", b"cert-distribution"], "Name": "PlayFX Mac App Store"}
exec(change)
with open(out, "wb") as file:
    plistlib.dump(p, file)
' "$TMP/$name.provisionprofile.plist" "$TEAM_ID" "$STORE_BUNDLE_ID" "$change"
}
check_profile_of() { run check_profile "$TMP/$1.provisionprofile" "$STORE_BUNDLE_ID" "$TEAM_ID" "$DIST_SHA1"; }
profile good
check_profile_of good
check "a good profile passes" test "$rc" -eq 0
check "  printing only the SHA-1 to sign with" out_is "$DIST_SHA1"
run check_profile "$TMP/good.provisionprofile" "$STORE_BUNDLE_ID" "$TEAM_ID" "$RENEWED_SHA1" "$DIST_SHA1"
check "a certificate and its renewal: the one the profile holds" bash -c "test $rc -eq 0 && test \"\$(cat '$TMP/out')\" = $DIST_SHA1"
profile renewed 'p["DeveloperCertificates"] = [b"cert-renewed"]'
run check_profile "$TMP/renewed.provisionprofile" "$STORE_BUNDLE_ID" "$TEAM_ID" "$DIST_SHA1" "$RENEWED_SHA1"
check "  (the renewed one, when the profile was made with it)" bash -c "test $rc -eq 0 && test \"\$(cat '$TMP/out')\" = $RENEWED_SHA1"
profile both 'p["DeveloperCertificates"] = [b"cert-renewed", b"cert-distribution"]'
run check_profile "$TMP/both.provisionprofile" "$STORE_BUNDLE_ID" "$TEAM_ID" "$DIST_SHA1" "$RENEWED_SHA1"
check "  (one of them, when it holds both)" bash -c "test $rc -eq 0 && test \"\$(cat '$TMP/out')\" = $DIST_SHA1"
run check_profile "$TMP/good.provisionprofile" "$STORE_BUNDLE_ID" "$TEAM_ID" "$RENEWED_SHA1"
check "  and neither: fails, naming the one it lacks" \
  bash -c "test $rc -ne 0 && grep -qF 'signing certificate $RENEWED_SHA1' '$TMP/out' && ! grep -q '^$DIST_SHA1' '$TMP/out'"
run check_profile "$TMP/good.provisionprofile" "$STORE_BUNDLE_ID" "$TEAM_ID" "$(echo "$DIST_SHA1" | tr A-F a-f)"
check "  with the SHA-1 in lower case too" test "$rc" -eq 0
profile expired 'p["ExpirationDate"] = datetime.datetime(2001, 1, 1)'
check_profile_of expired
check "expired: fails, saying so" bash -c "test $rc -ne 0 && grep -q 'it expired' '$TMP/out'"
profile appid 'p["Entitlements"]["com.apple.application-identifier"] = sys.argv[2] + ".dev.deblanco.playfx"'
check_profile_of appid
check "another App ID: fails, naming both" bash -c "test $rc -ne 0 && grep -qF 'App ID $TEAM_ID.dev.deblanco.playfx, not $TEAM_ID.$STORE_BUNDLE_ID' '$TMP/out'"
profile team 'p["TeamIdentifier"] = ["ABCDE12345"]'
check_profile_of team
check "another team: fails, saying so" bash -c "test $rc -ne 0 && grep -q 'belongs to team ABCDE12345' '$TMP/out'"
profile development 'p["ProvisionedDevices"] = ["00008103-000A1B2C3D4E5F6A"]'
check_profile_of development
check "a development profile (it lists devices): fails" bash -c "test $rc -ne 0 && grep -q 'a development profile' '$TMP/out'"
profile alldevices 'p["ProvisionsAllDevices"] = True'
check_profile_of alldevices
check "one for all devices: fails" bash -c "test $rc -ne 0 && grep -q 'a development profile' '$TMP/out'"
profile certificate 'p["DeveloperCertificates"] = [b"cert-other"]'
check_profile_of certificate
check "without the signing certificate: fails, naming it" bash -c "test $rc -ne 0 && grep -qF 'signing certificate $DIST_SHA1' '$TMP/out'"
profile ios 'p["Platform"] = ["iOS"]'
check_profile_of ios
check "iOS only: fails" bash -c "test $rc -ne 0 && grep -q 'not a macOS profile' '$TMP/out'"
profile many 'p["Platform"] = ["iOS"]; p["TeamIdentifier"] = ["ABCDE12345"]'
check_profile_of many
check "several problems: each is printed" test "$(grep -c 'provisioning profile' "$TMP/out")" -eq 2
check_profile_of missing
check "no profile: fails, saying where to download it" bash -c "test $rc -ne 0 && grep -q 'download the Mac App Store Connect profile' '$TMP/out'"
echo junk >"$TMP/junk.provisionprofile"
check_profile_of junk
check "one security can't decode: fails" bash -c "test $rc -ne 0 && grep -q \"isn't a provisioning profile\" '$TMP/out'"

echo "Build number"
run APPSTORE_NOW=202612190905 build_number
check "from the clock: 202612190905 → 20261219.905" out_is 20261219.905
run APPSTORE_NOW=202612190000 build_number
check "  midnight → 20261219.0" out_is 20261219.0
run APPSTORE_NOW=202612192359 build_number
check "  23:59 → 20261219.2359" out_is 20261219.2359
run APPSTORE_NOW=202612190905 APPSTORE_BUILD=7.1.2 build_number
check "APPSTORE_BUILD wins" out_is 7.1.2
run APPSTORE_NOW=2026121909 build_number
check "a clock that isn't YYYYmmddHHMM: fails" test "$rc" -ne 0
run build_number
check "the real clock: a date and a time" bash -c "[[ \"\$(cat '$TMP/out')\" =~ ^20[0-9]{6}\\.[0-9]{1,4}$ ]]"

STATE="$TMP/state/appstore-last-build"
for bad in "" abc 1.2.3.4 20261219.123456 12345678901 1..2 .1 "1.2 " 123456789.12345.12345; do
  run check_build_number "$bad" "$STATE"
  check "a bad build number fails: '$bad'" test "$rc" -ne 0
done
run check_build_number 20261219.905 "$STATE"
check "no state (nothing uploaded yet): passes" test "$rc" -eq 0
run record_build 20261219.905 "$STATE"
check "record_build makes its folder and writes the build" test "$(cat "$STATE" 2>/dev/null)" = 20261219.905
run check_build_number 20261219.905 "$STATE"
check "equal to the last upload: fails" test "$rc" -ne 0
check "  naming both" out_has "20261219.905 isn't above the last uploaded build, 20261219.905"
run check_build_number 20261219.95 "$STATE"
check "below it (95 < 905, by number, not text): fails" test "$rc" -ne 0
run check_build_number 20261219.1000 "$STATE"
check "above it (1000 > 905, by number, not text): passes" test "$rc" -eq 0
run check_build_number 20261220 "$STATE"
check "a later day without a second part: passes" test "$rc" -eq 0
run check_build_number 20261219 "$STATE"
check "the same day without a second part (.0): fails" test "$rc" -ne 0
echo garbage >"$STATE"
run check_build_number 20261219.905 "$STATE"
check "an unreadable state: fails" test "$rc" -ne 0

echo "Entitlements and build config"
STORE_ENT="$TMP/Entitlements.appstore.plist"
python3 -c '
import plistlib, sys
team, bundle = sys.argv[2:4]
keys = ["app-sandbox", "network.client", "network.server", "device.audio-input", "device.usb"]
e = {f"com.apple.security.{key}": True for key in keys}
e["com.apple.application-identifier"] = f"{team}.{bundle}"
e["com.apple.developer.team-identifier"] = team
plistlib.dump(e, open(sys.argv[1], "wb"))
' "$STORE_ENT" "$TEAM_ID" "$STORE_BUNDLE_ID"
# Writes <out>: the store entitlements with python3 changes applied to the dict `e`.
entitlements() { python3 -c 'import plistlib, sys; e = plistlib.load(open(sys.argv[1], "rb")); exec(sys.argv[3]); plistlib.dump(e, open(sys.argv[2], "wb"))' "$STORE_ENT" "$1" "$2"; }
plist_keys() { python3 -c 'import plistlib, sys; print(" ".join(sorted(plistlib.load(open(sys.argv[1], "rb")))))' "$1"; }
run dev_entitlements "$STORE_ENT" "$TMP/dev.plist"
check "dev_entitlements passes" test "$rc" -eq 0
check "  dropping exactly application-identifier and team-identifier" test "$(plist_keys "$TMP/dev.plist")" = \
  "com.apple.security.app-sandbox com.apple.security.device.audio-input com.apple.security.device.usb com.apple.security.network.client com.apple.security.network.server"
entitlements "$TMP/nosandbox.plist" 'del e["com.apple.security.app-sandbox"]'
run dev_entitlements "$TMP/nosandbox.plist" "$TMP/dev2.plist"
check "  without the sandbox: fails" bash -c "test $rc -ne 0 && grep -q 'does not turn the App Sandbox on' '$TMP/out'"
REPO_ENT=apps/desktop/src-tauri/Entitlements.appstore.plist
run dev_entitlements "$REPO_ENT" "$TMP/repo-dev.plist"
check "the repo's $REPO_ENT makes a sandboxed dev set" test "$rc" -eq 0
check "  and has the store keys, and nothing else" test "$(plist_keys "$REPO_ENT")" = "$(plist_keys "$STORE_ENT")"
check "  for the store App ID" python3 -c 'import plistlib, sys; e = plistlib.load(open(sys.argv[1], "rb")); sys.exit(e["com.apple.application-identifier"] != sys.argv[2] + "." + sys.argv[3] or e["com.apple.developer.team-identifier"] != sys.argv[2])' "$REPO_ENT" "$TEAM_ID" "$STORE_BUNDLE_ID"

json_of() { python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1])), sort_keys=True))' "$1"; }
(cd "$TMP" && run write_build_config "$TMP/store.json" 20261219.905 store relative.provisionprofile)
check "write_build_config, store: the build number and the profile, by absolute path" test "$(json_of "$TMP/store.json")" = \
  "{\"bundle\": {\"macOS\": {\"bundleVersion\": \"20261219.905\", \"files\": {\"embedded.provisionprofile\": \"$(cd "$TMP" && pwd -P)/relative.provisionprofile\"}}}}"
run write_build_config "$TMP/dev.json" 20261219.905 dev "$TMP/dev.plist"
check "write_build_config, dev: the dev bundle ID, the build number and the dev entitlements" test "$(json_of "$TMP/dev.json")" = \
  "{\"bundle\": {\"macOS\": {\"bundleVersion\": \"20261219.905\", \"entitlements\": \"$TMP/dev.plist\"}}, \"identifier\": \"$DEV_BUNDLE_ID\"}"
run write_build_config "$TMP/x.json" 1 other "$TMP/dev.plist"
check "  an unknown mode: fails" test "$rc" -ne 0

echo "The built app"
# Real arm64 programs: a clean one, one with a string the store build must not have, and a universal one.
mkdir "$TMP/c"
echo 'int main(void) { return 0; }' >"$TMP/c/main.c"
printf '#include <stdio.h>\nint main(void) { puts("/usr/bin/osascript"); return 0; }\n' >"$TMP/c/osascript.c"
clang -arch arm64 -o "$TMP/c/clean" "$TMP/c/main.c"
clang -arch arm64 -o "$TMP/c/osascript" "$TMP/c/osascript.c"
clang -arch arm64 -arch x86_64 -o "$TMP/c/universal" "$TMP/c/main.c"
STORE_PROFILE="$TMP/good.provisionprofile"
BUILD_NO=20261219.905
# Builds and signs (ad hoc) $TMP/apps/<name>/PlayFX.app: <name> <bundle id> <build> <entitlements> <binary>
# [<profile to embed>] [<extra step run in the app before signing>]. Prints the app's path.
make_app() {
  local app="$TMP/apps/$1/PlayFX.app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp "$TMP/c/$5" "$app/Contents/MacOS/psrp-desktop"
  echo "licence text" >"$app/Contents/Resources/LICENSE"
  python3 -c 'import plistlib, sys; plistlib.dump({"CFBundleIdentifier": sys.argv[2], "CFBundleVersion": sys.argv[3],
    "CFBundleShortVersionString": "0.3.0", "CFBundleExecutable": "psrp-desktop", "CFBundlePackageType": "APPL",
    "LSMinimumSystemVersion": "13.0"}, open(sys.argv[1], "wb"))' "$app/Contents/Info.plist" "$2" "$3"
  [[ -z "${6:-}" ]] || cp "$6" "$app/Contents/embedded.provisionprofile"
  [[ -z "${7:-}" ]] || (cd "$app" && eval "$7")
  codesign -s - -f --entitlements "$4" "$app" >/dev/null 2>&1
  echo "$app"
}
store_app() { make_app "$1" "$STORE_BUNDLE_ID" "$BUILD_NO" "${2:-$STORE_ENT}" "${3:-clean}" "$STORE_PROFILE" "${4:-}"; }
check_store() { run CHECK_AUTHORITY=0 check_app "$1" store "$STORE_BUNDLE_ID" "$BUILD_NO" "$STORE_PROFILE"; }

APP_OK="$(store_app ok)"
check_store "$APP_OK"
check "a good store app passes" test "$rc" -eq 0
check "  warning that ITSAppUsesNonExemptEncryption isn't set" out_has "no ITSAppUsesNonExemptEncryption"
APP_ENC="$(store_app enc "" "" 'plutil -insert ITSAppUsesNonExemptEncryption -bool NO Contents/Info.plist')"
check_store "$APP_ENC"
check "a store app with the encryption answer passes" test "$rc" -eq 0
check "  without the warning" out_lacks "ITSAppUsesNonExemptEncryption"
run check_app "$APP_OK" store "$STORE_BUNDLE_ID" "$BUILD_NO" "$STORE_PROFILE"
check "signed ad hoc, not with Apple Distribution: fails" bash -c "test $rc -ne 0 && grep -q 'Apple Distribution certificate' '$TMP/out'"
APP_DEV="$(make_app dev "$DEV_BUNDLE_ID" "$BUILD_NO" "$TMP/dev.plist" clean)"
run check_app "$APP_DEV" dev "$DEV_BUNDLE_ID" "$BUILD_NO"
check "a good dev app passes" test "$rc" -eq 0
run check_app "$APP_OK" dev "$STORE_BUNDLE_ID" "$BUILD_NO"
check "a dev check of an app with the App ID entitlements and a profile: fails" test "$rc" -ne 0
check "  saying they need a profile" out_has "must not carry application-identifier"
check_store "$APP_DEV"
check "a store check of the dev app: fails" bash -c "test $rc -ne 0 && grep -q 'application-identifier is None' '$TMP/out'"

entitlements "$TMP/e-nosandbox.plist" 'del e["com.apple.security.app-sandbox"]'
check_store "$(store_app nosandbox "$TMP/e-nosandbox.plist")"
check "no sandbox: fails, naming it" bash -c "test $rc -ne 0 && grep -q 'com.apple.security.app-sandbox is missing' '$TMP/out'"
entitlements "$TMP/e-nousb.plist" 'e["com.apple.security.device.usb"] = False'
check_store "$(store_app nousb "$TMP/e-nousb.plist")"
check "USB off (no haptics): fails" bash -c "test $rc -ne 0 && grep -q 'device.usb is missing' '$TMP/out'"
entitlements "$TMP/e-debug.plist" 'e["com.apple.security.get-task-allow"] = True'
check_store "$(store_app debug "$TMP/e-debug.plist")"
check "get-task-allow: fails" bash -c "test $rc -ne 0 && grep -q 'get-task-allow must not ship' '$TMP/out'"
entitlements "$TMP/e-exception.plist" 'e["com.apple.security.temporary-exception.files.absolute-path.read-only"] = ["/Library/Logs/"]'
check_store "$(store_app exception "$TMP/e-exception.plist")"
check "a temporary exception: fails" bash -c "test $rc -ne 0 && grep -q 'temporary-exception.files.absolute-path.read-only must not ship' '$TMP/out'"
entitlements "$TMP/e-jit.plist" 'e["com.apple.security.cs.allow-jit"] = True'
check_store "$(store_app jit "$TMP/e-jit.plist")"
check "a hardened-runtime exception (cs.*): fails" bash -c "test $rc -ne 0 && grep -q 'cs.allow-jit must not ship' '$TMP/out'"
check_store "$(make_app bundle dev.deblanco.playfx "$BUILD_NO" "$STORE_ENT" clean "$STORE_PROFILE")"
check "another bundle ID: fails, naming it" bash -c "test $rc -ne 0 && grep -q 'bundle ID is dev.deblanco.playfx' '$TMP/out'"
check_store "$(make_app build "$STORE_BUNDLE_ID" 20261219.904 "$STORE_ENT" clean "$STORE_PROFILE")"
check "another build number: fails, naming it" bash -c "test $rc -ne 0 && grep -q 'build number is 20261219.904' '$TMP/out'"
check_store "$(make_app noprofile "$STORE_BUNDLE_ID" "$BUILD_NO" "$STORE_ENT" clean)"
check "no embedded profile: fails" bash -c "test $rc -ne 0 && grep -q \"doesn't embed the provisioning profile\" '$TMP/out'"
check_store "$(make_app otherprofile "$STORE_BUNDLE_ID" "$BUILD_NO" "$STORE_ENT" clean "$TMP/expired.provisionprofile")"
check "another profile embedded: fails" bash -c "test $rc -ne 0 && grep -q \"doesn't embed the provisioning profile\" '$TMP/out'"
run check_app "$(make_app devprofile "$DEV_BUNDLE_ID" "$BUILD_NO" "$TMP/dev.plist" clean "$STORE_PROFILE")" dev "$DEV_BUNDLE_ID" "$BUILD_NO"
check "a dev app with a profile: fails" bash -c "test $rc -ne 0 && grep -q 'must not embed a provisioning profile' '$TMP/out'"
check_store "$(store_app universal "$STORE_ENT" universal)"
check "a universal binary: fails (arm64 only)" bash -c "test $rc -ne 0 && grep -q 'not arm64 only' '$TMP/out'"
check_store "$(store_app helper "$STORE_ENT" clean 'cp Contents/MacOS/psrp-desktop Contents/MacOS/helper && codesign -s - -f Contents/MacOS/helper 2>/dev/null')"
check "a second Mach-O: fails, counting them" bash -c "test $rc -ne 0 && grep -q 'holds 2 Mach-O files' '$TMP/out'"
check_store "$(store_app osascript "$STORE_ENT" osascript)"
check "a forbidden string (osascript): fails" test "$rc" -ne 0
check "  naming it" out_has "  osascript"
APP_BROKEN="$(store_app broken)"
echo tampered >>"$APP_BROKEN/Contents/Resources/LICENSE"
check_store "$APP_BROKEN"
check "a bundle changed after signing: fails" bash -c "test $rc -ne 0 && grep -q \"isn't validly signed\" '$TMP/out'"

echo "The installer package"
mkdir -p "$TMP/pkg"
run make_pkg "$APP_OK" "$TMP/pkg/unsigned.pkg"
check "make_pkg, unsigned, on the real app: passes the Distribution checks" test "$rc" -eq 0
check "  a package that installs PlayFX.app" bash -c "/usr/sbin/pkgutil --payload-files '$TMP/pkg/unsigned.pkg' | grep -qx './PlayFX.app'"
check "  without asking for a signature check" test ! -e "$FAKE/pkgutil-calls"
run make_pkg "$APP_OK" "$TMP/pkg/signed.pkg" "$INST"
check "signed: passes" test "$rc" -eq 0
check "  signed with the installer identity" test "$(cat "$FAKE/productbuild-signed" 2>/dev/null)" = "$INST"
check "  and its signature checked" grep -q -- "--check-signature $TMP/pkg/signed.pkg" "$FAKE/pkgutil-calls"
run FAKE_SIGNATURE=bad make_pkg "$APP_OK" "$TMP/pkg/bad.pkg" "$INST"
check "a signature pkgutil refuses: fails" bash -c "test $rc -ne 0 && grep -q \"isn't validly signed\" '$TMP/out'"
run make_pkg "$TMP/apps/none/PlayFX.app" "$TMP/pkg/none.pkg"
check "no app to pack: fails" test "$rc" -ne 0

echo "App Store Connect API key"
KEYDIR="$TMP/asc"
KEY_ID=ABC123DEF4
ISSUER=57246542-96fe-1a63-e053-0824d011072a
printf -- '-----BEGIN PRIVATE KEY-----\nMIGTAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBHkwdwIBAQQgTHROWAWAYKEYTHROWAWAY\n-----END PRIVATE KEY-----\n' \
  >"$TMP/AuthKey.p8"
KEY_B64="$(base64 -i "$TMP/AuthKey.p8")"
# Runs read_asc_key into a fresh private folder (as the release makes it) and saves what it set in $TMP/asc.vars.
run_read_key() {
  rm -rf "$KEYDIR" "$FAKE/security-calls"
  (umask 077 && mkdir "$KEYDIR")
  run "$@" read_key_and_save "$KEYDIR" "$TMP/asc.vars"
}
read_key_and_save() { read_asc_key "$1" && printf '%s %s\n' "$ASC_KEY_ID" "$ASC_ISSUER" >"$2"; }
run_read_key
check "no key in the keychain: fails" test "$rc" -ne 0
check "  naming the three generic passwords" out_has "playfx-asc-api-key, playfx-asc-key-id and playfx-asc-issuer"
check "  and pointing at the setup" out_has "step 3 of the setup at the"
check "  asking for them by account playfx" grep -qx -- "find-generic-password -a playfx -s playfx-asc-api-key -w" "$FAKE/security-calls"
printf %s "$KEY_ID" >"$FAKE/keychain/playfx-asc-key-id"
printf %s "$ISSUER" >"$FAKE/keychain/playfx-asc-issuer"
run_read_key
check "the ID and issuer without the key: fails" bash -c "test $rc -ne 0 && test -z \"\$(ls '$KEYDIR')\""
printf %s "$KEY_B64" >"$FAKE/keychain/playfx-asc-api-key"
run_read_key
check "all three there: passes" test "$rc" -eq 0
check "  writing AuthKey_<ID>.p8, mode 600" test "$(stat -f %Lp "$KEYDIR/AuthKey_$KEY_ID.p8" 2>/dev/null)" = 600
check "  holding the key as it was" cmp -s "$KEYDIR/AuthKey_$KEY_ID.p8" "$TMP/AuthKey.p8"
check "  setting the key ID and issuer" test "$(cat "$TMP/asc.vars" 2>/dev/null)" = "$KEY_ID $ISSUER"
check "  printing nothing (so never the key)" out_is ""
run_read_key APPSTORE_API_KEY_ID=ENVKEY1 APPSTORE_API_ISSUER=env-issuer
check "APPSTORE_API_KEY_ID / APPSTORE_API_ISSUER win" test "$(cat "$TMP/asc.vars" 2>/dev/null)" = "ENVKEY1 env-issuer"
check "  naming the file after that ID" test -f "$KEYDIR/AuthKey_ENVKEY1.p8"
run_read_key APPSTORE_API_KEY_ID=../../evil
check "a key ID that isn't letters and digits: fails (it names a file)" bash -c "test $rc -ne 0 && test -z \"\$(ls '$KEYDIR')\""
printf %s "$(printf 'not a key' | base64)" >"$FAKE/keychain/playfx-asc-api-key"
run_read_key
check "a keychain item that isn't a .p8: fails" bash -c "test $rc -ne 0 && grep -q \"isn't a base64 .p8 key\" '$TMP/out'"
check "  leaving no file behind" test -z "$(ls "$KEYDIR")"
printf %s "$KEY_B64" >"$FAKE/keychain/playfx-asc-api-key"

echo "Upload"
UP_STATE="$TMP/upload/appstore-last-build"
run_upload() {
  rm -f "$FAKE/altool-calls" "$FAKE/p8-seen"
  run_read_key
  run "$@" upload_pkg "$TMP/pkg/signed.pkg" "$KEYDIR" "$KEY_ID" "$ISSUER" "$UP_STATE" 20261219.1000
}
altool_call() { sed -n "${1}p" "$FAKE/altool-calls"; }
run_upload FAKE_VALIDATE=fail
check "validation fails: fails" test "$rc" -ne 0
check "  showing altool's errors" out_has "Invalid Provisioning Profile."
check "  without uploading" test "$(wc -l <"$FAKE/altool-calls")" -eq 1
check "  or recording the build" test ! -e "$UP_STATE"
run_upload FAKE_UPLOAD=fail
check "the upload fails: fails" test "$rc" -ne 0
check "  without recording the build" test ! -e "$UP_STATE"
run_upload
check "validates, then uploads: passes" test "$rc" -eq 0
check "  validating first" test "$(altool_call 1)" = "--validate-app -f $TMP/pkg/signed.pkg -t macos --api-key $KEY_ID --api-issuer $ISSUER --p8-file-path $KEYDIR/AuthKey_$KEY_ID.p8 --output-format json"
check "  then uploading the same package" test "$(altool_call 2)" = "--upload-app -f $TMP/pkg/signed.pkg -t macos --api-key $KEY_ID --api-issuer $ISSUER --p8-file-path $KEYDIR/AuthKey_$KEY_ID.p8 --output-format json"
check "  the .p8 there, mode 600, during both calls" test "$(cat "$FAKE/p8-seen")" = $'seen\nseen'
check "  the key never on a command line (no --auth-string)" bash -c "! grep -q -- '--auth-string' '$FAKE/altool-calls' && ! grep -q THROWAWAY '$FAKE/altool-calls' '$TMP/out'"
check "  recording the build" test "$(cat "$UP_STATE" 2>/dev/null)" = 20261219.1000

echo "Running the dev app"
mkdir -p "$TMP/runbin" "$TMP/home"
cat >"$TMP/runbin/open" <<'EOF'
#!/usr/bin/env bash
# Fake `open -n <app>`: the app starts and logs its launch line in its container (unless FAKE_LOG=none).
echo "$*" >>"$FAKE_DIR/open-calls"
[[ "${FAKE_LOG:-}" == none ]] && exit 0
mkdir -p "$(dirname "$FAKE_LOG_FILE")"
echo "[2026-12-19][09:05:00][desktop_lib][INFO] PlayFX 0.3.0 (e038cd8, App Store) on macOS 27.2 starting" >>"$FAKE_LOG_FILE"
EOF
cat >"$TMP/runbin/pgrep" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_DIR/pgrep-calls"
echo 4242
EOF
cat >"$TMP/runbin/pkill" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_DIR/pkill-calls"
EOF
cat >"$TMP/runbin/codesign" <<'EOF'
#!/usr/bin/env bash
# Fake `codesign -d --entitlements - --xml <pid>`: the sandbox entitlement unless FAKE_SANDBOX=off.
[[ "${*: -1}" == 4242 ]] || exit 1
[[ "${FAKE_SANDBOX:-}" == off ]] && exit 0
echo '<plist><dict><key>com.apple.security.app-sandbox</key><true/></dict></plist>'
EOF
chmod +x "$TMP/runbin"/*
DEV_LOG="$TMP/home/Library/Containers/$DEV_BUNDLE_ID/Data/Library/Logs/$DEV_BUNDLE_ID/playfx.log"
run_dev() {
  rm -f "$FAKE"/{open,pgrep,pkill}-calls
  run HOME="$TMP/home" PATH="$TMP/runbin:$PATH" FAKE_LOG_FILE="$DEV_LOG" APPSTORE_RUN_WAIT=0 "$@" run_dev_app "$APP_DEV" "$DEV_BUNDLE_ID"
}
run_dev
check "it starts sandboxed: passes" test "$rc" -eq 0
check "  opened as a new instance" test "$(cat "$FAKE/open-calls")" = "-n $APP_DEV"
check "  then quit with SIGTERM, by its own path only" test "$(cat "$FAKE/pkill-calls")" = "-TERM -f $APP_DEV/Contents/MacOS/psrp-desktop"
check "  saying where its log is" out_has "its log is in its container, $DEV_LOG"
run_dev FAKE_LOG=none
check "no new launch line (an old one is there): fails" test "$rc" -ne 0
check "  saying so" out_has "no launch line in $DEV_LOG"
check "  and still quits it" test -s "$FAKE/pkill-calls"
run_dev FAKE_SANDBOX=off
check "running without the sandbox: fails" bash -c "test $rc -ne 0 && grep -q \"isn't sandboxed\" '$TMP/out'"

echo "The script"
# Runs the script itself with the fakes, the throwaway profile and state: status in $rc, output in $TMP/out. Each
# case stops before the gates and the build.
run_script() {
  run RELEASE_DIR="$TMP/release" APPSTORE_PROFILE="$STORE_PROFILE" APPSTORE_STATE="$UP_STATE" \
    APPSTORE_NOW=202612190905 "$@"
}
run_script scripts/release-appstore.sh --bogus
check "an unknown option: usage, status 2" bash -c "test $rc -eq 2 && grep -q '^Usage: scripts/release-appstore.sh' '$TMP/out'"
run_script scripts/release-appstore.sh --run
check "--run without --dev: status 2" bash -c "test $rc -eq 2 && grep -q 'go with --dev' '$TMP/out'"
identities cert-other "Apple Distribution: Other Company (ABCDE12345)"
run_script scripts/release-appstore.sh --no-upload
check "no distribution certificate: stops before the gates" bash -c "test $rc -ne 0 && grep -q 'no \"Apple Distribution\" certificate' '$TMP/out' && ! grep -q 'Tests and coverage' '$TMP/out'"
identities "${ALL[@]}"
rm -f "$FAKE/keychain/playfx-asc-api-key"
run_script scripts/release-appstore.sh
check "no API key: stops before the gates" bash -c "test $rc -ne 0 && grep -q \"API key isn't in the login keychain\" '$TMP/out' && ! grep -q 'Tests and coverage' '$TMP/out'"
run_script APPSTORE_PROFILE="$TMP/expired.provisionprofile" scripts/release-appstore.sh --no-upload
check "an expired profile: stops before the gates" bash -c "test $rc -ne 0 && grep -q 'it expired' '$TMP/out' && ! grep -q 'Tests and coverage' '$TMP/out'"
run_script APPSTORE_NOW=202612190800 scripts/release-appstore.sh --no-upload
check "a build number not above the last upload: stops before the gates" bash -c "test $rc -ne 0 && grep -q \"isn't above the last uploaded build\" '$TMP/out' && ! grep -q 'Tests and coverage' '$TMP/out'"
identities "${ALL[@]}" cert-renewed "$DIST"
run_script APPSTORE_NOW=202612190800 APPSTORE_PROFILE="$TMP/renewed.provisionprofile" scripts/release-appstore.sh --no-upload
check "a certificate and its renewal: signs by the SHA-1 of the one the profile holds" \
  bash -c "test $rc -ne 0 && grep -qF 'Signing as: $DIST ($RENEWED_SHA1)' '$TMP/out'"

if ((failures > 0)); then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo "All App Store release script checks passed."
