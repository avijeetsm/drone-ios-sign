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
| `ANDROID_EXPECTED_PACKAGE` | no | fail unless the artifact's package name matches |
| `ANDROID_EXPECTED_VERSION_CODE` | no | fail unless the artifact's versionCode matches |

The output is `<name>-signed.aab|apk`. The step verifies the signature and that the signer matches the keystore certificate. It also prints the app identity (package, versionName, versionCode) read with `aapt2` from the Android build-tools, and enforces it when the `ANDROID_EXPECTED_*` settings are set. The iOS actions are macOS-only; `build.sh` now also produces linux arm64/amd64 binaries.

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

## Android setup / teardown (`ACTION=android-setup`, `ACTION=android-teardown`)

Prepare the keystore once, use it in several later steps, then remove it. Runs on macOS and Linux (needs a JDK).

`android-setup` takes `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and optionally `ANDROID_KEY_PASSWORD`. It decodes the keystore into `~/.harness-signing/android` (outside the workspace, mode 600), checks that the alias is a private key entry, proves the key password with a test signature, checks the certificate has not expired, and leaves the context in place. `source ~/.harness-signing/android/env.sh` gives later steps `ANDROID_KEYSTORE_PATH`, `ANDROID_KEY_ALIAS`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_PASSWORD` and `ANDROID_KEYSTORE_SHA256`.

Consumers:
- **Gradle** (no change to the app's `build.gradle`): pass the AGP injected-signing properties, for example
  `env "ORG_GRADLE_PROJECT_android.injected.signing.store.password=$ANDROID_KEYSTORE_PASSWORD" ... ./gradlew bundleRelease -Pandroid.injected.signing.store.file="$ANDROID_KEYSTORE_PATH" -Pandroid.injected.signing.key.alias="$ANDROID_KEY_ALIAS"`.
  Or read `~/.harness-signing/android/signing.properties` from your own `signingConfigs`.
- **`android-sign`** with no keystore settings signs a built `.aab`/`.apk` using the prepared context.

`android-teardown` overwrites and deletes the keystore and state, and verifies they are gone.

### Verify a signed .ipa (`ACTION=ios-verify`)

Checks a finished `.ipa` no matter what built it (xcodebuild, Fastlane, this plugin). It needs no signing material, only the file.

| Setting | Required | Meaning |
|---|---|---|
| `IPA_PATH` | yes | Path or glob of the `.ipa` |
| `TEAM_ID` | no | Every bundle must be signed by this team |
| `EXPECTED_BUNDLE_IDS` | no | Comma-separated bundle ids that must all be in the `.ipa` (app, extensions, watch app) |

For the app and every `.appex` / nested `.app` it checks: strict `codesign` verification, team, the embedded profile's team and application id (wildcard profiles are matched), profile expiry, `get-task-allow` against the profile type, and that every signed entitlement is granted by the profile with the same value. The first problem fails the step with the bundle and entitlement named.

## Cleanup after a failed step

Harness v1 steps accept `if: <+Always>`. Put it on the teardown step (and any check after it) so cleanup still runs when an earlier step fails:

```yaml
- name: android teardown
  id: android_teardown
  if: <+Always>
  template:
    uses: android_teardown@1.0.0
```

Verified in Harness: setup, then a step that exits 1, then teardown with `if: <+Always>`. Teardown ran, removed the state, and the stage still ended Failed. If a pipeline omits it, destroying the VM is the fallback.

## Secrets, caches and artifacts

- Keystore and passwords come from Harness secrets, so the log masks their values. The plugin passes passwords to `keytool`, `jarsigner` and `apksigner` through environment variables, never on a command line, and never prints them.
- The keystore and `signing.properties` live in `~/.harness-signing/android` (mode 600), outside the workspace, so they are not picked up by workspace caches or by artifact globs such as `app/build/outputs/**`. Do not point a cache or artifact path at `~/.harness-signing`.
- Only the signed output in `OUTPUT_DIR` is meant to be saved as an artifact.
- Cleanup: run `android-teardown` after the last consumer. A destroyed VM removes everything too. If a step fails earlier, teardown only runs if the pipeline is set to run it anyway; on ephemeral VMs the VM teardown is the fallback.

### Which key is which
- **Upload key**: the keystore you keep. Play checks uploads against it. This is what these actions use.
- **Play App Signing key**: held by Google, used to sign what users install. It cannot be downloaded.
- **Google Play publishing credentials**: a service account for the Play API. A separate secret, not a signing key.
