package sandbox

import (
	"slices"
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
)

func TestBuildDockerRunArgs_ProfileIsolation(t *testing.T) {
	base := ContainerSpec{
		Name:           "swarm-test-1",
		Image:          "llm-swarm-runner:latest",
		WorktreePath:   "/tmp/wt-1",
		GitCommonDir:   "/tmp/repo/.git",
		GitWorktreeDir: "/tmp/repo/.git/worktrees/wt-1",
		CPUs:           2,
		Memory:         "4g",
		GitHubToken:    "ghs_single_repo",
		Command:        []string{"claude", "-p", "hi"},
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
	if !strings.Contains(joined, "/tmp/repo/.git:/tmp/repo/.git:ro") {
		t.Errorf("missing #504 git-common-dir :ro mount in %s", joined)
	}
	if !strings.Contains(joined, "/tmp/repo/.git/worktrees/wt-1:/tmp/repo/.git/worktrees/wt-1:rw") {
		t.Errorf("missing git worktree :rw mount in %s", joined)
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
