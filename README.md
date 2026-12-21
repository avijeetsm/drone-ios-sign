# drone-ios-sign

Harness CI plugin (macOS binary) that signs and exports an iOS app from a `.p12` certificate and a provisioning profile.
Build: `./build.sh` -> `dist/drone-ios-sign-darwin-{arm64,amd64}.zst`.

Settings (env `PLUGIN_<NAME>` or `<NAME>`): `P12_BASE64`, `P12_PASSWORD`, `PROFILE_BASE64`, `TEAM_ID`, `BUNDLE_ID`, `SCHEME`, `PROJECT_DIR` (required); `DIST_TYPE` (app-store|ad-hoc|development), `OUTPUT_DIR`, `ARCHIVE_PATH` (optional; re-sign a prebuilt unsigned .xcarchive instead of building, then `PROJECT_DIR` is not needed).

## TestFlight upload (`ACTION=testflight`)

Set `ACTION=testflight` to upload a signed `.ipa` to App Store Connect instead of signing.

| Setting | Required | Description |
|---|---|---|
| `ASC_KEY_BASE64` | yes | App Store Connect API key (`.p8`), base64-encoded |
| `ASC_KEY_ID` | yes | API key id |
| `ASC_ISSUER_ID` | yes | API issuer id |
| `IPA_PATH` | no | `.ipa` to upload; defaults to the newest `ios-sign-out/*.ipa` |

The build number (`CFBundleVersion`) must be higher than any build already uploaded for that version.

## Android signing (`ACTION=android-sign`)

Signs a prebuilt `.aab` (jarsigner) or `.apk` (zipalign + apksigner) with a keystore. Runs on macOS and Linux; needs a JDK (and the Android build-tools for APKs).

| Setting | Required | Notes |
|---|---|---|
| `ANDROID_KEYSTORE_BASE64` | yes | base64 of the `.jks`/`.p12` keystore (secret) |
| `ANDROID_KEYSTORE_PASSWORD` | yes | secret |
| `ANDROID_KEY_ALIAS` | yes | |
| `ANDROID_KEY_PASSWORD` | no | defaults to the keystore password |
| `ARTIFACT_PATH` | yes | file or glob, e.g. `app/build/outputs/bundle/release/*.aab` |
| `OUTPUT_DIR` | no | default `android-sign-out/` |

The output is `<name>-signed.aab|apk`. The step verifies the signature and that the signer matches the keystore certificate. The iOS actions are macOS-only; `build.sh` now also produces linux arm64/amd64 binaries.

## iOS setup / teardown (`ACTION=ios-setup`, `ACTION=ios-teardown`)

`ios-setup` imports the `.p12` into a dedicated keychain and installs one or more provisioning profiles, then **leaves them in place** for later steps (`xcodebuild`, fastlane). `ios-teardown` removes only what setup installed and verifies it is gone. Use these instead of `sign` when your own build steps do the signing. macOS only.

| Setting (setup) | Required | Notes |
|---|---|---|
| `P12_BASE64`, `P12_PASSWORD` | yes | certificate with private key |
| `PROFILE_BASE64` | yes | one profile, or several separated by commas |
| `TEAM_ID` | yes | |
| `BUNDLE_ID` | no | one or more (comma-separated); each must be covered by a profile |
| `DIST_TYPE` | no | `development`, `ad-hoc` or `app-store`; profiles must match |

Validated before anything is built: P12 password and private key, certificate present in each profile, team, profile expiry (fails if expired, warns within 30 days), profile type vs `DIST_TYPE`, bundle id coverage. A failed setup rolls back what it created. State lives in `~/.harness-signing/ios` (outside the workspace); `source ~/.harness-signing/ios/env.sh` exports `HARNESS_SIGNING_KEYCHAIN`, `HARNESS_SIGNING_IDENTITY` (SHA-1) and `HARNESS_SIGNING_IDENTITY_NAME`. Pre-existing keychains and profiles are never modified or removed.
