# drone-ios-sign

Harness CI plugin (macOS binary) that signs and exports an iOS app from a `.p12` certificate and a provisioning profile.
Build: `./build.sh` -> `dist/drone-ios-sign-darwin-{arm64,amd64}.zst`.

Settings (env `PLUGIN_<NAME>` or `<NAME>`): `P12_BASE64`, `P12_PASSWORD`, `PROFILE_BASE64`, `TEAM_ID`, `BUNDLE_ID`, `SCHEME`, `PROJECT_DIR` (required); `DIST_TYPE` (app-store|ad-hoc|development), `OUTPUT_DIR`, `ARCHIVE_PATH` (optional; re-sign a prebuilt unsigned .xcarchive instead of building, then `PROJECT_DIR` is not needed).
