// Package safegit builds git invocations for swarmd's host-side calls on a
// worker's repository (#1332).
//
// The rule: after a worker has run, host git never reads the worker's working
// folder, its index or its config. A worker controls all three (the shared .git
// is mounted writable), and git runs programs named in them: core.hooksPath,
// core.fsmonitor, credential.helper, filter.<x>.clean/smudge (from attributes in
// the working folder or in a nested repository), diff textconv. Patching those
// holes one at a time kept missing the next, so the host instead works only on
// committed objects:
//
//  1. Pin (before the worker starts) resolves the git folders by reading the
//     pointer files directly, and the base branch to a commit SHA.
//  2. After the run, Tree.NewScratch reads the worker's HEAD as a SHA (refs
//     only) and creates a bare repository that swarmd owns, outside every
//     container mount, whose objects/info/alternates names the shared objects
//     folder. Its config, refs, attributes and hooks are swarmd's own.
//  3. Every later call (diff-tree, rev-list, commit-tree, push) runs in that
//     scratch repository with SHAs, never branch names, so a worker that moves a
//     branch or plants a nested repository, attributes or config changes nothing
//     the host reads.
//
// The remaining -c overrides and stripped environment variables are a belt for
// the calls that still see a worker-writable repository (the refs-only reads in
// Tree and `worktree add` / `worktree remove` in internal/sandbox). Every such
// call must go through Command or Tree/Scratch; do not call
// exec.Command("git", ...) directly there.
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
	"submodule.recurse=false",
	// Git reads objects/info/commit-graph (and commit-graphs/) through the alternates
	// and trusts its parent links without re-reading the commits. A worker can write
	// there, so a forged graph could make merge-base / rev-list name the wrong commit
	// and hide changes from the risk check. Same for the multi-pack-index.
	"core.commitGraph=false",
	"core.multiPackIndex=false",
	"gc.writeCommitGraph=false",
}

// strippedEnv are environment variables that make git run a program, or that
// relocate the repository it reads (a Tree sets its own pinned values).
var strippedEnv = []string{
	"GIT_EXTERNAL_DIFF",
	"GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
	"GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
	"GIT_NAMESPACE", "GIT_PREFIX",
}

// Args returns args with the safety overrides prepended. Put any `-C dir` inside
// args as usual.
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
