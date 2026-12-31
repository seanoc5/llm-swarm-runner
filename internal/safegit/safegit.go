// Package safegit builds git invocations for swarmd's host-side calls on a
// worker's worktree (#1332).
//
// A worker can edit the shared .git/config (or its worktree's config.worktree),
// and several git settings make git run a program: core.hooksPath (hooks),
// core.fsmonitor (run on status/diff), credential.helper (receives the push
// token), commit.gpgsign. diff.external cannot be blanked with -c (an empty value
// makes `git diff` fail), so patch-producing calls pass --no-ext-diff themselves. swarmd runs git on the host in that
// same repository, so a worker could otherwise run code outside its sandbox.
//
// Command-line `-c` settings outrank every config file, including
// config.worktree, so prefixing them neutralises whatever the worker wrote.
// Every host-side git call on a worker-writable repository must go through
// Command; do not call exec.Command("git", ...) directly there.
//
// Not covered by -c: filter.*.clean/smudge and diff.*.textconv drivers are named
// per repository and cannot be blanket-disabled by a fixed -c list. Two layers
// keep a worker from defining them where host git reads:
//  1. the container mounts the shared config, config.worktree and the worktree's
//     pointer files (.git, commondir, gitdir) read-only (internal/sandbox);
//  2. after the worker runs, host calls use a Tree (see tree.go): git folders
//     pinned before the worker started, never the worktree's own .git file, so
//     even a repointed .git cannot make git read a worker-made config.
package safegit

import (
	"context"
	"os"
	"os/exec"
	"strings"
)

// overrides are the `-c key=value` settings forced onto every call.
var overrides = []string{
	"core.hooksPath=/dev/null", // no hooks (pre-push, post-commit, ...)
	"core.fsmonitor=false",     // no fsmonitor program on status/diff
	"credential.helper=",       // empty resets the list: no helper sees the push token
	"commit.gpgsign=false",     // no gpg.program via signing
	"tag.gpgsign=false",
}

// strippedEnv are environment variables that make git run a program, or that
// relocate the repository it reads (a Tree sets its own pinned values).
var strippedEnv = []string{
	"GIT_EXTERNAL_DIFF",
	"GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
	"GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
	"GIT_NAMESPACE", "GIT_PREFIX",
}

// Args returns args with the safety overrides prepended. Put any `-C dir`
// inside args as usual; `-c` and `-C` may appear in either order.
func Args(args ...string) []string {
	out := make([]string, 0, 2*len(overrides)+len(args))
	for _, o := range overrides {
		out = append(out, "-c", o)
	}
	return append(out, args...)
}

// Command is exec.CommandContext(ctx, "git", Args(args...)...) with
// program-running environment variables removed.
func Command(ctx context.Context, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, "git", Args(args...)...)
	cmd.Env = cleanEnv(os.Environ())
	return cmd
}

func cleanEnv(env []string) []string {
	out := make([]string, 0, len(env))
	for _, kv := range env {
		drop := false
		for _, k := range strippedEnv {
			if strings.HasPrefix(kv, k+"=") {
				drop = true
				break
			}
		}
		if !drop {
			out = append(out, kv)
		}
	}
	return out
}
