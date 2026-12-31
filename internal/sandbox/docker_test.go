package sandbox

import (
	"os"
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

// #1332: the shared config (and config.worktree when present) is mounted read-only,
// in every profile, so a worker cannot plant core.hooksPath / core.fsmonitor.
func TestGitConfigMountedReadOnly(t *testing.T) {
	common := t.TempDir()
	wtDir := t.TempDir()
	for _, f := range []string{filepath.Join(common, "config"), filepath.Join(wtDir, "config.worktree")} {
		if err := os.WriteFile(f, []byte("[core]\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	for _, p := range []config.SandboxProfile{config.SandboxStandard, config.SandboxNoDooD, config.SandboxNoNet} {
		args, err := BuildDockerRunArgs(ContainerSpec{
			Profile: p, Image: "img", WorktreePath: "/tmp/wt",
			GitCommonDir: common, GitWorktreeDir: wtDir, Command: []string{"true"},
		})
		if err != nil {
			t.Fatal(err)
		}
		for _, f := range []string{filepath.Join(common, "config"), filepath.Join(wtDir, "config.worktree")} {
			if !slices.Contains(args, f+":"+f+":ro") {
				t.Errorf("%s: %s not mounted :ro; args=%v", p, f, args)
			}
		}
	}
}

// A missing config.worktree must not be mounted (Docker would create a directory there).
func TestMissingConfigWorktreeNotMounted(t *testing.T) {
	wtDir := t.TempDir()
	args, err := BuildDockerRunArgs(ContainerSpec{
		Profile: config.SandboxNoNet, Image: "img", WorktreePath: "/tmp/wt",
		GitWorktreeDir: wtDir, Command: []string{"true"},
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, a := range args {
		if strings.Contains(a, "config.worktree") {
			t.Fatalf("unexpected config.worktree mount: %v", a)
		}
	}
}

// pointerFixture lays out a linked worktree's pointer files on disk: the worktree's
// .git file, and the admin folder's commondir, gitdir and (optionally) config.
func pointerFixture(t *testing.T, worktreeConfigExt bool) (wt, common, admin string) {
	t.Helper()
	root := t.TempDir()
	wt = filepath.Join(root, "wt")
	common = filepath.Join(root, "repo", ".git")
	admin = filepath.Join(common, "worktrees", "wt")
	for _, d := range []string{wt, admin} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	cfg := "[core]\n\tbare = false\n"
	if worktreeConfigExt {
		cfg += "[extensions]\n\tworktreeConfig = true\n"
	}
	put := func(path, body string) {
		if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	put(filepath.Join(wt, ".git"), "gitdir: "+admin+"\n")
	put(filepath.Join(admin, "commondir"), "../..\n")
	put(filepath.Join(admin, "gitdir"), filepath.Join(wt, ".git")+"\n")
	put(filepath.Join(common, "config"), cfg)
	return wt, common, admin
}

// #1332: the files that say where git lives are read-only in the container, in
// every profile, and are mounted after the read-write parents that contain them
// (a later, deeper mount wins over its parent).
func TestGitPointerFilesMountedReadOnlyAfterParents(t *testing.T) {
	wt, common, admin := pointerFixture(t, false)
	for _, p := range []config.SandboxProfile{config.SandboxStandard, config.SandboxNoDooD, config.SandboxNoNet} {
		args, err := BuildDockerRunArgs(ContainerSpec{
			Profile: p, Image: "img", WorktreePath: wt,
			GitCommonDir: common, GitWorktreeDir: admin, Command: []string{"true"},
		})
		if err != nil {
			t.Fatal(err)
		}
		idx := func(mount string) int { return slices.Index(args, mount) }
		wtRW, adminRW, commonRW := idx(wt+":"+wt+":rw"), idx(admin+":"+admin+":rw"), idx(common+":"+common+":rw")
		parents := map[string]int{}
		parents[filepath.Join(wt, ".git")] = wtRW
		parents[filepath.Join(admin, "commondir")] = adminRW
		parents[filepath.Join(admin, "gitdir")] = adminRW
		parents[filepath.Join(common, "config")] = commonRW
		for f, parent := range parents {
			ro := idx(f + ":" + f + ":ro")
			if ro < 0 {
				t.Errorf("%s: %s not mounted :ro; args=%v", p, f, args)
				continue
			}
			if parent < 0 || ro < parent {
				t.Errorf("%s: %s :ro mount (arg %d) must come after its :rw parent (arg %d)", p, f, ro, parent)
			}
		}
	}
}

// With extensions.worktreeConfig on and no config.worktree yet, an empty one is
// created and mounted read-only, so the worker cannot create it later.
func TestMissingConfigWorktreeCreatedWhenExtensionOn(t *testing.T) {
	wt, common, admin := pointerFixture(t, true)
	args, err := BuildDockerRunArgs(ContainerSpec{
		Profile: config.SandboxNoNet, Image: "img", WorktreePath: wt,
		GitCommonDir: common, GitWorktreeDir: admin, Command: []string{"true"},
	})
	if err != nil {
		t.Fatal(err)
	}
	cfg := filepath.Join(admin, "config.worktree")
	st, err := os.Stat(cfg)
	if err != nil || st.Size() != 0 {
		t.Fatalf("config.worktree not created empty: %v (stat %v)", err, st)
	}
	if !slices.Contains(args, cfg+":"+cfg+":ro") {
		t.Errorf("config.worktree not mounted :ro; args=%v", args)
	}
}

// With the extension off, nothing is created: git would not read the file anyway.
func TestMissingConfigWorktreeNotCreatedWhenExtensionOff(t *testing.T) {
	wt, common, admin := pointerFixture(t, false)
	args, err := BuildDockerRunArgs(ContainerSpec{
		Profile: config.SandboxNoNet, Image: "img", WorktreePath: wt,
		GitCommonDir: common, GitWorktreeDir: admin, Command: []string{"true"},
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(admin, "config.worktree")); !os.IsNotExist(err) {
		t.Errorf("config.worktree should not exist: %v", err)
	}
	for _, a := range args {
		if strings.Contains(a, "config.worktree") {
			t.Errorf("unexpected config.worktree mount: %v", a)
		}
	}
}
