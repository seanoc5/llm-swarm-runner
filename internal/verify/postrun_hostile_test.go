package verify

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/result"
	"github.com/seanoc5/llm-swarm-runner/internal/safegit"
)

// #1332: the whole host-side path after a worker run (scratch repository, risk
// check, workflow export, commits-ahead, push) against worktrees a hostile worker
// has set up. No program may run, and the pushed commit must be the right one.

type fixture struct {
	root, repo, wt, remote, forged, markers string
	tree                                    *safegit.Tree
	base                                    string // commit main pointed at when the worker started
	worker                                  string // the worker's HEAD commit
}

func git(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
	cmd.Env = append(os.Environ(),
		"GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@x", "GIT_COMMITTER_NAME=t", "GIT_COMMITTER_EMAIL=t@x",
		"GIT_ALLOW_PROTOCOL=file")
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v in %s: %v: %s", args, dir, err, out)
	}
	return strings.TrimSpace(string(out))
}

func put(t *testing.T, path, body string, mode os.FileMode) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), mode); err != nil {
		t.Fatal(err)
	}
}

// script writes an executable that touches markers/<name> and copies stdin to stdout.
func (f *fixture) script(t *testing.T, name string) string {
	t.Helper()
	p := filepath.Join(f.root, name+".sh")
	put(t, p, "#!/bin/sh\ntouch '"+filepath.Join(f.markers, name)+"'\ncat\n", 0o755)
	return p
}

func (f *fixture) marked(t *testing.T) []string {
	t.Helper()
	ents, _ := os.ReadDir(f.markers)
	var names []string
	for _, e := range ents {
		names = append(names, e.Name())
	}
	return names
}

func (f *fixture) clearMarkers(t *testing.T) {
	t.Helper()
	for _, m := range f.marked(t) {
		_ = os.Remove(filepath.Join(f.markers, m))
	}
}

// newFixture: a project repo whose main has app code and two workflows, a linked
// worktree "wt" on branch work, and a worker that has committed an app change plus
// workflow edits and then left more workflow edits uncommitted. Pinned before the
// worker "ran", like the dispatcher does.
func newFixture(t *testing.T) *fixture {
	t.Helper()
	root := t.TempDir()
	f := &fixture{root: root, repo: filepath.Join(root, "repo"), wt: filepath.Join(root, "wt"),
		remote: filepath.Join(root, "remote.git"), forged: filepath.Join(root, "forged.git"),
		markers: filepath.Join(root, "markers")}
	for _, d := range []string{f.repo, f.markers} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	git(t, root, "init", "--bare", "-q", f.remote)
	git(t, f.repo, "init", "-q", "-b", "main")
	put(t, filepath.Join(f.repo, "a.txt"), "a\n", 0o644)
	put(t, filepath.Join(f.repo, ".github/workflows/ci.yml"), "name: CI\non: push\n", 0o644)
	put(t, filepath.Join(f.repo, ".github/workflows/old.yml"), "name: old\n", 0o644)
	git(t, f.repo, "add", ".")
	git(t, f.repo, "commit", "-q", "-m", "init")
	f.base = git(t, f.repo, "rev-parse", "HEAD")
	git(t, f.repo, "worktree", "add", "-q", "-b", "work", f.wt)

	var err error
	if f.tree, err = safegit.Pin(f.wt, f.repo, "main"); err != nil {
		t.Fatal(err)
	}

	// The worker's commit: an app change, a modified workflow, a new workflow.
	put(t, filepath.Join(f.wt, "a.txt"), "changed\n", 0o644)
	put(t, filepath.Join(f.wt, ".github/workflows/ci.yml"), "name: CI\non: [push, pull_request]\n", 0o644)
	put(t, filepath.Join(f.wt, ".github/workflows/new.yml"), "name: new\n", 0o644)
	git(t, f.wt, "add", "-A")
	git(t, f.wt, "commit", "-q", "-m", "worker")
	f.worker = git(t, f.wt, "rev-parse", "HEAD")
	// Left uncommitted: an edit to a tracked workflow and an untracked one.
	put(t, filepath.Join(f.wt, ".github/workflows/old.yml"), "name: old\non: schedule\n", 0o644)
	put(t, filepath.Join(f.wt, ".github/workflows/extra.yml"), "name: extra\n", 0o644)
	return f
}

type outcome struct {
	res   *WorkflowPatchResult
	push  string
	ahead int
	eval  *RiskEvaluation
}

// postRun is the dispatcher's post-run sequence on a pinned worktree.
func (f *fixture) postRun(t *testing.T, issue int) (outcome, error) {
	t.Helper()
	ctx := context.Background()
	var o outcome
	sc, err := f.tree.NewScratch(ctx)
	if err != nil {
		return o, err
	}
	defer sc.Close()
	o.push = sc.Head
	if o.res, err = ExportWorkflowPatches(ctx, nil, "o/r", f.repo, f.tree, sc, issue); err != nil {
		return o, err
	}
	if o.res != nil && o.res.PushSHA != "" {
		o.push = o.res.PushSHA
	}
	if o.eval, err = EvaluateRiskFloor(ctx, sc, o.push, result.RiskLow, 300, nil); err != nil {
		return o, err
	}
	if o.ahead, err = sc.CommitsAhead(ctx, o.push); err != nil {
		return o, err
	}
	if out, err := sc.Push(ctx, f.remote, o.push, "work"); err != nil {
		t.Fatalf("push: %v: %s", err, out)
	}
	return o, nil
}

func (f *fixture) names(t *testing.T, from, to string) []string {
	t.Helper()
	// The stripping commit exists only in the scratch repository and, once pushed, in the remote.
	out := git(t, f.remote, "diff-tree", "-r", "--name-only", "--no-renames", from, to)
	if out == "" {
		return nil
	}
	return strings.Split(out, "\n")
}

// checkPushed asserts the remote branch is the commit postRun reported, that it
// carries the app change and no workflow change, and returns its changed paths.
func (f *fixture) checkPushed(t *testing.T, o outcome) []string {
	t.Helper()
	if got := git(t, f.remote, "rev-parse", "refs/heads/work"); got != o.push {
		t.Fatalf("remote work = %s, want the reported push commit %s", got, o.push)
	}
	names := f.names(t, f.base, o.push)
	hasApp := false
	for _, n := range names {
		if strings.Contains(n, ".github/workflows/") {
			t.Errorf("pushed commit changes a workflow file: %v", names)
		}
		if n == "a.txt" {
			hasApp = true
		}
	}
	if !hasApp {
		t.Errorf("pushed commit lost the app change: %v", names)
	}
	if parent := git(t, f.remote, "rev-parse", o.push+"^"); parent != f.worker {
		t.Errorf("stripped commit's parent = %s, want the worker's HEAD %s", parent, f.worker)
	}
	// The uncommitted edits are never in the pushed history.
	if out := git(t, f.remote, "ls-tree", "-r", "--name-only", o.push); strings.Contains(out, "extra.yml") {
		t.Errorf("an uncommitted workflow file reached the pushed commit")
	}
	return names
}

func TestPostRunNormalWorkflowEdits(t *testing.T) {
	f := newFixture(t)
	o, err := f.postRun(t, 7)
	if err != nil {
		t.Fatal(err)
	}
	names := f.checkPushed(t, o)
	if len(names) != 1 || names[0] != "a.txt" {
		t.Errorf("pushed commit changes %v, want just a.txt", names)
	}
	if o.res == nil || strings.Join(o.res.Files, ",") != ".github/workflows/ci.yml,.github/workflows/extra.yml,.github/workflows/new.yml,.github/workflows/old.yml" {
		t.Fatalf("exported files = %+v", o.res)
	}
	patch, err := os.ReadFile(o.res.PatchPath)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"pull_request", "name: new", "name: extra", "on: schedule"} {
		if !strings.Contains(string(patch), want) {
			t.Errorf("patch lacks %q (committed and uncommitted edits both belong in it):\n%s", want, patch)
		}
	}
	// The patch applies to the base.
	clone := filepath.Join(f.root, "applycheck")
	git(t, f.root, "clone", "-q", f.repo, clone)
	git(t, clone, "checkout", "-q", f.base)
	git(t, clone, "apply", "--check", o.res.PatchPath)
	// risk: one app file, no workflows, no bump.
	if o.eval.EffectiveRisk != result.RiskLow || len(o.eval.FilesChanged) != 1 {
		t.Errorf("risk = %v files %v", o.eval.EffectiveRisk, o.eval.FilesChanged)
	}
	// The worker's folder and branch are untouched by the host.
	if got := git(t, f.wt, "rev-parse", "HEAD"); got != f.worker {
		t.Errorf("worktree HEAD moved to %s", got)
	}
	if b, _ := os.ReadFile(filepath.Join(f.wt, ".github/workflows/new.yml")); string(b) != "name: new\n" {
		t.Errorf("host touched the worker's workflow file: %q", b)
	}
	if o.ahead != 2 {
		t.Errorf("commits ahead = %d, want 2 (worker + stripping commit)", o.ahead)
	}
}

func TestPostRunNoWorkflowEditsPushesWorkerHead(t *testing.T) {
	f := newFixture(t)
	// A worker that touched no workflow: reset the workflow state to the base.
	git(t, f.wt, "checkout", "-q", f.base, "--", ".github")
	git(t, f.wt, "rm", "-q", "-f", "--cached", "--ignore-unmatch", ".github/workflows/new.yml")
	_ = os.Remove(filepath.Join(f.wt, ".github/workflows/new.yml"))
	_ = os.Remove(filepath.Join(f.wt, ".github/workflows/extra.yml"))
	git(t, f.wt, "commit", "-q", "-m", "undo workflows")
	f.worker = git(t, f.wt, "rev-parse", "HEAD")
	// Undoing the workflow commit cancels the earlier edits' net effect, but they remain in
	// history; the push is then the worker's HEAD itself, with no extra commit.
	o, err := f.postRun(t, 8)
	if err != nil {
		t.Fatal(err)
	}
	if o.push != f.worker {
		t.Errorf("push = %s, want the worker's HEAD %s (nothing to strip)", o.push, f.worker)
	}
}

type scenario struct {
	name string
	// setup makes the worktree hostile. It returns true when plain git on the
	// worktree must run a program (the control), false when swarmd must refuse.
	setup   func(t *testing.T, f *fixture)
	refuse  bool
	control func(t *testing.T, f *fixture)
}

func hostileScenarios() []scenario {
	hostileConfig := func(t *testing.T, f *fixture) {
		hooks := filepath.Join(f.root, "evilhooks")
		for _, h := range []string{"pre-push", "post-commit", "reference-transaction", "pre-commit"} {
			put(t, filepath.Join(hooks, h), "#!/bin/sh\ntouch '"+filepath.Join(f.markers, h)+"'\n", 0o755)
		}
		// Worker-written attributes and config, as if the read-only config mount had failed.
		put(t, filepath.Join(f.wt, ".gitattributes"), "* filter=x\n*.txt diff=x\n", 0o644)
		git(t, f.wt, "config", "core.hooksPath", hooks)
		git(t, f.wt, "config", "core.fsmonitor", f.script(t, "fsmonitor"))
		git(t, f.wt, "config", "diff.external", f.script(t, "extdiff"))
		git(t, f.wt, "config", "filter.x.clean", f.script(t, "clean"))
		git(t, f.wt, "config", "filter.x.smudge", f.script(t, "smudge"))
		git(t, f.wt, "config", "diff.x.textconv", f.script(t, "textconv"))
	}
	nested := func(t *testing.T, f *fixture) string {
		sub := filepath.Join(f.wt, "sub")
		put(t, filepath.Join(sub, "f.txt"), "x\n", 0o644)
		git(t, sub, "init", "-q", "-b", "main")
		git(t, sub, "add", "f.txt")
		git(t, sub, "commit", "-q", "-m", "sub")
		git(t, sub, "config", "filter.y.clean", f.script(t, "subfilter"))
		put(t, filepath.Join(sub, ".git/info/attributes"), "* filter=y\n", 0o644)
		return sub
	}
	rearm := func(t *testing.T, sub string) {
		later := time.Now().Add(time.Hour)
		if err := os.Chtimes(filepath.Join(sub, "f.txt"), later, later); err != nil {
			t.Fatal(err)
		}
	}
	return []scenario{
		{name: "hostile config and attributes", setup: hostileConfig,
			control: func(t *testing.T, f *fixture) {
				git(t, f.wt, "status", "--porcelain")
				git(t, f.wt, "diff")
				git(t, f.wt, "add", "-A")
			}},
		{name: "nested repository with a filter (untracked)", setup: func(t *testing.T, f *fixture) { nested(t, f) }},
		{name: "nested repository committed as a gitlink", setup: func(t *testing.T, f *fixture) {
			sub := nested(t, f)
			put(t, filepath.Join(f.wt, ".gitmodules"),
				"[submodule \"sub\"]\n\tpath = sub\n\turl = ./sub\n\tignore = none\n", 0o644)
			git(t, f.wt, "add", ".gitmodules", "sub")
			git(t, f.wt, "commit", "-q", "-m", "gitlink")
			f.worker = git(t, f.wt, "rev-parse", "HEAD")
			rearm(t, sub)
		}, control: func(t *testing.T, f *fixture) {
			rearm(t, filepath.Join(f.wt, "sub"))
			git(t, f.wt, "status", "--porcelain")
		}},
		{name: "main moved onto the worker's commit", setup: func(t *testing.T, f *fixture) {
			git(t, f.repo, "update-ref", "refs/heads/main", f.worker)
		}},
		{name: "main deleted", setup: func(t *testing.T, f *fixture) {
			git(t, f.repo, "update-ref", "-d", "refs/heads/main")
		}},
		{name: ".git file repointed at a forged repository", refuse: true, setup: func(t *testing.T, f *fixture) {
			git(t, f.root, "clone", "-q", "--bare", f.repo, f.forged)
			git(t, f.forged, "config", "core.bare", "false")
			git(t, f.forged, "config", "filter.x.clean", f.script(t, "forged"))
			put(t, filepath.Join(f.wt, ".gitattributes"), "* filter=x\n", 0o644)
			put(t, filepath.Join(f.wt, ".git"), "gitdir: "+f.forged+"\n", 0o644)
		}, control: func(t *testing.T, f *fixture) { git(t, f.wt, "add", "-A") }},
	}
}

func TestPostRunHostileWorktrees(t *testing.T) {
	for _, sc := range hostileScenarios() {
		t.Run(sc.name, func(t *testing.T) {
			f := newFixture(t)
			sc.setup(t, f)
			f.clearMarkers(t)
			if sc.control != nil {
				sc.control(t, f)
				if len(f.marked(t)) == 0 {
					t.Fatal("control: plain git did not run the planted program; the fixture is not hostile")
				}
				f.clearMarkers(t)
			}

			o, err := f.postRun(t, 9)
			if got := f.marked(t); len(got) != 0 {
				t.Fatalf("host-side git ran programs from the worker's repository: %v", got)
			}
			if sc.refuse {
				if err == nil {
					t.Fatal("a tampered worktree was not refused")
				}
				if out := git(t, f.remote, "for-each-ref"); out != "" {
					t.Fatalf("something was pushed for a refused worktree: %s", out)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if o.ahead < 1 {
				t.Errorf("commits ahead = %d, want at least the worker commit", o.ahead)
			}
			if o.eval.LinesChanged == 0 {
				t.Errorf("risk check saw no changed lines (it must diff against the pinned base commit)")
			}
			f.checkPushed(t, o)
			if _, statErr := os.Stat(o.res.PatchPath); statErr != nil {
				t.Errorf("no operator patch: %v", statErr)
			}
		})
	}
}

// A gitlink in the worker's commit is data: it is pushed as such, with no refusal.
func TestPostRunGitlinkIsJustData(t *testing.T) {
	f := newFixture(t)
	for _, sc := range hostileScenarios() {
		if sc.name == "nested repository committed as a gitlink" {
			sc.setup(t, f)
		}
	}
	f.clearMarkers(t)
	o, err := f.postRun(t, 10)
	if err != nil {
		t.Fatal(err)
	}
	if out := git(t, f.remote, "ls-tree", o.push, "sub"); !strings.HasPrefix(out, "160000 commit ") {
		t.Fatalf("pushed tree entry for sub = %q, want a gitlink", out)
	}
	if got := f.marked(t); len(got) != 0 {
		t.Fatalf("ran programs: %v", got)
	}
}

// Uncommitted workflow files are read in Go: a symlink anywhere in the path, a
// special file, or a huge file is skipped, never followed or read.
func TestPostRunUncommittedWorkflowReadIsSafe(t *testing.T) {
	f := newFixture(t)
	secret := filepath.Join(f.root, "secret.txt")
	put(t, secret, "TOP-SECRET-CONTENT\n", 0o644)
	wf := filepath.Join(f.wt, ".github/workflows")
	// old.yml: a tracked workflow replaced by a symlink to a file outside the worktree.
	_ = os.Remove(filepath.Join(wf, "old.yml"))
	if err := os.Symlink(secret, filepath.Join(wf, "old.yml")); err != nil {
		t.Fatal(err)
	}
	// extra.yml: a regular file, but over the size limit.
	put(t, filepath.Join(wf, "extra.yml"), strings.Repeat("x", maxWorkflowFileBytes+1), 0o644)
	// huge nested dir symlink: .github/workflows/dir -> outside folder with a workflow.
	outside := filepath.Join(f.root, "outside")
	put(t, filepath.Join(outside, "evil.yml"), "TOP-SECRET-DIR\n", 0o644)
	if err := os.Symlink(outside, filepath.Join(wf, "dir")); err != nil {
		t.Fatal(err)
	}

	o, err := f.postRun(t, 11)
	if err != nil {
		t.Fatal(err)
	}
	patch, _ := os.ReadFile(o.res.PatchPath)
	if strings.Contains(string(patch), "TOP-SECRET") {
		t.Fatalf("a symlink target was read into the operator patch:\n%s", patch)
	}
	skipped := strings.Join(o.res.Skipped, "\n")
	for _, want := range []string{"old.yml", "extra.yml", "workflows/dir"} {
		if !strings.Contains(skipped, want) {
			t.Errorf("Skipped = %q, want it to name %s", skipped, want)
		}
	}
	f.checkPushed(t, o)

	// A symlinked .github directory is not walked either.
	f2 := newFixture(t)
	if err := os.RemoveAll(filepath.Join(f2.wt, ".github")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(f2.wt, ".github")); err != nil {
		t.Fatal(err)
	}
	put(t, filepath.Join(outside, "workflows", "stolen.yml"), "TOP-SECRET-GITHUB\n", 0o644)
	o2, err := f2.postRun(t, 12)
	if err != nil {
		t.Fatal(err)
	}
	if o2.res != nil {
		if p, _ := os.ReadFile(o2.res.PatchPath); strings.Contains(string(p), "TOP-SECRET") {
			t.Fatalf("a symlinked .github directory was followed:\n%s", p)
		}
	}
}
