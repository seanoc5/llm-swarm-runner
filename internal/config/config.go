// Package config loads and validates the two typed YAML files that replace
// the legacy 81-env-var configuration:
//   - ~/.config/swarm/host.yml       (HostConfig)
//   - <repo>/.swarm/config.yml       (RepoConfig)
package config

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"gopkg.in/yaml.v3"
)

// SandboxProfile enumerates the three explicit isolation profiles (ADR 0010 / C2).
type SandboxProfile string

const (
	// SandboxStandard mounts /var/run/docker.sock for Testcontainers.
	// Security tier: accident prevention only (host-root-equivalent socket).
	SandboxStandard SandboxProfile = "standard"
	// SandboxNoDooD omits /var/run/docker.sock. Real host & cross-repo containment.
	SandboxNoDooD SandboxProfile = "no-dood"
	// SandboxNoNet omits /var/run/docker.sock and uses --network none.
	SandboxNoNet SandboxProfile = "no-net"
)

// DriverName enumerates supported LLM worker drivers in v1.
type DriverName string

const (
	DriverClaude DriverName = "claude"
	DriverAgy    DriverName = "agy"
)

var (
	hhmmRangeRe = regexp.MustCompile(`^([01][0-9]|2[0-3]):[0-5][0-9]-([01][0-9]|2[0-3]):[0-5][0-9]$`)
	slugRe      = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,11}$`)
	ownerRe     = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9-]{0,38}$`)
	repoSlugRe  = regexp.MustCompile(`^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$`)
	envNameRe   = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)
	memoryRe    = regexp.MustCompile(`^[0-9]+[kmgKMG]?$`)
)

// HostConfig represents ~/.config/swarm/host.yml.
type HostConfig struct {
	HostID       string          `yaml:"host_id"`
	StateDB      string          `yaml:"state_db"`
	SocketPath   string          `yaml:"socket_path"`
	WorktreeRoot string          `yaml:"worktree_root"`
	RunnerRoot   string          `yaml:"runner_root"`
	Admission    AdmissionConfig `yaml:"admission"`
	GitHubApp    GitHubAppConfig `yaml:"github_app"`
	Desk         DeskConfig      `yaml:"desk"`
	Drivers      DriversConfig   `yaml:"drivers"`
	Projects     []ProjectRef    `yaml:"projects"`
	// DefaultOwner is the GitHub owner whose repos are the "home" repos. Used only for
	// the auto-slug: repos under it derive from the bare repo name; others include the owner.
	DefaultOwner string `yaml:"default_owner"`

	// ConfigPath is the absolute path host.yml was loaded from ("" when parsed from
	// bytes). Not serialized; used to keep host.yml itself out of worker mounts.
	ConfigPath string `yaml:"-"`
}

// ProtectedPaths lists swarmd's own files that no worker mount may be, be inside, or
// contain (#1311): the GitHub App private key, the state database (and its WAL/SHM
// sidecars), the control socket and host.yml. Taken from the loaded config, never
// hard-coded, so a relocated state dir is covered too.
func (c *HostConfig) ProtectedPaths() []string {
	var out []string
	add := func(p string) {
		if strings.TrimSpace(p) != "" {
			out = append(out, p)
		}
	}
	add(c.GitHubApp.PrivateKeyPath)
	add(c.StateDB)
	if c.StateDB != "" {
		add(c.StateDB + "-wal")
		add(c.StateDB + "-shm")
	}
	add(c.SocketPath)
	add(c.ConfigPath)
	return out
}

type AdmissionConfig struct {
	MaxWeight         float64 `yaml:"max_weight"`
	MaxLoad1          string  `yaml:"max_load1"` // "auto" or float string
	MinMemAvailMB     int     `yaml:"min_mem_avail_mb"`
	SpawnStaggerSecs  int     `yaml:"spawn_stagger_secs"`
	NightlyTestWindow string  `yaml:"nightly_test_window"`
}

type GitHubAppConfig struct {
	AppID          int64  `yaml:"app_id"`
	InstallationID int64  `yaml:"installation_id"`
	PrivateKeyPath string `yaml:"private_key_path"`
	BotLogin       string `yaml:"bot_login"`
	APIBaseURL     string `yaml:"api_base_url"` // defaults to https://api.github.com
}

type DeskConfig struct {
	Enabled          bool   `yaml:"enabled"`
	URL              string `yaml:"url"`
	TokenEnv         string `yaml:"token_env"`
	SyncIntervalSecs int    `yaml:"sync_interval_secs"`
}

type DriversConfig struct {
	DefaultCoding      DriverName        `yaml:"default_coding"`
	DefaultOps         DriverName        `yaml:"default_ops"`
	AgyEnabled         bool              `yaml:"agy_enabled"`          // Phase 3 flag; false in Phases 1-2 (C4)
	AuthMode           string            `yaml:"auth_mode"`            // hybrid (default) | api | oauth
	APIKeyEnv          string            `yaml:"api_key_env"`          // defaults to ANTHROPIC_API_KEY
	MaxOAuthConcurrent int               `yaml:"max_oauth_concurrent"` // cap for manual OAuth runs in hybrid mode (default 2)
	SanityCheck        SanityCheckConfig `yaml:"sanity_check"`
	Review             ReviewDrivers     `yaml:"review"`
}

type SanityCheckConfig struct {
	Driver       DriverName `yaml:"driver"`
	Model        string     `yaml:"model"`
	MaxBudgetUSD float64    `yaml:"max_budget_usd"`
	TimeoutSecs  int        `yaml:"timeout_secs"`
}

type ReviewDrivers struct {
	Primary   ModelSpec `yaml:"primary"`
	Secondary ModelSpec `yaml:"secondary"`
}

type ModelSpec struct {
	Driver DriverName `yaml:"driver"`
	Model  string     `yaml:"model"`
}

type ProjectRef struct {
	Path string `yaml:"path"`
	// Slug overrides the repo's own slug (and the auto-slug) for display. Host wins over repo.
	Slug string `yaml:"slug"`
	// ExtraMounts are additional host paths bind-mounted into this project's
	// worker containers (#1311). Host-only: paths differ per machine, so they
	// never live in the committed repo config.
	ExtraMounts []ExtraMount `yaml:"extra_mounts"`
	// EnvAllow lists environment variable NAMES forwarded from swarmd's own
	// environment into worker containers. Values are passed by name, never
	// written to host.yml, logs or docker arguments (#1311).
	EnvAllow []string `yaml:"env_allow"`
}

// ExtraMount is one operator-declared bind mount. Mode is "ro" (default) or "rw".
// The container path equals the host path, matching the worktree convention.
type ExtraMount struct {
	Path string `yaml:"path"`
	Mode string `yaml:"mode"`
}

// RepoConfig represents <repo>/.swarm/config.yml (committed to the repository).
type RepoConfig struct {
	Repo           string           `yaml:"repo"`
	Slug           string           `yaml:"slug"` // optional compact display name (see ResolveSlug)
	DefaultBranch  string           `yaml:"default_branch"`
	Driver         DriverName       `yaml:"driver"`
	Model          string           `yaml:"model"`
	MaxBudgetUSD   float64          `yaml:"max_budget_usd"`
	ResourceWeight float64          `yaml:"resource_weight"`
	MaxWorkers     int              `yaml:"max_workers"`
	Sandbox        SandboxConfig    `yaml:"sandbox"`
	Verify         VerifyConfig     `yaml:"verify"`
	Queue          QueueConfig      `yaml:"queue"`
	Governance     GovernanceConfig `yaml:"governance"`
	Deploy         DeployConfig     `yaml:"deploy"`

	// Runtime metadata populated by LoadRepoConfig (not serialized).
	LocalPath string `yaml:"-"`
	ConfigSHA string `yaml:"-"`
	// ExtraMounts and EnvAllow are copied from the matching host.yml project
	// entry by the daemon at startup (see ProjectRef).
	ExtraMounts []ExtraMount `yaml:"-"`
	EnvAllow    []string     `yaml:"-"`
	// ProtectedPaths is HostConfig.ProtectedPaths(), carried so the sandbox can
	// re-check mounts against swarmd's own files at launch.
	ProtectedPaths []string `yaml:"-"`
}

type SandboxConfig struct {
	Profile      SandboxProfile `yaml:"profile"`
	Image        string         `yaml:"image"`
	CPUs         int            `yaml:"cpus"`
	Memory       string         `yaml:"memory"`
	GradleLimits bool           `yaml:"gradle_limits"`
	ReapHook     string         `yaml:"reap_hook"`
}

type VerifyConfig struct {
	Cmd         string `yaml:"cmd"`
	TimeoutSecs int    `yaml:"timeout_secs"`
	RetryOnFail int    `yaml:"retry_on_fail"`
}

type QueueConfig struct {
	OwnerLabels         []string `yaml:"owner_labels"`
	StopLabels          []string `yaml:"stop_labels"`
	NightWindow         string   `yaml:"night_window"`
	NightIssueCap       int      `yaml:"night_issue_cap"`
	NightEligibleLabels []string `yaml:"night_eligible_labels"`
	FollowupDailyCap    int      `yaml:"followup_daily_cap"`
	// UnattendedOAuth lets this repo's unattended (background) workers run on the
	// subscription sign-in when no API key is configured. Off by default: turning
	// unattended work on for a repo is the operator's decision.
	UnattendedOAuth bool `yaml:"unattended_oauth"`
	// MaxUnattendedOAuth caps concurrent unattended subscription runs for this repo
	// (default 1 when UnattendedOAuth is on). They also count against the host-wide
	// drivers.max_oauth_concurrent cap.
	MaxUnattendedOAuth int `yaml:"max_unattended_oauth"`
}

// EffectiveMaxUnattendedOAuth returns the per-repo unattended subscription cap (default 1).
func (q QueueConfig) EffectiveMaxUnattendedOAuth() int {
	if q.MaxUnattendedOAuth <= 0 {
		return 1
	}
	return q.MaxUnattendedOAuth
}

type GovernanceConfig struct {
	Automerge            AutomergeConfig `yaml:"automerge"`
	RiskFloor            RiskFloorConfig `yaml:"risk_floor"`
	MigrationGate        bool            `yaml:"migration_gate"`
	RebasedGreenShortcut bool            `yaml:"rebased_green_shortcut"`
	// AdoptForeignPRs opts in to swarmd opening merge decisions for PRs it did not create
	// (author is not the swarm bot and no worker run produced them). Default false (issue #1310).
	AdoptForeignPRs bool `yaml:"adopt_foreign_prs"`
}

type AutomergeConfig struct {
	Low    bool `yaml:"low"`
	Medium bool `yaml:"medium"`
	High   bool `yaml:"high"`
}

type RiskFloorConfig struct {
	MaxLines            int      `yaml:"max_lines"`
	ExtraProtectedPaths []string `yaml:"extra_protected_paths"`
}

type DeployConfig struct {
	App                  string `yaml:"app"`
	DevAuto              bool   `yaml:"dev_auto"`
	ProdRequiresApproval bool   `yaml:"prod_requires_approval"`
	DeployScript         string `yaml:"deploy_script"`
}

// EffectiveAutomergeHigh enforces ADR 0010 / C4: high-risk auto-merge is forced
// OFF in code during Phases 1-2 whenever the secondary agy driver is unavailable.
func (r *RepoConfig) EffectiveAutomergeHigh(agyEnabled bool) bool {
	if !agyEnabled {
		return false
	}
	return r.Governance.Automerge.High
}

// LoadHostConfig parses, applies defaults, expands paths, and validates host.yml.
func LoadHostConfig(path string) (*HostConfig, error) {
	data, err := os.ReadFile(expandHome(path))
	if err != nil {
		return nil, fmt.Errorf("read host config %s: %w", path, err)
	}
	abs, err := filepath.Abs(expandHome(path))
	if err != nil {
		abs = expandHome(path)
	}
	return parseHostConfig(data, abs)
}

// ParseHostConfig parses raw YAML bytes into a validated HostConfig.
func ParseHostConfig(data []byte) (*HostConfig, error) {
	return parseHostConfig(data, "")
}

func parseHostConfig(data []byte, configPath string) (*HostConfig, error) {
	var cfg HostConfig
	dec := yaml.NewDecoder(bytes.NewReader(data))
	dec.KnownFields(true)
	if err := dec.Decode(&cfg); err != nil {
		return nil, fmt.Errorf("parse host config: %w", err)
	}
	cfg.ConfigPath = configPath
	cfg.applyDefaults()
	if err := cfg.Validate(); err != nil {
		return nil, err
	}
	return &cfg, nil
}

func (c *HostConfig) applyDefaults() {
	if c.HostID == "" {
		if h, err := os.Hostname(); err == nil && h != "" {
			c.HostID = h
		} else {
			c.HostID = "localhost"
		}
	}
	if c.StateDB == "" {
		c.StateDB = "~/.local/share/swarmd/swarm.db"
	}
	if c.SocketPath == "" {
		c.SocketPath = "~/.local/share/swarmd/swarmd.sock"
	}
	if c.WorktreeRoot == "" {
		c.WorktreeRoot = "/opt/work/.swarm-worktrees"
	}
	c.StateDB = expandHome(c.StateDB)
	c.SocketPath = expandHome(c.SocketPath)
	c.WorktreeRoot = expandHome(c.WorktreeRoot)
	if c.RunnerRoot != "" {
		c.RunnerRoot = expandHome(c.RunnerRoot)
	}
	if c.GitHubApp.PrivateKeyPath != "" {
		c.GitHubApp.PrivateKeyPath = expandHome(c.GitHubApp.PrivateKeyPath)
	}
	if c.GitHubApp.BotLogin == "" {
		c.GitHubApp.BotLogin = "swarm-runner[bot]"
	}
	if c.GitHubApp.APIBaseURL == "" {
		c.GitHubApp.APIBaseURL = "https://api.github.com"
	}
	if c.Admission.MaxWeight <= 0 {
		c.Admission.MaxWeight = 8.0
	}
	if c.Admission.MaxLoad1 == "" {
		c.Admission.MaxLoad1 = "auto"
	}
	if c.Admission.MinMemAvailMB <= 0 {
		c.Admission.MinMemAvailMB = 16384
	}
	if c.Admission.SpawnStaggerSecs <= 0 {
		c.Admission.SpawnStaggerSecs = 45
	}
	if c.Desk.SyncIntervalSecs <= 0 {
		c.Desk.SyncIntervalSecs = 5
	}
	if c.Drivers.DefaultCoding == "" {
		c.Drivers.DefaultCoding = DriverClaude
	}
	if c.Drivers.DefaultOps == "" {
		c.Drivers.DefaultOps = DriverAgy
	}
	if c.Drivers.AuthMode == "" {
		c.Drivers.AuthMode = "hybrid"
	}
	if c.Drivers.APIKeyEnv == "" {
		c.Drivers.APIKeyEnv = "ANTHROPIC_API_KEY"
	}
	if c.Drivers.MaxOAuthConcurrent <= 0 {
		c.Drivers.MaxOAuthConcurrent = 2
	}
	if c.Drivers.SanityCheck.Driver == "" {
		c.Drivers.SanityCheck.Driver = DriverClaude
	}
	if c.Drivers.SanityCheck.Model == "" {
		c.Drivers.SanityCheck.Model = "claude-haiku-4-5"
	}
	if c.Drivers.SanityCheck.MaxBudgetUSD <= 0 {
		c.Drivers.SanityCheck.MaxBudgetUSD = 0.05
	}
	if c.Drivers.SanityCheck.TimeoutSecs <= 0 {
		c.Drivers.SanityCheck.TimeoutSecs = 60
	}
	if c.Drivers.Review.Primary.Driver == "" {
		c.Drivers.Review.Primary = ModelSpec{Driver: DriverClaude, Model: "claude-sonnet-5-5"}
	}
	for i := range c.Projects {
		c.Projects[i].Path = expandHome(c.Projects[i].Path)
		for j := range c.Projects[i].ExtraMounts {
			m := &c.Projects[i].ExtraMounts[j]
			m.Path = expandHome(m.Path)
			if m.Mode == "" {
				m.Mode = "ro"
			}
		}
	}
}

// Validate checks host configuration invariants.
func (c *HostConfig) Validate() error {
	var errs []string
	if strings.TrimSpace(c.HostID) == "" {
		errs = append(errs, "host_id is required")
	}
	if c.Admission.MaxWeight <= 0 {
		errs = append(errs, "admission.max_weight must be > 0")
	}
	if c.Admission.NightlyTestWindow != "" && !hhmmRangeRe.MatchString(c.Admission.NightlyTestWindow) {
		errs = append(errs, fmt.Sprintf("admission.nightly_test_window %q must be HH:MM-HH:MM", c.Admission.NightlyTestWindow))
	}
	if err := validateDriver(c.Drivers.DefaultCoding); err != nil {
		errs = append(errs, "drivers.default_coding: "+err.Error())
	}
	if err := validateDriver(c.Drivers.DefaultOps); err != nil {
		errs = append(errs, "drivers.default_ops: "+err.Error())
	}
	if err := validateDriver(c.Drivers.SanityCheck.Driver); err != nil {
		errs = append(errs, "drivers.sanity_check.driver: "+err.Error())
	}
	switch c.Drivers.AuthMode {
	case "hybrid", "api", "oauth":
	default:
		errs = append(errs, fmt.Sprintf("drivers.auth_mode %q must be hybrid, api, or oauth", c.Drivers.AuthMode))
	}
	if c.Desk.Enabled && strings.TrimSpace(c.Desk.URL) == "" {
		errs = append(errs, "desk.url is required when desk.enabled is true")
	}
	if c.DefaultOwner != "" && !ownerRe.MatchString(c.DefaultOwner) {
		errs = append(errs, fmt.Sprintf("default_owner %q must be a GitHub owner name (up to 39 chars: letters, digits, hyphen)", c.DefaultOwner))
	}
	seen := make(map[string]struct{}, len(c.Projects))
	for i, p := range c.Projects {
		if p.Slug != "" && !slugRe.MatchString(p.Slug) {
			errs = append(errs, fmt.Sprintf("projects[%d].slug %q must match %s", i, p.Slug, slugRe))
		}
		if strings.TrimSpace(p.Path) == "" {
			errs = append(errs, fmt.Sprintf("projects[%d].path is empty", i))
			continue
		}
		if _, dup := seen[p.Path]; dup {
			errs = append(errs, fmt.Sprintf("duplicate project path %q", p.Path))
		}
		seen[p.Path] = struct{}{}
		for _, e := range ValidateExtraMounts(p.ExtraMounts, c.ProtectedPaths()) {
			errs = append(errs, fmt.Sprintf("projects[%d].extra_mounts: %s", i, e))
		}
		for _, e := range ValidateEnvAllow(p.EnvAllow) {
			errs = append(errs, fmt.Sprintf("projects[%d].%s", i, e))
		}
	}
	if len(errs) > 0 {
		return errors.New("invalid host config: " + strings.Join(errs, "; "))
	}
	return nil
}

// LoadRepoConfig loads <repoPath>/.swarm/config.yml and computes its SHA-256.
func LoadRepoConfig(repoPath string, agyEnabled bool) (*RepoConfig, error) {
	absPath, err := filepath.Abs(expandHome(repoPath))
	if err != nil {
		return nil, fmt.Errorf("resolve repo path %s: %w", repoPath, err)
	}
	cfgPath := filepath.Join(absPath, ".swarm", "config.yml")
	data, err := os.ReadFile(cfgPath)
	if err != nil {
		return nil, fmt.Errorf("read repo config %s: %w", cfgPath, err)
	}
	cfg, err := ParseRepoConfig(data, agyEnabled)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", cfgPath, err)
	}
	cfg.LocalPath = absPath
	return cfg, nil
}

// ParseRepoConfig parses raw YAML bytes into a validated RepoConfig.
// When agyEnabled is false (Phases 1-2, ADR 0010 / C4), automerge.high is
// forced false and driver: agy is rejected.
func ParseRepoConfig(data []byte, agyEnabled bool) (*RepoConfig, error) {
	var cfg RepoConfig
	dec := yaml.NewDecoder(bytes.NewReader(data))
	dec.KnownFields(true)
	if err := dec.Decode(&cfg); err != nil {
		return nil, fmt.Errorf("parse repo config: %w", err)
	}
	sum := sha256.Sum256(data)
	cfg.ConfigSHA = hex.EncodeToString(sum[:])
	cfg.applyDefaults(agyEnabled)
	if err := cfg.Validate(agyEnabled); err != nil {
		return nil, err
	}
	return &cfg, nil
}

func (r *RepoConfig) applyDefaults(agyEnabled bool) {
	if r.DefaultBranch == "" {
		r.DefaultBranch = "main"
	}
	if r.Driver == "" {
		r.Driver = DriverClaude
	}
	if r.Model == "" && r.Driver == DriverClaude {
		r.Model = "claude-sonnet-5-5"
	}
	if r.MaxBudgetUSD <= 0 {
		r.MaxBudgetUSD = 5.0
	}
	if r.ResourceWeight <= 0 {
		r.ResourceWeight = 1.0
	}
	if r.MaxWorkers <= 0 {
		r.MaxWorkers = 2
	}
	if r.Sandbox.Profile == "" {
		r.Sandbox.Profile = SandboxNoDooD
	}
	if r.Sandbox.Image == "" {
		r.Sandbox.Image = "llm-swarm-runner:latest"
	}
	if r.Sandbox.CPUs <= 0 {
		r.Sandbox.CPUs = 2
	}
	if r.Sandbox.Memory == "" {
		r.Sandbox.Memory = "4g"
	}
	if r.Verify.TimeoutSecs <= 0 {
		r.Verify.TimeoutSecs = 600
	}
	if r.Verify.RetryOnFail < 0 {
		r.Verify.RetryOnFail = 0
	}
	if r.Queue.NightIssueCap <= 0 {
		r.Queue.NightIssueCap = 10
	}
	if r.Queue.FollowupDailyCap <= 0 {
		r.Queue.FollowupDailyCap = 10
	}
	if r.Governance.RiskFloor.MaxLines <= 0 {
		r.Governance.RiskFloor.MaxLines = 300
	}
	// ADR 0010 / C4: force automerge.high OFF in code during Phases 1-2.
	if !agyEnabled {
		r.Governance.Automerge.High = false
	}
}

// Validate checks repo configuration invariants.
func (r *RepoConfig) Validate(agyEnabled bool) error {
	var errs []string
	if !repoSlugRe.MatchString(r.Repo) {
		errs = append(errs, fmt.Sprintf("repo %q must be owner/name", r.Repo))
	}
	if r.Slug != "" && !slugRe.MatchString(r.Slug) {
		errs = append(errs, fmt.Sprintf("slug %q must match %s", r.Slug, slugRe))
	}
	if err := validateDriver(r.Driver); err != nil {
		errs = append(errs, "driver: "+err.Error())
	}
	if r.Driver == DriverAgy && !agyEnabled {
		errs = append(errs, "driver agy is not enabled until Phase 3 (set drivers.agy_enabled: true once available)")
	}
	switch r.Sandbox.Profile {
	case SandboxStandard, SandboxNoDooD, SandboxNoNet:
	default:
		errs = append(errs, fmt.Sprintf("sandbox.profile %q must be one of standard, no-dood, no-net", r.Sandbox.Profile))
	}
	if !memoryRe.MatchString(r.Sandbox.Memory) {
		errs = append(errs, fmt.Sprintf("sandbox.memory %q must look like 4g or 512m", r.Sandbox.Memory))
	}
	if r.ResourceWeight <= 0 || r.ResourceWeight > 16 {
		errs = append(errs, fmt.Sprintf("resource_weight %.2f must be in (0, 16]", r.ResourceWeight))
	}
	if r.MaxWorkers < 1 || r.MaxWorkers > 32 {
		errs = append(errs, fmt.Sprintf("max_workers %d must be in [1, 32]", r.MaxWorkers))
	}
	if r.Queue.NightWindow != "" && !hhmmRangeRe.MatchString(r.Queue.NightWindow) {
		errs = append(errs, fmt.Sprintf("queue.night_window %q must be HH:MM-HH:MM", r.Queue.NightWindow))
	}
	for _, pat := range r.Governance.RiskFloor.ExtraProtectedPaths {
		if err := ValidateProtectedPattern(pat); err != nil {
			errs = append(errs, "governance.risk_floor.extra_protected_paths: "+err.Error())
		}
	}
	if r.Deploy.App != "" && strings.ContainsAny(r.Deploy.App, " \t/\\;|&$") {
		errs = append(errs, fmt.Sprintf("deploy.app %q contains unsafe characters", r.Deploy.App))
	}
	if len(errs) > 0 {
		return errors.New("invalid repo config: " + strings.Join(errs, "; "))
	}
	return nil
}

func validateDriver(d DriverName) error {
	switch d {
	case DriverClaude, DriverAgy:
		return nil
	default:
		return fmt.Errorf("unsupported driver %q (allowed: claude, agy)", d)
	}
}

func expandHome(p string) string {
	if p == "~" {
		if h, err := os.UserHomeDir(); err == nil {
			return h
		}
		return p
	}
	if strings.HasPrefix(p, "~/") {
		if h, err := os.UserHomeDir(); err == nil {
			return filepath.Join(h, p[2:])
		}
	}
	return p
}

// ValidateExtraMounts checks operator-declared mounts (#1311): absolute, existing
// paths, mode ro|rw, and nothing that hands the container the Docker socket or a
// home credential folder, a system directory or swarmd's own files. protected is
// HostConfig.ProtectedPaths(). It returns one message per problem.
func ValidateExtraMounts(mounts []ExtraMount, protected []string) []string {
	var errs []string
	home, _ := os.UserHomeDir()
	for _, m := range mounts {
		if !filepath.IsAbs(m.Path) {
			errs = append(errs, fmt.Sprintf("%q must be an absolute path", m.Path))
			continue
		}
		if strings.Contains(m.Path, ":") {
			errs = append(errs, fmt.Sprintf("%q must not contain ':' (it changes how docker reads -v)", m.Path))
			continue
		}
		if m.Mode != "" && m.Mode != "ro" && m.Mode != "rw" {
			errs = append(errs, fmt.Sprintf("%q mode %q must be ro or rw", m.Path, m.Mode))
		}
		clean := filepath.Clean(m.Path)
		// Resolve symlinks so a link to the socket or ~/.ssh is caught too.
		resolved, err := filepath.EvalSymlinks(clean)
		if err != nil {
			errs = append(errs, fmt.Sprintf("%q does not exist or is unreadable", m.Path))
			continue
		}
		if reason := forbiddenMount(clean, home, protected); reason != "" {
			errs = append(errs, fmt.Sprintf("%q refused: %s", m.Path, reason))
		} else if resolved != clean {
			if reason := forbiddenMount(resolved, home, protected); reason != "" {
				errs = append(errs, fmt.Sprintf("%q (-> %s) refused: %s", m.Path, resolved, reason))
			}
		}
	}
	return errs
}

// credentialDirs are home-relative folders that hold credentials or runtime auth.
var credentialDirs = []string{
	".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".config/gcloud",
	".config/gh", ".config/swarm", ".claude", ".npmrc", ".netrc", ".git-credentials",
	".local/share/keyrings", ".password-store",
	".claude.json", ".pgpass", ".config/rclone",
}

func within(p, dir string) bool {
	if dir == string(filepath.Separator) {
		return true
	}
	return p == dir || strings.HasPrefix(p, dir+string(filepath.Separator))
}

// systemDirs are host directories that hold runtime sockets, device nodes, kernel
// interfaces or daemon state. /run and /var/run cover /run/user/<uid> (the rootless
// Docker socket plus the ssh and gpg agent sockets).
var systemDirs = []string{
	"/etc", "/run", "/var/run", "/proc", "/sys", "/dev", "/boot", "/root", "/var/lib/docker",
}

// resolveBestEffort follows symlinks; when p does not exist (a socket swarmd has not
// created yet) it resolves the nearest existing parent and re-appends the rest.
func resolveBestEffort(p string) string {
	p = filepath.Clean(p)
	if r, err := filepath.EvalSymlinks(p); err == nil {
		return r
	}
	parent, base := filepath.Split(p)
	parent = filepath.Clean(parent)
	if parent == p || parent == "." {
		return p
	}
	return filepath.Join(resolveBestEffort(parent), base)
}

// overlaps reports whether either path is, is inside, or contains the other, checking
// the symlink-resolved form of target too.
func overlaps(p, target string) bool {
	for _, t := range []string{filepath.Clean(target), resolveBestEffort(target)} {
		if within(t, p) || within(p, t) {
			return true
		}
	}
	return false
}

// forbiddenMount returns why p must not be mounted, or "". A mount is refused when
// it IS, is inside, or CONTAINS the Docker socket, a home credential folder, a system
// directory, the per-user runtime dir or one of swarmd's own files (so mounting "/",
// "/var" or the whole home dir is refused too).
func forbiddenMount(p, home string, protected []string) string {
	for _, t := range []string{"/var/run/docker.sock", "/run/docker.sock"} {
		if overlaps(p, t) {
			return "would expose the Docker socket"
		}
	}
	for _, d := range systemDirs {
		if overlaps(p, d) {
			return "would expose a system directory (" + d + ")"
		}
	}
	if x := os.Getenv("XDG_RUNTIME_DIR"); x != "" && filepath.IsAbs(x) && overlaps(p, x) {
		return "would expose the per-user runtime directory ($XDG_RUNTIME_DIR)"
	}
	for _, f := range protected {
		if f != "" && overlaps(p, f) {
			return "would expose swarmd's own files (" + f + ")"
		}
	}
	if home != "" {
		for _, d := range credentialDirs {
			if overlaps(p, filepath.Join(home, d)) {
				return "would expose a home credential folder (" + d + ")"
			}
		}
	}
	return ""
}
