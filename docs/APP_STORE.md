# PlayFX on the Mac App Store

PlayFX ships in two editions from one code base: the free **GitHub edition** (a Developer ID-signed, notarized DMG
from [Releases](https://github.com/deblanco/PlayFX/releases), built by `scripts/release.sh`) and the paid **App
Store edition** (sandboxed, sold and updated by the Mac App Store, built by `scripts/release-appstore.sh`). This
page covers how the two differ, how the build picks one, the signing setup, and how a store release goes. The
listing itself (its texts, status and the business steps) is kept in private notes, not in this public repo.

- [The two editions](#the-two-editions)
- [How the build switch works](#how-the-build-switch-works)
- [One-time setup: Apple Developer portal](#one-time-setup-apple-developer-portal)
- [One-time setup: App Store Connect](#one-time-setup-app-store-connect)
- [App Privacy labels](#app-privacy-labels)
- [Export compliance](#export-compliance)
- [Screenshots](#screenshots)
- [Releasing](#releasing)
- [Troubleshooting](#troubleshooting)
- [Open questions](#open-questions)

## The two editions

Streaming, the picture pipeline, sound, controllers, pairing, PSN sign-in and internet play are the same code in
both. What differs:

| | GitHub edition | App Store edition |
|---|---|---|
| Bundle ID | `dev.deblanco.playfx` | `com.blankhexadecimal.playfx` (the local `--dev` build: `com.blankhexadecimal.playfx.sandboxtest`) |
| Signing | Developer ID, notarized and stapled | Apple Distribution and its provisioning profile; Apple re-signs it |
| Sandbox | No (hardened runtime, microphone entitlement) | Yes: network client and server, microphone, USB (IOHID output reports for DualSense haptics over USB and Bluetooth) |
| Updates | In the app, from GitHub Releases (Tauri's updater) | The App Store. The updater's plugin, commands, config and UI aren't in the build |
| Steady Wi-Fi | Yes (pauses AirDrop and Handoff, with the administrator password) | No: an App Store app can't run anything as root. The code is compiled out and the UI hidden; [Help](HELP.md#what-is-steady-wi-fi-and-why-does-it-ask-for-my-password) gives the manual steps |
| Crash reports | macOS's `.ips` files in `~/Library/Logs/DiagnosticReports` | MetricKit: macOS hands the app its crash diagnostics at the next launch; the same preview and consent |
| Data | `~/Library/...` | Its container, `~/Library/Containers/com.blankhexadecimal.playfx/Data/Library/...` |
| Keychain items | "PlayFX", "PlayFX — PSN" | "PlayFX (com.blankhexadecimal.playfx)", "PlayFX — PSN (com.blankhexadecimal.playfx)" |
| Help | [the site's help page](https://deblanco.github.io/PlayFX/help/) (docs/HELP.md), `?edition=github` | The same page with `?edition=app-store`: it hides HELP.md's GitHub-only parts (the downloads) and has no edition switch |
| Diagnostics line and reports | "PlayFX 0.3.0 (e038cd8)" | "PlayFX 0.3.0 (e038cd8, App Store)" |
| Architecture | arm64, macOS 13+ | arm64, macOS 13+ |

The two have different bundle IDs on purpose: with one, each installer would replace the other's copy, and they
would share the Local Network and microphone permissions, the Keychain items and the sandbox container. Both are
called PlayFX on disk, so a Mac keeps one of them in /Applications.

## How the build switch works

- **Cargo features** (`apps/desktop/src-tauri/Cargo.toml`): `default = ["github"]`, `github` brings in
  `tauri-plugin-updater`, `appstore` is empty. The store build is `--no-default-features --features appstore`.
  A `compile_error!` stops a build with both editions or neither.
- **Swift:** `build.rs` sets `PLAYFX_APPSTORE=1` for the Swift build when the `appstore` feature is on (and removes
  it otherwise). `packages/streamcore/Package.swift` turns it into the `APPSTORE` define, which compiles the Steady
  Wi-Fi pause out and picks the store Keychain names. `sc_is_app_store_build()` lets Rust check at launch that the
  two halves agree.
- **The UI** reads the edition from `app_info` (`"edition": "github" | "appStore"`, decoded with Schema) and hides
  the updater and Steady Wi-Fi in the store edition. One UI build serves both.
- **Tauri config:** `apps/desktop/src-tauri/tauri.appstore.conf.json` is merged over `tauri.conf.json` (`--config`,
  a JSON merge patch): the store bundle ID, no updater config, `Entitlements.appstore.plist`, `PrivacyInfo.xcprivacy`.
  The release script adds one more config with the build number and the provisioning profile (or, for `--dev`,
  the test bundle ID and entitlements without the two keys that need a profile).
- **Its own target folder**, `apps/desktop/src-tauri/target/appstore`, so the two editions' builds never overwrite
  each other.

Commands:

```sh
bun run desktop:appstore                      # the store edition's code in dev (not sandboxed), for UI work
bun run desktop:appstore:build                # an unsigned store-edition .app in target/appstore
bun run --cwd apps/desktop coverage:rust:appstore
PLAYFX_APPSTORE=1 packages/streamcore/scripts/test.sh --filter 'PeerWifi|SecretStore|CrashDiagnostic|Bridge'
scripts/test-release-appstore.sh              # the release script's checks, with a fake keychain and altool
```

CI runs the store edition in its own job, `appstore`: clippy and Rust coverage with the store feature, and
`scripts/test-release-appstore.sh`.

## One-time setup: Apple Developer portal

For the team BLANK HEXADECIMAL SL (`K579SJ8947`), at [developer.apple.com/account](https://developer.apple.com/account).

Done on 2026-12-19 through the API (`asc certificates create`, `asc profiles create`); these are the steps for doing
it again by hand, for instance when the certificates expire (December 2027).

1. **Certificates.** In Xcode › Settings › Accounts › (the team) › Manage Certificates › +, create an **Apple
   Distribution** certificate (signs the app) and a **Mac Installer Distribution** certificate (signs the `.pkg`).
   Both land in the login keychain. Export each, with its private key, as a `.p12` and keep it in the password
   manager: a lost private key means new certificates and a new profile. The script finds them by name and team
   (`security find-identity`); the older names "3rd Party Mac Developer Application/Installer" work too.
2. **App ID.** Certificates, Identifiers & Profiles › Identifiers › +: an explicit App ID for macOS,
   `com.blankhexadecimal.playfx`, description "PlayFX". No capabilities: the sandbox entitlements don't need any.
3. **Provisioning profile.** Profiles › +: **Mac App Store Connect** (distribution), the App ID above, the Apple
   Distribution certificate from step 1. Download it to

   ```
   ~/Library/Application Support/PlayFX-release/PlayFX_Mac_App_Store.provisionprofile
   ```

   (`APPSTORE_PROFILE` overrides the path). It expires with the certificate: renew both together, and download
   the new profile to the same path. The script checks its App ID, team, expiry, platform, that it lists no
   devices, and that it holds the certificate it signs with. A renewed certificate has the old one's name; while
   both are valid, the script signs with the one the profile holds, by its SHA-1. (The `.pkg` is still signed by
   name: if two valid Mac Installer Distribution certificates are in the keychain, delete the older one.)

## One-time setup: App Store Connect

At [appstoreconnect.apple.com](https://appstoreconnect.apple.com), as the Account Holder.

**An API key for uploads.** Users and Access › Integrations › App Store Connect API › Team Keys › +, role
**Developer**, name "PlayFX uploads". Download the `.p8` (it downloads once), note the **Key ID** and the
**Issuer ID** at the top of the page, and store all three in the login keychain (account `playfx`):

```sh
printf 'add-generic-password -a playfx -s playfx-asc-api-key -w %s\n' "$(base64 -i AuthKey_<ID>.p8)" | security -i
security add-generic-password -a playfx -s playfx-asc-key-id -w <ID>
security add-generic-password -a playfx -s playfx-asc-issuer -w <ISSUER>
```

The key goes in as one line of base64, through `security -i` with the shell's own `printf`, so it's on no
command line (security's `-w` prompt would keep only 128 characters). Check it went in whole without printing
it: `security find-generic-password -a playfx -s playfx-asc-api-key -w | base64 -D | head -1` prints
`-----BEGIN PRIVATE KEY-----`. Keep a copy of the `.p8` in the password manager, then delete the file. The
notarization profile `playfx` holds a key too, but notarytool can't hand it back, so the store needs its own.

## App Privacy labels

From `PrivacyInfo.xcprivacy` and the reports (see the [privacy policy](https://deblanco.github.io/PlayFX/privacy/)):

- **Data collected:** Diagnostics › **Crash Data**, **Performance Data** (the stats line in a report sent by hand)
  and **Other Diagnostic Data** (errors, the end of the log); Other Data › **Customer Support** (what the user
  writes in Send report…).
- For each: **not linked** to the user's identity, **not used for tracking**, purpose **App Functionality**.
- Reports only go when the user sends one or turns on "Send reports automatically"; they're scrubbed of account,
  console and network details first.
- **No tracking**, no tracking domains, no third-party SDKs. The PSN sign-in happens on Sony's own page; PlayFX
  keeps the result in the Keychain and sends it only to Sony.

## Export compliance

The facts:

- PlayFX encrypts its own traffic with the console as Remote Play requires: AES (the session and stream crypto,
  through Apple's CommonCrypto and CryptoKit), HMAC and SHA-2 from the OS, and the stream handshake's ECDH on
  secp256k1, which CryptoKit doesn't have, so it uses the vendored libsecp256k1 (not part of the OS).
- HTTPS to PSN goes through the OS (URLSession, WKWebView). The Rust side also carries rustls with ring (TLS,
  not from the OS) for the reports upload.
- No proprietary or non-standard algorithms. The encryption protects the stream and the sign-in; it isn't the
  app's purpose.

The two possible answers:

1. **Exempt** (`ITSAppUsesNonExemptEncryption` = `NO`): the encryption only serves the app's main function,
   playing a game remotely, which isn't information security (the EAR's Category 5, Part 2 notes for items whose
   primary function isn't information security, including games). No documents per build, no annual report.
2. **Standard encryption, not only the OS's** (`YES`): App Store Connect asks for the French declaration for
   France, and the US annual self-classification report to BIS is due each year by 1 February.

The answer is **exempt** (decided 2026-12-19): `ITSAppUsesNonExemptEncryption` is `false` in the shared
`apps/desktop/src-tauri/Info.plist` (harmless in the GitHub edition; a store-only Info.plist would replace the
file, not merge with it), so App Store Connect doesn't ask for each build. The release script warns if the key
goes missing.

## Screenshots

- 16:10, one of 1280×800, 1440×900, 2560×1600 or 2880×1800 pixels; 1 to 10 of them; PNG or JPEG, no transparency
  (flatten PNGs without an alpha channel).
- No PlayStation logos or button glyphs as branding, and no game footage that the user wouldn't see themselves; a
  stream of a game is the console's picture, so pick scenes the game's publisher allows in marketing, or the
  home screen, Settings and the stats line.

## Releasing

1. **Bump the version** in `apps/desktop/src-tauri/tauri.conf.json` when it's a new version for the store
   (CFBundleShortVersionString); the build number (CFBundleVersion) is new on every run by itself.
2. **A dry run**: `scripts/release-appstore.sh --no-upload`. It checks the certificates, the profile and the
   build number, runs every gate (both editions), builds into `target/appstore`, checks the app, keeps the dSYM
   and packs `target/appstore/release/bundle/appstore/PlayFX_<version>_<build>_appstore.pkg`. Nothing is uploaded
   or recorded.
3. **The sandbox check on this Mac** (no store certificate needed): `scripts/release-appstore.sh --dev --run`
   builds the same app as `com.blankhexadecimal.playfx.sandboxtest`, signed with the team's Apple Development
   certificate (picked by its OU, the team ID; ad hoc without one), opens it, waits for its log to appear inside its container, checks the process is sandboxed,
   quits it, and prints a checklist to go through by hand (logs folder, Local Network button, Help, the
   "App Store" diagnostics line). `--gates` adds the gates. It never plays, wakes or pairs.
4. **The crash check** (once, to confirm the MetricKit report's shape; no console needed). With the `--dev` app
   built:

   ```sh
   APP=apps/desktop/src-tauri/target/appstore/release/bundle/macos/PlayFX.app
   open -n "$APP"; sleep 5
   PID="$(pgrep -n -f "$APP/Contents/MacOS/psrp-desktop")"
   # Twice: Rust's stack-overflow handler takes the first SIGSEGV that isn't a real fault and only resets it.
   kill -SEGV "$PID"; sleep 1; kill -SEGV "$PID"
   sleep 30; open -n "$APP"
   # within about 2 minutes (on 2026-12-19 the diagnostic came within seconds, the pending crash 30 s later):
   ls ~/Library/Containers/com.blankhexadecimal.playfx.sandboxtest/Data/Library/Application\ Support/com.blankhexadecimal.playfx.sandboxtest/reports/pending/mx-*.json
   ```

   PlayFX then offers the crash ("PlayFX quit unexpectedly") with its preview. Don't send it from a dev build
   unless the reports channel should see it. Record the result in PLAN.md.
5. **The release**: `scripts/release-appstore.sh`. The same as the dry run, then `altool --validate-app` and
   `--upload-app` with the API key; the build number is recorded in
   `~/Library/Application Support/PlayFX-release/appstore-last-build` only after the upload went through.
6. **TestFlight**: once App Store Connect has processed the build (minutes; it e-mails), answer the export
   compliance question if TestFlight shows "Missing Compliance", then install it from the TestFlight app and try
   it (see [Troubleshooting](#troubleshooting) about the GitHub copy in /Applications).
7. **Submit by hand**: in the app's version page, pick the build, fill in what's new, and Add for Review. The
   script never submits.

The dSYM is kept as `release.sh` keeps it (`symbols/<version>/<uuid>.dSYM.zip`, uploaded to the reports repo
when its script is next to this checkout); the store binary has its own UUID, so it never collides with the
GitHub build's. An unzipped copy goes to `symbols/<version>/appstore-<build>/` too, so Xcode Organizer's crash
reports symbolicate.

## Troubleshooting

- **Error 90981, an arm64-only build refused**: Apple accepts Apple-silicon-only Mac builds for macOS 13 and
  later, but if validation refuses one, build universal: add `--target universal-apple-darwin` to the build
  command in `scripts/release-appstore.sh` (the app then lands in
  `target/appstore/universal-apple-darwin/release/bundle/macos`), and change its arm64 checks (`check_app`'s
  `lipo` and `make_pkg`'s `hostArchitectures`). StreamCore must then build and pass its tests for x86_64 too.
- **"Missing Compliance"** in TestFlight: the build waits for the export compliance answer, which happens only
  when `ITSAppUsesNonExemptEncryption` is missing from Info.plist (see [Export compliance](#export-compliance)).
  Answer it in the build's page, or `asc builds update --build-id <id> --uses-non-exempt-encryption=false`.
- **An expired profile** (the script says "it expired"): renew the Apple Distribution certificate if it expired
  too, make a new Mac App Store Connect profile with it, and download it to the same path.
- **Never `installer -store`** the `.pkg` on a Mac whose /Applications holds the GitHub copy: it installs
  `/Applications/PlayFX.app` too. Test the store build through TestFlight, and before installing from TestFlight
  or the App Store on such a Mac, move the GitHub copy to `~/Applications` (or delete it).
- **App Review objects to the transparent window (guideline 2.5.1)**: wry sets `drawsBackground = NO` on the web
  view through key-value coding, so the native Metal view shows under the web UI. There's no public API for that
  on macOS 13. The options: a native in-stream HUD, so nothing HTML sits over the video and the web view needs no
  transparency while streaming; or SwiftUI's `webViewContentBackground(.hidden)` once macOS 26 is the minimum.
  The release script already refuses `_setDrawsBackground`, `developerExtrasEnabled` and `_inspector` in the
  binary.
- **The upload fails with an authentication error**: check the three keychain items (step 2 of the App Store
  Connect setup) and that the key wasn't revoked. The script never puts the key on a command line, so `ps` shows
  only its path.

## Open questions

1. **Steady Wi-Fi's replacement**: whether the store edition should show the manual AirDrop and Handoff tips when
   it sees AWDL stalls (left out for now; the Help page has them).
2. **Bluetooth haptics in the sandbox**: `com.apple.security.device.usb` should cover IOHID output reports over
   USB and Bluetooth. Add `com.apple.security.device.bluetooth` only if the hardware round shows Bluetooth haptics
   failing in the sandbox.
