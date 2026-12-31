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
	ClaudeDir          string // host ~/.claude -> /home/sandbox/.claude:rw
	ClaudeHooksDir     string // host ~/.claude/hooks -> host path :ro (#837)
	ClaudeStateFile    string // per-container isolated .claude.json -> /home/sandbox/.claude.json:rw (#286)
	NpmGlobalDir       string // host ~/.npm-global -> /home/sandbox/.npm-global:ro (#742, claude binary)
	AgyBinaryPath      string // host `agy` binary -> /usr/local/bin/agy:ro
	AgyOAuthTokenPath  string // host ~/.gemini/antigravity-cli/antigravity-oauth-token -> /run/agy-oauth-token:ro
	AgyJetskiStatePath string // optional host ~/.gemini/antigravity-cli/jetski_state.pbtxt -> /run/agy-jetski-state:ro
	AgyEntrypointPath  string // optional host entrypoint.sh -> /usr/local/bin/entrypoint.sh:ro
	CPUs            int
	Memory          string
	GitHubToken     string // short-lived single-repo App token (never host GH_TOKEN)
	BotLogin        string // e.g. seanoc5-swarm-runner[bot]
	AnthropicAPIKey string // when non-empty, passed as ANTHROPIC_API_KEY (PAYG API mode); empty = local OAuth
	ExtraEnv        map[string]string
	ExtraMounts     []config.ExtraMount // operator-declared, validated by config (#1311)
	ProtectedPaths  []string            // swarmd's own files; no extra mount may overlap them (#1311)
	PassEnv         []string            // env var NAMES forwarded by name; values never in args (#1311)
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

	// Sibling worktree admin-dir lockdown (#504, matching sandbox.sh):
	// Mount GitCommonDir :rw so git commit can write .git/objects and refs/heads,
	// nest .git/worktrees :ro so sibling worktrees cannot be pruned/deleted,
	// restore :rw ONLY for this worker's own worktree admin subdir, and lock .git/hooks :ro.
	if spec.GitCommonDir != "" {
		args = append(args, "-v", spec.GitCommonDir+":"+spec.GitCommonDir+":rw")
		wtRoot := filepath.Join(spec.GitCommonDir, "worktrees")
		args = append(args, "-v", wtRoot+":"+wtRoot+":ro")
		hooksDir := filepath.Join(spec.GitCommonDir, "hooks")
		if st, err := os.Stat(hooksDir); err == nil && st.IsDir() {
			args = append(args, "-v", hooksDir+":"+hooksDir+":ro")
		}
	}
	if spec.GitWorktreeDir != "" {
		args = append(args, "-v", spec.GitWorktreeDir+":"+spec.GitWorktreeDir+":rw")
	}

	// Claude Code runtime & auth mounts matching llm-swarm-runner:latest (/home/sandbox).
	if spec.ClaudeDir != "" {
		args = append(args,
			"-v", spec.ClaudeDir+":/home/sandbox/.claude:rw",
			// Shadow chrome native-host dir with tmpfs (#518) so container never clobbers host bridge.
			"--mount", "type=tmpfs,destination=/home/sandbox/.claude/chrome,tmpfs-mode=1777",
		)
	}
	if spec.ClaudeHooksDir != "" && spec.ClaudeHooksDir != "/home/sandbox/.claude/hooks" {
		args = append(args, "-v", spec.ClaudeHooksDir+":"+spec.ClaudeHooksDir+":ro")
	}
	if spec.ClaudeStateFile != "" {
		args = append(args, "-v", spec.ClaudeStateFile+":/home/sandbox/.claude.json:rw")
	}
	if spec.NpmGlobalDir != "" {
		args = append(args, "-v", spec.NpmGlobalDir+":/home/sandbox/.npm-global:ro")
	}

	// Antigravity (agy) OAuth runtime & staged token mounts.
	// The token is mounted read-only at /run/agy-oauth-token and copied by entrypoint.sh
	// into a fresh per-container /home/sandbox/.gemini tmpfs so parallel workers never
	// race writing the host token file and never see ~/.gemini/.env (GEMINI_API_KEY).
	if spec.AgyOAuthTokenPath != "" {
		args = append(args,
			"--mount", "type=tmpfs,destination=/home/sandbox/.gemini,tmpfs-mode=1777",
			"-v", spec.AgyOAuthTokenPath+":/run/agy-oauth-token:ro",
		)
		if spec.AgyJetskiStatePath != "" {
			args = append(args, "-v", spec.AgyJetskiStatePath+":/run/agy-jetski-state:ro")
		}
		if spec.AgyBinaryPath != "" {
			args = append(args, "-v", spec.AgyBinaryPath+":/usr/local/bin/agy:ro")
		}
		if spec.AgyEntrypointPath != "" {
			args = append(args, "-v", spec.AgyEntrypointPath+":/usr/local/bin/entrypoint.sh:ro")
		}
	}

	// Operator-declared extra mounts (#1311). Re-checked here as defense in depth so a
	// caller that skipped config validation still cannot hand out the Docker socket.
	if errs := config.ValidateExtraMounts(spec.ExtraMounts, spec.ProtectedPaths); len(errs) > 0 {
		return nil, fmt.Errorf("sandbox: extra_mounts: %s", strings.Join(errs, "; "))
	}
	for _, m := range spec.ExtraMounts {
		mode := m.Mode
		if mode == "" {
			mode = "ro"
		}
		args = append(args, "-v", filepath.Clean(m.Path)+":"+filepath.Clean(m.Path)+":"+mode)
	}

	// Disable SSH git remotes inside containers; force HTTPS with single-repo App token.
	args = append(args, "-e", "GIT_SSH_COMMAND=false", "-e", "GIT_TERMINAL_PROMPT=0")
	if spec.GitHubToken != "" {
		botName := spec.BotLogin
		if botName == "" {
			botName = "swarm-runner[bot]"
		}
		httpsURL := "https://x-access-token:" + spec.GitHubToken + "@github.com/"
		args = append(args,
			"-e", "GH_TOKEN="+spec.GitHubToken,
			"-e", "GITHUB_TOKEN="+spec.GitHubToken,
			"-e", "GIT_CONFIG_COUNT=4",
			"-e", "GIT_CONFIG_KEY_0=url."+httpsURL+".insteadOf",
			"-e", "GIT_CONFIG_VALUE_0=git@github.com:",
			"-e", "GIT_CONFIG_KEY_1=url."+httpsURL+".insteadOf",
			"-e", "GIT_CONFIG_VALUE_1=https://github.com/",
			"-e", "GIT_CONFIG_KEY_2=user.name",
			"-e", "GIT_CONFIG_VALUE_2="+botName,
			"-e", "GIT_CONFIG_KEY_3=user.email",
			"-e", "GIT_CONFIG_VALUE_3="+botName+"@users.noreply.github.com",
		)
	}
	if spec.AgyOAuthTokenPath != "" {
		args = append(args, "-e", "SANDBOX_PROJECT_DIR="+spec.WorktreePath)
	}
	if spec.AnthropicAPIKey != "" {
		args = append(args, "-e", "ANTHROPIC_API_KEY="+spec.AnthropicAPIKey)
	}
	for k, v := range spec.ExtraEnv {
		args = append(args, "-e", k+"="+v)
	}
	// `-e NAME` makes docker copy NAME from the docker CLI's own environment (swarmd's),
	// so the value stays out of argv, `ps` and logs (#1311).
	if errs := config.ValidateEnvAllow(spec.PassEnv); len(errs) > 0 {
		return nil, fmt.Errorf("sandbox: env_allow: %s", strings.Join(errs, "; "))
	}
	for _, n := range spec.PassEnv {
		if _, set := spec.ExtraEnv[n]; set {
			return nil, fmt.Errorf("sandbox: env_allow %q collides with an env var swarmd sets", n)
		}
		args = append(args, "-e", n)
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
