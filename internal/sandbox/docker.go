// Package sandbox builds Docker container invocations for swarmd's three
// explicit isolation profiles (standard, no-dood, no-net) and manages git worktrees
// with git admin-dir read-only lockdown (#504).
package sandbox

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
)

// ContainerSpec describes a single worker or verify container invocation.
type ContainerSpec struct {
	Name            string
	Profile         config.SandboxProfile
	Image           string
	WorktreePath    string
	GitCommonDir    string // main repo .git dir; mounted :ro for lockdown (#504)
	GitWorktreeDir  string // .git/worktrees/<name>; mounted :rw for commits
	ClaudeStateFile string // per-container isolated .claude.json copy
	CPUs            int
	Memory          string
	GitHubToken     string // short-lived single-repo App token (never host GH_TOKEN)
	ExtraEnv        map[string]string
	Command         []string
}

// BuildDockerRunArgs produces deterministic `docker run` arguments enforcing
// ADR 0010 / C2 two-tier isolation:
//   - no-dood and no-net NEVER mount /var/run/docker.sock.
//   - no-net adds --network none.
//   - standard mounts /var/run/docker.sock and uses --network host for Testcontainers.
func BuildDockerRunArgs(spec ContainerSpec) ([]string, error) {
	if strings.TrimSpace(spec.Image) == "" {
		return nil, fmt.Errorf("sandbox: image is required")
	}
	if strings.TrimSpace(spec.WorktreePath) == "" {
		return nil, fmt.Errorf("sandbox: worktree path is required")
	}
	if len(spec.Command) == 0 {
		return nil, fmt.Errorf("sandbox: container command is required")
	}

	args := []string{
		"run", "--rm", "--init",
	}
	if spec.Name != "" {
		args = append(args, "--name", spec.Name)
	}
	if spec.CPUs > 0 {
		args = append(args, "--cpus", strconv.Itoa(spec.CPUs))
	}
	if spec.Memory != "" {
		args = append(args, "--memory", spec.Memory, "--memory-swap", spec.Memory)
	}

	// Isolation tier selection (ADR 0010 / C2).
	switch spec.Profile {
	case config.SandboxNoDooD:
		// Real host & cross-repo containment: NO /var/run/docker.sock mount.
		args = append(args, "--network", "bridge")
	case config.SandboxNoNet:
		// Strictest containment: NO docker.sock, NO network.
		args = append(args, "--network", "none")
	case config.SandboxStandard:
		// Testcontainers support: accident prevention only (DooD).
		args = append(args, "--network", "host", "-v", "/var/run/docker.sock:/var/run/docker.sock")
	default:
		return nil, fmt.Errorf("sandbox: unsupported profile %q", spec.Profile)
	}

	// Mount worktree at identical host path so git worktree pointers resolve identically.
	args = append(args, "-v", spec.WorktreePath+":"+spec.WorktreePath+":rw")
	args = append(args, "-w", spec.WorktreePath)

	// Git admin-dir read-only lockdown (#504): container cannot modify hooks/config/other branches.
	if spec.GitCommonDir != "" {
		args = append(args, "-v", spec.GitCommonDir+":"+spec.GitCommonDir+":ro")
	}
	if spec.GitWorktreeDir != "" {
		args = append(args, "-v", spec.GitWorktreeDir+":"+spec.GitWorktreeDir+":rw")
	}

	// Per-container isolated Claude state file.
	if spec.ClaudeStateFile != "" {
		args = append(args, "-v", spec.ClaudeStateFile+":/home/worker/.claude.json:rw")
	}

	// Disable SSH git remotes inside containers; force HTTPS with single-repo App token.
	args = append(args, "-e", "GIT_SSH_COMMAND=false", "-e", "GIT_TERMINAL_PROMPT=0")
	if spec.GitHubToken != "" {
		args = append(args, "-e", "GH_TOKEN="+spec.GitHubToken, "-e", "GITHUB_TOKEN="+spec.GitHubToken)
	}
	for k, v := range spec.ExtraEnv {
		args = append(args, "-e", k+"="+v)
	}

	args = append(args, spec.Image)
	args = append(args, spec.Command...)
	return args, nil
}

// BuildShellArgs builds `docker exec -it` (if containerRunning) or an ephemeral
// debug container command mounted on worktreePath for `swarm shell`.
func BuildShellArgs(containerName, image, worktreePath string, containerRunning bool) []string {
	if containerRunning && containerName != "" {
		return []string{"exec", "-it", containerName, "/bin/bash"}
	}
	if image == "" {
		image = "llm-swarm-runner:latest"
	}
	return []string{
		"run", "--rm", "-it",
		"--network", "bridge",
		"-v", worktreePath + ":" + worktreePath + ":rw",
		"-w", worktreePath,
		image, "/bin/bash",
	}
}

// CreateWorktree creates a new git worktree on branchName rooted at baseRef.
func CreateWorktree(ctx context.Context, repoPath, worktreePath, branchName, baseRef string) error {
	if err := os.MkdirAll(filepath.Dir(worktreePath), 0o755); err != nil {
		return fmt.Errorf("mkdir worktree parent: %w", err)
	}
	cmd := exec.CommandContext(ctx, "git", "-C", repoPath, "worktree", "add", "-b", branchName, worktreePath, baseRef)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("git worktree add %s: %w: %s", worktreePath, err, strings.TrimSpace(string(out)))
	}
	return nil
}

// RemoveWorktree forcefully removes a git worktree and prunes stale metadata.
func RemoveWorktree(ctx context.Context, repoPath, worktreePath string) error {
	cmd := exec.CommandContext(ctx, "git", "-C", repoPath, "worktree", "remove", "--force", worktreePath)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("git worktree remove %s: %w: %s", worktreePath, err, strings.TrimSpace(string(out)))
	}
	return nil
}

// ResolveGitDirs inspects a worktree to find the shared .git dir (mounted :ro)
// and this worktree's private admin dir (mounted :rw) for #504 lockdown.
func ResolveGitDirs(ctx context.Context, worktreePath string) (commonDir, gitDir string, err error) {
	run := func(flag string) (string, error) {
		out, err := exec.CommandContext(ctx, "git", "-C", worktreePath, "rev-parse", flag).Output()
		if err != nil {
			return "", err
		}
		p := strings.TrimSpace(string(out))
		if !filepath.IsAbs(p) {
			p = filepath.Join(worktreePath, p)
		}
		return filepath.Clean(p), nil
	}
	commonDir, err = run("--git-common-dir")
	if err != nil {
		return "", "", fmt.Errorf("resolve git-common-dir: %w", err)
	}
	gitDir, err = run("--git-dir")
	if err != nil {
		return "", "", fmt.Errorf("resolve git-dir: %w", err)
	}
	return commonDir, gitDir, nil
}
