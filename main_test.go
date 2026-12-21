package main

import (
	"slices"
	"strings"
	"testing"
)

func TestResolveEnvMapsPluginPrefix(t *testing.T) {
	out, missing := resolveEnv([]string{
		"PLUGIN_P12_BASE64=abc", "P12_PASSWORD=pw", "PLUGIN_PROFILE_BASE64=prof",
		"PLUGIN_TEAM_ID=T", "BUNDLE_ID=b", "SCHEME=s", "PROJECT_DIR=ios",
	})
	if len(missing) != 0 {
		t.Fatalf("unexpected missing: %v", missing)
	}
	for _, want := range []string{"P12_BASE64=abc", "PROFILE_BASE64=prof", "TEAM_ID=T", "P12_PASSWORD=pw"} {
		if !slices.Contains(out, want) {
			t.Errorf("env missing %q", want)
		}
	}
}

func TestPlainNameWinsOverPluginPrefix(t *testing.T) {
	out, _ := resolveEnv([]string{"TEAM_ID=plain", "PLUGIN_TEAM_ID=prefixed"})
	if !slices.Contains(out, "TEAM_ID=plain") {
		t.Errorf("plain name should win: %v", out)
	}
}

func TestMissingRequiredReported(t *testing.T) {
	_, missing := resolveEnv([]string{"PLUGIN_TEAM_ID=T"})
	for _, n := range []string{"P12_BASE64", "P12_PASSWORD", "PROFILE_BASE64", "BUNDLE_ID", "SCHEME", "PROJECT_DIR"} {
		if !slices.Contains(missing, n) {
			t.Errorf("%s should be reported missing", n)
		}
	}
	if slices.Contains(missing, "TEAM_ID") {
		t.Error("TEAM_ID is set")
	}
}

func TestValueWithEqualsSignPreserved(t *testing.T) {
	out, _ := resolveEnv([]string{"PLUGIN_P12_BASE64=YWJj==", "P12_PASSWORD=a=b"})
	if !slices.Contains(out, "P12_BASE64=YWJj==") || !slices.Contains(out, "P12_PASSWORD=a=b") {
		t.Errorf("value with '=' mangled: %v", out)
	}
}

func TestScriptEmbedded(t *testing.T) {
	if !strings.HasPrefix(string(signScript), "#!/bin/bash") {
		t.Error("embedded script missing")
	}
}

func TestProjectDirNotRequiredWithArchivePath(t *testing.T) {
	base := []string{"P12_BASE64=a", "P12_PASSWORD=b", "PROFILE_BASE64=c", "TEAM_ID=d", "BUNDLE_ID=e", "SCHEME=f"}
	if _, missing := resolveEnv(base); len(missing) != 1 || missing[0] != "PROJECT_DIR" {
		t.Fatalf("expected PROJECT_DIR missing, got %v", missing)
	}
	if _, missing := resolveEnv(append(base, "ARCHIVE_PATH=x.xcarchive")); len(missing) != 0 {
		t.Fatalf("expected nothing missing, got %v", missing)
	}
}

func TestTestflightActionSettings(t *testing.T) {
	out, missing := resolveEnv([]string{"PLUGIN_ACTION=testflight", "PLUGIN_ASC_KEY_ID=K"})
	if !slices.Contains(out, "ASC_KEY_ID=K") || !slices.Contains(out, "ACTION=testflight") {
		t.Errorf("env not mapped: %v", out)
	}
	for _, n := range []string{"ASC_KEY_BASE64", "ASC_ISSUER_ID"} {
		if !slices.Contains(missing, n) {
			t.Errorf("%s should be missing", n)
		}
	}
	if slices.Contains(missing, "P12_BASE64") {
		t.Error("sign settings must not be required for testflight")
	}
}

func TestTestflightScriptEmbedded(t *testing.T) {
	if !strings.HasPrefix(string(testflightScript), "#!/bin/bash") {
		t.Error("testflight script missing")
	}
}

func TestAndroidActionSettings(t *testing.T) {
	out, missing := resolveEnv([]string{"PLUGIN_ACTION=android-sign", "PLUGIN_ANDROID_KEY_ALIAS=upload"})
	if !slices.Contains(out, "ANDROID_KEY_ALIAS=upload") {
		t.Errorf("env not mapped: %v", out)
	}
	// the keystore may come from a prepared context, so only the artifact is required
	if !slices.Equal(missing, []string{"ARTIFACT_PATH"}) {
		t.Errorf("only ARTIFACT_PATH should be missing, got %v", missing)
	}
}

func TestAndroidSetupAndTeardownSettings(t *testing.T) {
	_, missing := resolveEnv([]string{"ACTION=android-setup"})
	for _, n := range []string{"ANDROID_KEYSTORE_BASE64", "ANDROID_KEYSTORE_PASSWORD", "ANDROID_KEY_ALIAS"} {
		if !slices.Contains(missing, n) {
			t.Errorf("%s should be required for android-setup", n)
		}
	}
	if _, missing := resolveEnv([]string{"ACTION=android-teardown"}); len(missing) != 0 {
		t.Errorf("android-teardown needs no settings, got %v", missing)
	}
	for _, a := range []string{"android-setup", "android-teardown"} {
		if b, mac := scriptFor(a); mac || !strings.Contains(string(b), "android-teardown") {
			t.Errorf("%s must use the portable android setup script", a)
		}
	}
}

func TestScriptForAction(t *testing.T) {
	if b, mac := scriptFor("android-sign"); mac || !strings.HasPrefix(string(b), "#!/bin/bash") {
		t.Error("android-sign must be an embedded script that runs off macOS")
	}
	for _, a := range []string{"", "sign", "testflight"} {
		if _, mac := scriptFor(a); !mac {
			t.Errorf("%q should be macOS-only", a)
		}
	}
}

func TestIosSetupAndTeardownSettings(t *testing.T) {
	_, missing := resolveEnv([]string{"ACTION=ios-setup"})
	for _, n := range []string{"P12_BASE64", "P12_PASSWORD", "PROFILE_BASE64", "TEAM_ID"} {
		if !slices.Contains(missing, n) {
			t.Errorf("%s should be required for ios-setup", n)
		}
	}
	if slices.Contains(missing, "BUNDLE_ID") || slices.Contains(missing, "SCHEME") {
		t.Error("BUNDLE_ID/SCHEME must not be required for ios-setup")
	}
	if _, missing := resolveEnv([]string{"ACTION=ios-teardown"}); len(missing) != 0 {
		t.Errorf("ios-teardown needs no settings, got %v", missing)
	}
	for _, a := range []string{"ios-setup", "ios-teardown"} {
		if b, mac := scriptFor(a); !mac || !strings.Contains(string(b), "ios-teardown") {
			t.Errorf("%s should map to the macOS-only setup script", a)
		}
	}
}

func TestIosVerifySettings(t *testing.T) {
	_, missing := resolveEnv([]string{"ACTION=ios-verify"})
	if len(missing) != 1 || missing[0] != "IPA_PATH" {
		t.Errorf("ios-verify should require only IPA_PATH, got %v", missing)
	}
	if b, mac := scriptFor("ios-verify"); !mac || !strings.Contains(string(b), "EXPECTED_BUNDLE_IDS") {
		t.Error("ios-verify should map to the macOS-only verify script")
	}
}
