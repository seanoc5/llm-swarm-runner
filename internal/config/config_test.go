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

func TestAutoSlug(t *testing.T) {
	cases := []struct{ repo, owner, want string }{
		{"seanoc5/oconeco-ui", "", "ocui"},
		{"seanoc5/publicdocs-harvest-py", "", "phpy"},
		{"seanoc5/corpusminder", "seanoc5", "corp"},
		{"seanoc5/llm-swarm-runner-extra", "seanoc5", "lsre"},
		{"seanoc5/fand_etl", "seanoc5", "faet"},
		// foreign owner relative to default_owner keeps owner tokens so same-named repos differ
		{"acme/oconeco-ui", "seanoc5", "aoui"},
		{"SeanOC5/oconeco-ui", "seanoc5", "ocui"},
		{"just-a-name", "", "jana"},
	}
	for _, c := range cases {
		if got := AutoSlug(c.repo, c.owner); got != c.want {
			t.Errorf("AutoSlug(%q,%q) = %q, want %q", c.repo, c.owner, got, c.want)
		}
	}
}

func TestResolveSlug_Precedence(t *testing.T) {
	const repo = "seanoc5/oconeco-ui"
	if got := ResolveSlug(repo, "hostx", "repox", "seanoc5"); got != "hostx" {
		t.Errorf("host override should win, got %q", got)
	}
	if got := ResolveSlug(repo, "", "repox", "seanoc5"); got != "repox" {
		t.Errorf("repo config should beat auto, got %q", got)
	}
	if got := ResolveSlug(repo, "  ", "", "seanoc5"); got != "ocui" {
		t.Errorf("auto fallback, got %q", got)
	}
}

func TestParseConfigs_SlugFields(t *testing.T) {
	host, err := ParseHostConfig([]byte(`
host_id: h
default_owner: seanoc5
projects:
  - path: /a
    slug: pdocs
  - path: /b
`))
	if err != nil {
		t.Fatalf("host parse: %v", err)
	}
	if host.DefaultOwner != "seanoc5" || host.Projects[0].Slug != "pdocs" || host.Projects[1].Slug != "" {
		t.Errorf("host slug fields not parsed: %+v", host)
	}
	if _, err := ParseHostConfig([]byte("host_id: h\ndefault_owner: a-github-owner-name-longer-than-twelve\n")); err != nil {
		t.Errorf("long GitHub owner must be accepted: %v", err)
	}
	if _, err := ParseHostConfig([]byte("host_id: h\ndefault_owner: \"bad owner\"\n")); err == nil {
		t.Errorf("expected invalid default_owner to be rejected")
	}
	if _, err := ParseHostConfig([]byte("host_id: h\nprojects:\n  - path: /a\n    slug: \"bad slug!\"\n")); err == nil {
		t.Errorf("expected invalid host project slug to be rejected")
	}
	rc, err := ParseRepoConfig([]byte("repo: seanoc5/oconeco-ui\nslug: ou\n"), false)
	if err != nil {
		t.Fatalf("repo parse: %v", err)
	}
	if rc.Slug != "ou" {
		t.Errorf("repo slug = %q", rc.Slug)
	}
	if _, err := ParseRepoConfig([]byte("repo: seanoc5/oconeco-ui\nslug: way-too-long-slug-value\n"), false); err == nil {
		t.Errorf("expected over-long repo slug to be rejected")
	}
}

func TestParseHostConfig_ExtraMounts(t *testing.T) {
	data := t.TempDir()
	raw := "projects:\n  - path: /opt/work/x\n    extra_mounts:\n      - path: " + data + "\n    env_allow: [FAND_DB_URL]\n"
	cfg, err := ParseHostConfig([]byte(raw))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	m := cfg.Projects[0].ExtraMounts
	if len(m) != 1 || m[0].Mode != "ro" {
		t.Fatalf("mount mode should default to ro, got %+v", m)
	}
	if got := cfg.Projects[0].EnvAllow; len(got) != 1 || got[0] != "FAND_DB_URL" {
		t.Fatalf("env_allow = %v", got)
	}
}

func TestParseHostConfig_ExtraMountsRejected(t *testing.T) {
	home, _ := os.UserHomeDir()
	cases := map[string]string{
		"missing path":    "/nonexistent/swarm-1311",
		"relative":        "data/relative",
		"docker socket":   "/var/run/docker.sock",
		"run dir":         "/var/run",
		"filesystem root": "/",
		"ssh folder":      filepath.Join(home, ".ssh"),
		"whole home":      home,
	}
	for name, path := range cases {
		raw := "projects:\n  - path: /opt/work/x\n    extra_mounts:\n      - path: " + path + "\n"
		_, err := ParseHostConfig([]byte(raw))
		// Paths that do not exist on this machine are rejected as missing, which is also a pass.
		if err == nil {
			t.Errorf("%s (%s): expected rejection", name, path)
		}
	}
	raw := "projects:\n  - path: /opt/work/x\n    extra_mounts:\n      - path: " + t.TempDir() + "\n        mode: wx\n"
	if _, err := ParseHostConfig([]byte(raw)); err == nil {
		t.Error("bad mode wx: expected rejection")
	}
	if _, err := ParseHostConfig([]byte("projects:\n  - path: /opt/work/x\n    env_allow: [\"A=b\"]\n")); err == nil {
		t.Error("env_allow with a value: expected rejection")
	}
}

func TestParseHostConfig_EnvAllowRejectsReservedNames(t *testing.T) {
	for _, n := range []string{"GH_TOKEN", "GITHUB_TOKEN", "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "GIT_DIR", "DOCKER_HOST", "SSH_AUTH_SOCK", "LD_PRELOAD", "PATH", "HOME"} {
		raw := "projects:\n  - path: /opt/work/x\n    env_allow: [" + n + "]\n"
		if _, err := ParseHostConfig([]byte(raw)); err == nil {
			t.Errorf("env_allow %s: expected rejection", n)
		}
	}
}

func TestParseHostConfig_ExtraMountsRejectsColonAndMoreCredentialFiles(t *testing.T) {
	home, _ := os.UserHomeDir()
	for _, p := range []string{"/tmp/a:/etc", filepath.Join(home, ".claude.json"), filepath.Join(home, ".pgpass"), filepath.Join(home, ".config", "rclone")} {
		raw := "projects:\n  - path: /opt/work/x\n    extra_mounts:\n      - path: " + p + "\n"
		if _, err := ParseHostConfig([]byte(raw)); err == nil {
			t.Errorf("mount %s: expected rejection", p)
		}
	}
}

func TestMissingEnv(t *testing.T) {
	t.Setenv("SWARM_1311_PRESENT", "x")
	got := MissingEnv([]string{"SWARM_1311_PRESENT", "SWARM_1311_ABSENT_QQ"})
	if len(got) != 1 || got[0] != "SWARM_1311_ABSENT_QQ" {
		t.Fatalf("MissingEnv = %v", got)
	}
}
