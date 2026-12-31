package verify

import (
	"context"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/sandbox"
	"github.com/seanoc5/llm-swarm-runner/internal/ulid"
)

// ErrNoRunner is returned when verify.cmd is set but no runner was supplied.
// verify.cmd executes code the worker just wrote, so it never runs on the host
// as a fallback (issue #1331).
var ErrNoRunner = errors.New("verify: no sandboxed runner configured; refusing to run verify.cmd on the host")

// removeTimeout bounds the cleanup `docker rm -f` after a timeout or cancel.
const removeTimeout = 30 * time.Second

// ContainerRunner runs verify.cmd inside a container built from the project's own
// sandbox profile, image and limits. It carries no GitHub token, no Anthropic key
// and no Claude folder mount (the spec fields stay empty), so the worker's
// no-dood / no-net limits keep applying while the worker's tests run.
type ContainerRunner struct {
	Profile        config.SandboxProfile
	Image          string
	CPUs           int
	Memory         string
	GitCommonDir   string
	GitWorktreeDir string
	ExtraMounts    []config.ExtraMount
	ProtectedPaths []string
	PassEnv        []string

	// DockerBin is the docker client to execute (default "docker"); tests point it at a stub.
	DockerBin string
	// NamePrefix prefixes the unique container name (default "swarm-verify").
	NamePrefix string
}

// Run implements CmdRunner. A container that cannot be started is an error; there is
// no host fallback.
func (r *ContainerRunner) Run(ctx context.Context, worktreePath, cmdStr string) (string, error) {
	prefix := r.NamePrefix
	if prefix == "" {
		prefix = "swarm-verify"
	}
	name := strings.ToLower(prefix + "-" + ulid.New())
	args, err := sandbox.BuildDockerRunArgs(sandbox.ContainerSpec{
		Name:           name,
		Profile:        r.Profile,
		Image:          r.Image,
		WorktreePath:   worktreePath,
		GitCommonDir:   r.GitCommonDir,
		GitWorktreeDir: r.GitWorktreeDir,
		CPUs:           r.CPUs,
		Memory:         r.Memory,
		ExtraMounts:    r.ExtraMounts,
		ProtectedPaths: r.ProtectedPaths,
		PassEnv:        r.PassEnv,
		// Not `bash -lc`: a login shell sources /etc/profile, which on Debian/Ubuntu
		// images resets PATH and drops folders the image added with ENV PATH (e.g.
		// /usr/local/go/bin), so a command that passed in the worker would fail here.
		Command: []string{"bash", "-c", cmdStr},
		// GitHubToken, AnthropicAPIKey, ClaudeDir, ClaudeHooksDir, ClaudeStateFile and
		// NpmGlobalDir are deliberately left empty: verify.cmd gets none of them.
	})
	if err != nil {
		return "verify refused: cannot build sandbox container: " + err.Error(), err
	}

	bin := r.DockerBin
	if bin == "" {
		bin = "docker"
	}
	cmd := exec.CommandContext(ctx, bin, args...)
	cmd.WaitDelay = 5 * time.Second // don't hang on output pipes held by stray children
	out, runErr := cmd.CombinedOutput()
	output := string(out)

	if ctx.Err() != nil {
		// Killing the docker client does not stop the container; remove it by name.
		rmCtx, cancel := context.WithTimeout(context.Background(), removeTimeout)
		defer cancel()
		if rmOut, rmErr := exec.CommandContext(rmCtx, bin, "rm", "-f", name).CombinedOutput(); rmErr != nil {
			output += fmt.Sprintf("\nverify: stopped after %v; container %s may still be running: docker rm -f failed: %v: %s",
				ctx.Err(), name, rmErr, strings.TrimSpace(string(rmOut)))
		} else {
			output += fmt.Sprintf("\nverify: stopped after %v; container %s removed", ctx.Err(), name)
		}
		if runErr == nil {
			runErr = ctx.Err()
		}
		return output, runErr
	}

	var exitErr *exec.ExitError
	switch {
	case runErr == nil:
	case errors.As(runErr, &exitErr):
		// 125 is docker's own failure (daemon down, bad image, bad flag), not verify.cmd's.
		if exitErr.ExitCode() == 125 {
			output += "\nverify refused: docker exited 125 (daemon or container-start failure, or verify.cmd itself exited 125)"
		}
	default:
		output += "\nverify refused: could not run docker: " + runErr.Error()
	}
	return output, runErr
}
