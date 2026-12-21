// drone-ios-sign: Harness CI plugin that signs and exports an iOS app on macOS
// from a .p12 certificate and a provisioning profile. It is a thin Go wrapper
// that validates settings and runs the embedded bash script.
package main

import (
	"context"
	_ "embed"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

//go:embed scripts/ios-sign.sh
var signScript []byte

//go:embed scripts/testflight-upload.sh
var testflightScript []byte

//go:embed scripts/ios-setup.sh
var iosSetupScript []byte

//go:embed scripts/ios-verify.sh
var iosVerifyScript []byte

//go:embed scripts/android-sign.sh
var androidScript []byte

//go:embed scripts/android-setup.sh
var androidSetupScript []byte

// Settings are read from PLUGIN_<NAME> (Drone convention) or plain <NAME>.
// ACTION selects what the plugin does: "sign" (default, iOS), "testflight" or "android-sign".
var signRequired = []string{"P12_BASE64", "P12_PASSWORD", "PROFILE_BASE64", "TEAM_ID", "BUNDLE_ID", "SCHEME", "PROJECT_DIR"}
var signOptional = []string{"DIST_TYPE", "OUTPUT_DIR", "ARCHIVE_PATH"}
var tfRequired = []string{"ASC_KEY_BASE64", "ASC_KEY_ID", "ASC_ISSUER_ID"}
var tfOptional = []string{"IPA_PATH"}
var setupRequired = []string{"P12_BASE64", "P12_PASSWORD", "PROFILE_BASE64", "TEAM_ID"}
var setupOptional = []string{"BUNDLE_ID", "DIST_TYPE"}

// ios-verify inspects a finished .ipa and needs no signing material.
var verifyRequired = []string{"IPA_PATH"}
var verifyOptional = []string{"TEAM_ID", "EXPECTED_BUNDLE_IDS"}

// android-sign needs only the artifact: the keystore comes from the inputs or from a prepared android-setup context.
var androidRequired = []string{"ARTIFACT_PATH"}
var androidOptional = []string{"ANDROID_KEYSTORE_BASE64", "ANDROID_KEYSTORE_PASSWORD", "ANDROID_KEY_ALIAS", "ANDROID_KEY_PASSWORD", "OUTPUT_DIR", "ANDROID_EXPECTED_PACKAGE", "ANDROID_EXPECTED_VERSION_CODE"}
var androidSetupRequired = []string{"ANDROID_KEYSTORE_BASE64", "ANDROID_KEYSTORE_PASSWORD", "ANDROID_KEY_ALIAS"}
var androidSetupOptional = []string{"ANDROID_KEY_PASSWORD"}

// settingsFor returns the required and optional setting names for an action.
func settingsFor(action string) (required, optional []string) {
	switch action {
	case "testflight":
		return tfRequired, tfOptional
	case "android-sign":
		return androidRequired, androidOptional
	case "ios-setup":
		return setupRequired, setupOptional
	case "ios-verify":
		return verifyRequired, verifyOptional
	case "android-setup":
		return androidSetupRequired, androidSetupOptional
	case "ios-teardown", "android-teardown":
		return nil, nil
	}
	return signRequired, signOptional
}

// resolveEnv returns env with each setting's plain name populated from
// PLUGIN_<NAME> when the plain name is unset, plus the names still missing.
func resolveEnv(env []string) (out []string, missing []string) {
	m := map[string]string{}
	for _, kv := range env {
		if k, v, ok := strings.Cut(kv, "="); ok {
			m[k] = v
		}
	}
	if m["ACTION"] == "" {
		m["ACTION"] = m["PLUGIN_ACTION"]
	}
	required, optional := settingsFor(m["ACTION"])
	for _, name := range append(append([]string{}, required...), optional...) {
		if m[name] == "" && m["PLUGIN_"+name] != "" {
			m[name] = m["PLUGIN_"+name]
		}
	}
	for _, name := range required {
		// PROJECT_DIR is only needed when the plugin builds the archive itself.
		if name == "PROJECT_DIR" && m["ARCHIVE_PATH"] != "" {
			continue
		}
		if m[name] == "" {
			missing = append(missing, name)
		}
	}
	for k, v := range m {
		out = append(out, k+"="+v)
	}
	return out, missing
}

// scriptFor picks the embedded script for an action and reports whether the
// action only works on macOS (the iOS tools exist nowhere else).
func scriptFor(action string) (body []byte, macOnly bool) {
	switch action {
	case "testflight":
		return testflightScript, true
	case "android-sign":
		return androidScript, false
	case "android-setup", "android-teardown":
		return androidSetupScript, false
	case "ios-setup", "ios-teardown":
		return iosSetupScript, true
	case "ios-verify":
		return iosVerifyScript, true
	}
	return signScript, true
}

func run(ctx context.Context, env []string) error {
	env, missing := resolveEnv(env)
	if len(missing) > 0 {
		return fmt.Errorf("missing required setting(s): %s", strings.Join(missing, ", "))
	}
	action := ""
	for _, kv := range env {
		if v, ok := strings.CutPrefix(kv, "ACTION="); ok {
			action = v
		}
	}
	body, macOnly := scriptFor(action)
	if macOnly && runtime.GOOS != "darwin" {
		return fmt.Errorf("action %q needs macOS (running on %s); use a macOS runner", action, runtime.GOOS)
	}
	dir, err := os.MkdirTemp("", "ios-sign-*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)
	script := filepath.Join(dir, "run.sh")
	if err := os.WriteFile(script, body, 0o700); err != nil {
		return err
	}
	cmd := exec.CommandContext(ctx, "bash", script)
	cmd.Env = env
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	return cmd.Run()
}

func main() {
	if err := run(context.Background(), os.Environ()); err != nil {
		fmt.Fprintln(os.Stderr, "drone-ios-sign:", err)
		os.Exit(1)
	}
}
