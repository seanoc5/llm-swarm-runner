package sandbox

import (
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
)

func TestBuildDockerRunArgs_ProfileIsolation(t *testing.T) {
	base := ContainerSpec{
		Name:            "swarm-test-1",
		Image:           "llm-swarm-runner:latest",
		WorktreePath:    "/tmp/wt-1",
		GitCommonDir:    "/tmp/repo/.git",
		GitWorktreeDir:  "/tmp/repo/.git/worktrees/wt-1",
		ClaudeDir:       "/home/sean/.claude",
		ClaudeStateFile: "/home/sean/.claude-sandbox-configs/test.claude.json",
		NpmGlobalDir:    "/home/sean/.npm-global",
		CPUs:            2,
		Memory:          "4g",
		GitHubToken:     "ghs_single_repo",
		BotLogin:        "seanoc5-swarm-runner[bot]",
		Command:         []string{"claude", "-p", "hi"},
	}

	// 1. no-dood must NEVER mount docker.sock
	noDooD := base
	noDooD.Profile = config.SandboxNoDooD
	args, err := BuildDockerRunArgs(noDooD)
	if err != nil {
		t.Fatalf("no-dood failed: %v", err)
	}
	joined := strings.Join(args, " ")
	if strings.Contains(joined, "docker.sock") {
		t.Fatalf("SECURITY VIOLATION: no-dood mounted docker.sock: %s", joined)
	}
	for _, want := range []string{
		"/tmp/repo/.git:/tmp/repo/.git:rw",
		"/tmp/repo/.git/worktrees:/tmp/repo/.git/worktrees:ro",
		"/tmp/repo/.git/worktrees/wt-1:/tmp/repo/.git/worktrees/wt-1:rw",
		"/home/sean/.claude:/home/sandbox/.claude:rw",
		"destination=/home/sandbox/.claude/chrome",
		"/home/sean/.npm-global:/home/sandbox/.npm-global:ro",
		"GIT_CONFIG_COUNT=4",
		"seanoc5-swarm-runner[bot]",
	} {
		if !strings.Contains(joined, want) {
			t.Errorf("missing expected mount/env %q in %s", want, joined)
		}
	}

	// 2. no-net must NEVER mount docker.sock AND must set --network none
	noNet := base
	noNet.Profile = config.SandboxNoNet
	args, err = BuildDockerRunArgs(noNet)
	if err != nil {
		t.Fatalf("no-net failed: %v", err)
	}
	joined = strings.Join(args, " ")
	if strings.Contains(joined, "docker.sock") {
		t.Fatalf("SECURITY VIOLATION: no-net mounted docker.sock: %s", joined)
	}
	if !strings.Contains(joined, "--network none") {
		t.Fatalf("no-net missing --network none: %s", joined)
	}

	// 3. standard mounts docker.sock + --network host
	std := base
	std.Profile = config.SandboxStandard
	args, err = BuildDockerRunArgs(std)
	if err != nil {
		t.Fatalf("standard failed: %v", err)
	}
	if !slices.Contains(args, "/var/run/docker.sock:/var/run/docker.sock") {
		t.Fatalf("standard missing docker.sock mount: %v", args)
	}
	if !strings.Contains(strings.Join(args, " "), "--network host") {
		t.Fatalf("standard missing --network host: %v", args)
	}
}

func extraSpec(t *testing.T) ContainerSpec {
	t.Helper()
	return ContainerSpec{
		Image:        "llm-swarm-runner:latest",
		WorktreePath: "/tmp/wt-1",
		Profile:      config.SandboxNoDooD,
		Command:      []string{"claude", "-p", "hi"},
	}
}

func TestBuildDockerRunArgs_ExtraMountsReadOnlyByDefault(t *testing.T) {
	ro, rw := t.TempDir(), t.TempDir()
	spec := extraSpec(t)
	spec.ExtraMounts = []config.ExtraMount{{Path: ro}, {Path: rw, Mode: "rw"}}
	args, err := BuildDockerRunArgs(spec)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(args, ro+":"+ro+":ro") {
		t.Errorf("default mount must be :ro; args=%v", args)
	}
	if !slices.Contains(args, rw+":"+rw+":rw") {
		t.Errorf("explicit rw mount missing; args=%v", args)
	}
}

func TestBuildDockerRunArgs_ExtraMountsRefuseDockerSocket(t *testing.T) {
	for _, p := range []string{"/var/run/docker.sock", "/var/run", "/"} {
		spec := extraSpec(t)
		spec.ExtraMounts = []config.ExtraMount{{Path: p, Mode: "rw"}}
		if _, err := BuildDockerRunArgs(spec); err == nil {
			t.Errorf("mount of %s must be refused", p)
		}
	}
}

func TestBuildDockerRunArgs_PassEnvByNameOnly(t *testing.T) {
	t.Setenv("FAND_SECRET_1311", "hunter2-super-secret")
	spec := extraSpec(t)
	spec.PassEnv = []string{"FAND_SECRET_1311"}
	args, err := BuildDockerRunArgs(spec)
	if err != nil {
		t.Fatal(err)
	}
	i := slices.Index(args, "FAND_SECRET_1311")
	if i < 1 || args[i-1] != "-e" {
		t.Errorf("want `-e FAND_SECRET_1311` in args: %v", args)
	}
	if strings.Contains(strings.Join(args, " "), "hunter2") {
		t.Errorf("secret value leaked into docker args: %v", args)
	}
}

// Every variable BuildDockerRunArgs sets itself must be refused in env_allow, or a
// forwarded name could replace it (docker's last `-e NAME` wins) (#1311).
func TestBuildDockerRunArgs_EverySetVariableIsReserved(t *testing.T) {
	spec := extraSpec(t)
	spec.GitHubToken = "ghs_scoped"
	spec.AnthropicAPIKey = "sk-test"
	spec.AgyOAuthTokenPath = "/home/sean/.gemini/antigravity-cli/antigravity-oauth-token"
	spec.BotLogin = "bot[bot]"
	args, err := BuildDockerRunArgs(spec)
	if err != nil {
		t.Fatal(err)
	}
	seen := 0
	for i, a := range args {
		if a != "-e" || i+1 >= len(args) {
			continue
		}
		name, _, _ := strings.Cut(args[i+1], "=")
		seen++
		if config.ReservedEnvReason(name) == "" {
			t.Errorf("BuildDockerRunArgs sets %s but env_allow would not refuse it", name)
		}
		bad := extraSpec(t)
		bad.PassEnv = []string{name}
		if _, err := BuildDockerRunArgs(bad); err == nil {
			t.Errorf("BuildDockerRunArgs accepted PassEnv %s", name)
		}
	}
	if seen < 10 {
		t.Fatalf("expected the fixed -e entries, saw %d: %v", seen, args)
	}
}

func TestBuildDockerRunArgs_PassEnvRefusesCredentialNames(t *testing.T) {
	for _, n := range []string{"GH_TOKEN", "GITHUB_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_OAUTH_TOKEN",
		"GEMINI_API_KEY", "AGY_USE_API_KEY", "SANDBOX_PROJECT_DIR",
		"GIT_ASKPASS", "DOCKER_HOST", "SSH_AUTH_SOCK", "LD_PRELOAD", "PATH", "HOME", "path"} {
		spec := extraSpec(t)
		spec.PassEnv = []string{n}
		if _, err := BuildDockerRunArgs(spec); err == nil {
			t.Errorf("PassEnv %s must be refused", n)
		}
	}
	spec := extraSpec(t)
	spec.ExtraEnv = map[string]string{"FAND_X": "1"}
	spec.PassEnv = []string{"FAND_X"}
	if _, err := BuildDockerRunArgs(spec); err == nil {
		t.Error("PassEnv colliding with ExtraEnv must be refused")
	}
}

func TestBuildDockerRunArgs_ExtraMountRefusesColon(t *testing.T) {
	spec := extraSpec(t)
	spec.ExtraMounts = []config.ExtraMount{{Path: "/tmp/a:/etc"}}
	if _, err := BuildDockerRunArgs(spec); err == nil {
		t.Error("mount path with ':' must be refused")
	}
}

func TestBuildDockerRunArgs_ExtraMountRefusesSwarmdOwnFiles(t *testing.T) {
	dir := t.TempDir()
	spec := extraSpec(t)
	spec.ExtraMounts = []config.ExtraMount{{Path: dir}}
	spec.ProtectedPaths = []string{filepath.Join(dir, "swarm.db")}
	if _, err := BuildDockerRunArgs(spec); err == nil {
		t.Error("mount containing swarmd's state database must be refused")
	}
}

func TestBuildDockerRunArgs_AgyOAuthStaging(t *testing.T) {
	spec := ContainerSpec{
		Name:               "swarm-agy-1",
		Profile:            config.SandboxNoDooD,
		Image:              "llm-swarm-runner:latest",
		WorktreePath:       "/mnt/wt/issue-42",
		AgyBinaryPath:      "/home/sean/.local/bin/agy",
		AgyOAuthTokenPath:  "/home/sean/.gemini/antigravity-cli/antigravity-oauth-token",
		AgyJetskiStatePath: "/home/sean/.gemini/antigravity-cli/jetski_state.pbtxt",
		AgyEntrypointPath:  "/opt/work/llm-swarm-runner/entrypoint.sh",
		Command:            []string{"agy", "--no-server", "--print", "hi"},
	}
	args, err := BuildDockerRunArgs(spec)
	if err != nil {
		t.Fatalf("BuildDockerRunArgs failed: %v", err)
	}
	joined := strings.Join(args, " ")
	for _, want := range []string{
		"type=tmpfs,destination=/home/sandbox/.gemini,tmpfs-mode=1777",
		"/home/sean/.gemini/antigravity-cli/antigravity-oauth-token:/run/agy-oauth-token:ro",
		"/home/sean/.gemini/antigravity-cli/jetski_state.pbtxt:/run/agy-jetski-state:ro",
		"/home/sean/.local/bin/agy:/usr/local/bin/agy:ro",
		"/opt/work/llm-swarm-runner/entrypoint.sh:/usr/local/bin/entrypoint.sh:ro",
		"SANDBOX_PROJECT_DIR=/mnt/wt/issue-42",
	} {
		if !strings.Contains(joined, want) {
			t.Errorf("missing expected agy mount/env %q in %s", want, joined)
		}
	}
	for _, forbid := range []string{"GEMINI_API_KEY", "ANTHROPIC_API_KEY", "/home/sandbox/.claude"} {
		if strings.Contains(joined, forbid) {
			t.Errorf("unexpected credential %q in agy docker args: %s", forbid, joined)
		}
	}
}
