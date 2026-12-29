package config

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestParseHostConfig_ValidAndDefaults(t *testing.T) {
	raw := `
host_id: minti9
state_db: ~/data/swarm.db
admission:
  max_weight: 8.0
  nightly_test_window: "02:05-06:00"
github_app:
  app_id: 42
  private_key_path: ~/.config/swarm/github-app.pem
projects:
  - path: /opt/work/oconeco/publicdocs-harvest-py
`
	cfg, err := ParseHostConfig([]byte(raw))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cfg.HostID != "minti9" {
		t.Errorf("host_id = %q, want minti9", cfg.HostID)
	}
	if strings.HasPrefix(cfg.StateDB, "~") {
		t.Errorf("state_db ~ not expanded: %q", cfg.StateDB)
	}
	if cfg.Drivers.DefaultCoding != DriverClaude {
		t.Errorf("default_coding = %q, want claude", cfg.Drivers.DefaultCoding)
	}
	if cfg.Drivers.AgyEnabled {
		t.Errorf("agy_enabled should default false in Phases 1-2")
	}
	if cfg.Drivers.SanityCheck.Model != "claude-haiku-4-5" {
		t.Errorf("sanity check model = %q", cfg.Drivers.SanityCheck.Model)
	}
	if cfg.Drivers.AuthMode != "hybrid" || cfg.Drivers.MaxOAuthConcurrent != 2 {
		t.Errorf("unexpected auth defaults: mode=%q max=%d", cfg.Drivers.AuthMode, cfg.Drivers.MaxOAuthConcurrent)
	}
}

func TestParseHostConfig_RejectsUnknownFieldsAndBadWindow(t *testing.T) {
	cases := []struct {
		name string
		yaml string
	}{
		{
			name: "unknown_field",
			yaml: "host_id: minti9\nbogus_key: true\n",
		},
		{
			name: "bad_nightly_window",
			yaml: "host_id: minti9\nadmission:\n  nightly_test_window: '25:00-06:00'\n",
		},
		{
			name: "desk_enabled_without_url",
			yaml: "host_id: minti9\ndesk:\n  enabled: true\n",
		},
		{
			name: "duplicate_project",
			yaml: "host_id: minti9\nprojects:\n  - path: /a\n  - path: /a\n",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := ParseHostConfig([]byte(tc.yaml)); err == nil {
				t.Fatalf("expected error for %s, got nil", tc.name)
			}
		})
	}
}

func TestParseRepoConfig_C4ForcesAutomergeHighOffInPhases1And2(t *testing.T) {
	raw := `
repo: seanoc5/publicdocs-harvest-py
default_branch: main
sandbox:
  profile: no-dood
  cpus: 2
  memory: 4g
governance:
  automerge:
    low: true
    medium: false
    high: true
`
	cfg, err := ParseRepoConfig([]byte(raw), false)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cfg.Governance.Automerge.High {
		t.Fatalf("C4 violation: automerge.high must be forced false when agyEnabled=false")
	}
	if cfg.EffectiveAutomergeHigh(false) {
		t.Fatalf("EffectiveAutomergeHigh(false) must be false")
	}
	if cfg.ConfigSHA == "" {
		t.Fatalf("expected non-empty ConfigSHA")
	}

	cfgPhase3, err := ParseRepoConfig([]byte(raw), true)
	if err != nil {
		t.Fatalf("unexpected phase 3 error: %v", err)
	}
	if !cfgPhase3.EffectiveAutomergeHigh(true) {
		t.Fatalf("EffectiveAutomergeHigh(true) should honor high: true in Phase 3")
	}
}

func TestParseRepoConfig_RejectsInvalidProfilesAndDrivers(t *testing.T) {
	cases := []struct {
		name       string
		yaml       string
		agyEnabled bool
	}{
		{
			name: "unknown_sandbox_profile",
			yaml: "repo: seanoc5/foo\nsandbox:\n  profile: root-all\n",
		},
		{
			name: "unsupported_driver_codex",
			yaml: "repo: seanoc5/foo\ndriver: codex\n",
		},
		{
			name:       "agy_disabled_in_phase1",
			yaml:       "repo: seanoc5/foo\ndriver: agy\n",
			agyEnabled: false,
		},
		{
			name: "bad_repo_slug",
			yaml: "repo: not-a-slug\n",
		},
		{
			name: "unsafe_deploy_app",
			yaml: "repo: seanoc5/foo\ndeploy:\n  app: 'foo; rm -rf /'\n",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := ParseRepoConfig([]byte(tc.yaml), tc.agyEnabled); err == nil {
				t.Fatalf("expected error for %s, got nil", tc.name)
			}
		})
	}
}

func TestLoadRepoConfig_FromDisk(t *testing.T) {
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, ".swarm"), 0o755); err != nil {
		t.Fatal(err)
	}
	content := "repo: seanoc5/SAMlytics\nsandbox:\n  profile: standard\n  memory: 8g\n"
	if err := os.WriteFile(filepath.Join(dir, ".swarm", "config.yml"), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	cfg, err := LoadRepoConfig(dir, false)
	if err != nil {
		t.Fatalf("LoadRepoConfig failed: %v", err)
	}
	if cfg.Sandbox.Profile != SandboxStandard {
		t.Errorf("profile = %q, want standard", cfg.Sandbox.Profile)
	}
	if cfg.LocalPath != dir {
		t.Errorf("LocalPath = %q, want %q", cfg.LocalPath, dir)
	}
}
