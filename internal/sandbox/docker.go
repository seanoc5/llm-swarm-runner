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
	"github.com/seanoc5/llm-swarm-runner/internal/safegit"
)

// ContainerSpec describes a single worker or verify container invocation.
type ContainerSpec struct {
	Name            string
	Profile         config.SandboxProfile
	Image           string
	WorktreePath    string
	GitCommonDir    string // main repo .git dir; :rw with config, hooks, worktrees/ nested :ro (#504, #1332)
	GitWorktreeDir  string // .git/worktrees/<name>; :rw for commits, config.worktree/commondir/gitdir nested :ro (#1332)
	ClaudeDir       string // host ~/.claude -> /home/sandbox/.claude:rw
	ClaudeHooksDir  string // host ~/.claude/hooks -> host path :ro (#837)
	ClaudeStateFile string // per-container isolated .claude.json -> /home/sandbox/.claude.json:rw (#286)
	NpmGlobalDir    string // host ~/.npm-global -> /home/sandbox/.npm-global:ro (#742, claude binary)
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
		// config is read-only (#1332): git settings such as core.hooksPath and
		// core.fsmonitor make git run a program, and swarmd runs git on the host in
		// this same repository. Trade-off: `git config`, `push -u` and `branch -m`
		// inside the container fail; plain commit/fetch/push do not write config.
		args = appendROFile(args, filepath.Join(spec.GitCommonDir, "config"))
	}
	if spec.GitWorktreeDir != "" {
		args = append(args, "-v", spec.GitWorktreeDir+":"+spec.GitWorktreeDir+":rw")
		// Per-worktree config (extensions.worktreeConfig) is read the same way (#1332).
		// A missing file would be skipped below and the worker could create it, so with
		// the extension on, make sure an (empty) one exists to mount.
		if err := ensureWorktreeConfig(spec.GitCommonDir, spec.GitWorktreeDir); err != nil {
			return nil, err
		}
		args = appendROFile(args, filepath.Join(spec.GitWorktreeDir, "config.worktree"))
		// The pointer files that tell git where the repository is (#1332): a worker that
		// repoints them at a git folder it built makes host-side git read that folder's
		// config. Mounted after the read-write parents above so they win; the worktree
		// mount at the top of this list is the parent of the `.git` file.
		args = appendROFile(args, filepath.Join(spec.GitWorktreeDir, "commondir"))
		args = appendROFile(args, filepath.Join(spec.GitWorktreeDir, "gitdir"))
	}
	args = appendROFile(args, filepath.Join(spec.WorktreePath, ".git"))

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

// appendROFile mounts an existing regular file read-only at its own host path.
// A missing file is skipped: Docker would create a directory in its place.
func appendROFile(args []string, path string) []string {
	if st, err := os.Stat(path); err == nil && st.Mode().IsRegular() {
		return append(args, "-v", path+":"+path+":ro")
	}
	return args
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
	cmd := safegit.Command(ctx, "-C", repoPath, "worktree", "add", "-b", branchName, worktreePath, baseRef)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("git worktree add %s: %w: %s", worktreePath, err, strings.TrimSpace(string(out)))
	}
	return nil
}

// RemoveWorktree forcefully removes a git worktree and prunes stale metadata.
func RemoveWorktree(ctx context.Context, repoPath, worktreePath string) error {
	cmd := safegit.Command(ctx, "-C", repoPath, "worktree", "remove", "--force", worktreePath)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("git worktree remove %s: %w: %s", worktreePath, err, strings.TrimSpace(string(out)))
	}
	return nil
}

// ensureWorktreeConfig creates an empty config.worktree in gitDir when the shared
// config enables extensions.worktreeConfig and the file is missing, so the
// read-only mount in BuildDockerRunArgs has something to cover (#1332). It does
// nothing when the extension is off or the folders do not exist.
func ensureWorktreeConfig(commonDir, gitDir string) error {
	if commonDir == "" || gitDir == "" {
		return nil
	}
	cfg := filepath.Join(gitDir, "config.worktree")
	if _, err := os.Lstat(cfg); err == nil {
		return nil
	}
	if st, err := os.Stat(gitDir); err != nil || !st.IsDir() {
		return nil
	}
	// `git config --file` only parses the file; it runs no program from it.
	out, err := exec.Command("git", "config", "--file", filepath.Join(commonDir, "config"),
		"--type=bool", "--get", "extensions.worktreeConfig").Output()
	if err != nil || strings.TrimSpace(string(out)) != "true" {
		return nil // key unset (exit 1) or file unreadable: the extension is not on
	}
	f, err := os.OpenFile(cfg, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o644)
	if err != nil {
		if os.IsExist(err) {
			return nil
		}
		return fmt.Errorf("sandbox: create empty %s: %w", cfg, err)
	}
	return f.Close()
}
