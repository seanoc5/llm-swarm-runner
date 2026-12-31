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
// per repository and cannot be blanket-disabled by a fixed -c list. Three layers
// keep a worker from defining them where host git reads:
//  1. the container mounts the shared config, config.worktree and the worktree's
//     pointer files (.git, commondir, gitdir) read-only (internal/sandbox);
//  2. after the worker runs, host calls use a Tree (see tree.go): git folders
//     pinned before the worker started, never the worktree's own .git file, so
//     even a repointed .git cannot make git read a worker-made config;
//  3. nested repositories: a gitlink (mode 160000) or untracked nested .git has
//     its own config and attributes, and `git diff` / `git status` start a child
//     git inside it. Args adds --ignore-submodules=all to every diff and status
//     (a flag, because .gitmodules can override diff.ignoreSubmodules) and
//     --recurse-submodules=no to push; Tree.CheckNested refuses a worktree whose
//     gitlinks differ from the base ref's or that holds an untracked nested .git.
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
	// Belt for the nested-repo flags Args adds (config alone can be overridden by .gitmodules).
	"submodule.recurse=false",
	"diff.ignoreSubmodules=all",
	"status.submoduleSummary=false",
	"push.recurseSubmodules=no",
}

// strippedEnv are environment variables that make git run a program, or that
// relocate the repository it reads (a Tree sets its own pinned values).
var strippedEnv = []string{
	"GIT_EXTERNAL_DIFF",
	"GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
	"GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
	"GIT_NAMESPACE", "GIT_PREFIX",
}

// Args returns args with the safety overrides prepended and, for diff and status,
// --ignore-submodules=all (and for push, --recurse-submodules=no) inserted right
// after the subcommand. Put any `-C dir` inside args as usual; `-c` and `-C` may
// appear in either order.
func Args(args ...string) []string {
	out := make([]string, 0, 2*len(overrides)+len(args)+1)
	for _, o := range overrides {
		out = append(out, "-c", o)
	}
	return append(out, withSubmoduleFlags(args)...)
}

// withSubmoduleFlags inserts the nested-repo flag after the git subcommand.
func withSubmoduleFlags(args []string) []string {
	i := subcommandIndex(args)
	if i < 0 {
		return args
	}
	var flag string
	switch args[i] {
	case "diff", "status":
		flag = "--ignore-submodules=all"
	case "push":
		flag = "--recurse-submodules=no"
	default:
		return args
	}
	out := make([]string, 0, len(args)+1)
	out = append(out, args[:i+1]...)
	out = append(out, flag)
	return append(out, args[i+1:]...)
}

// subcommandIndex returns the index of the git subcommand in args, skipping
// global options (and their values), or -1.
func subcommandIndex(args []string) int {
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch a {
		case "-c", "-C", "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--config-env":
			i++ // separate value
			continue
		}
		if strings.HasPrefix(a, "-") {
			continue
		}
		return i
	}
	return -1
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
