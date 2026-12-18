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
