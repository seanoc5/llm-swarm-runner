package safegit

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// linkedFixture is a repo with a linked worktree (the shape swarmd uses), a bare
// remote, a directory for marker files, and a "forged" git folder: a clone whose
// config defines filter.x.clean as a script that touches a marker, which a hostile
// worker would build and then point the worktree at. The worktree carries a
// .gitattributes that applies that filter to every file.
type linkedFixture struct {
	repo, wt, remote, forged, markerDir string
}

func linked(t *testing.T) linkedFixture {
	t.Helper()
	root := t.TempDir()
	f := linkedFixture{
		repo:      filepath.Join(root, "repo"),
		wt:        filepath.Join(root, "wt"),
		remote:    filepath.Join(root, "remote.git"),
		forged:    filepath.Join(root, "forged.git"),
		markerDir: filepath.Join(root, "markers"),
	}
	if err := os.MkdirAll(f.repo, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(f.markerDir, 0o755); err != nil {
		t.Fatal(err)
	}
	sh(t, root, "init", "--bare", "-q", f.remote)
	sh(t, f.repo, "init", "-q", "-b", "main")
	write(t, filepath.Join(f.repo, "a.txt"), "a\n", 0o644)
	sh(t, f.repo, "add", ".")
	sh(t, f.repo, "commit", "-q", "-m", "init")
	sh(t, f.repo, "worktree", "add", "-q", "-b", "work", f.wt)

	clean := filepath.Join(root, "clean.sh")
	write(t, clean, "#!/bin/sh\ntouch '"+filepath.Join(f.markerDir, "filter")+"'\ncat\n", 0o755)
	sh(t, root, "clone", "-q", "--bare", f.repo, f.forged)
	sh(t, f.forged, "config", "core.bare", "false") // a bare config would make git refuse a work tree
	sh(t, f.forged, "config", "filter.x.clean", clean)
	write(t, filepath.Join(f.wt, ".gitattributes"), "* filter=x\n", 0o644)
	write(t, filepath.Join(f.wt, "a.txt"), "changed\n", 0o644)
	return f
}

// worker actions: what a hostile worker does with the pointer files it can write.
func repointDotGit(t *testing.T, f linkedFixture) {
	t.Helper()
	write(t, filepath.Join(f.wt, ".git"), "gitdir: "+f.forged+"\n", 0o644)
}

func repointCommondir(t *testing.T, f linkedFixture, admin string) {
	t.Helper()
	write(t, filepath.Join(admin, "commondir"), f.forged+"\n", 0o644)
}

// hostCalls runs the host-side calls the dispatcher makes after a worker. With
// mustRun false it asserts each call is refused; with true it clears the refusal
// so the pinned environment is tested on its own.
func hostCalls(t *testing.T, tr *Tree, remote string, mustRun bool) {
	t.Helper()
	ctx := context.Background()
	calls := [][]string{
		{"status", "--porcelain"},
		{"diff", "--no-ext-diff", "HEAD"},
		{"add", "-N", "--", "a.txt"},
		{"add", "-A"},
		{"push", remote, "HEAD:refs/heads/work"},
	}
	for _, args := range calls {
		cmd := tr.Command(ctx, args...)
		if mustRun {
			cmd.Err = nil // pretend Check passed: only the pinned environment protects us
		}
		out, err := cmd.CombinedOutput()
		if !mustRun && err == nil {
			t.Fatalf("git %v ran against a tampered worktree; output: %s", args, out)
		}
	}
}

func TestPinResolvesLinkedWorktree(t *testing.T) {
	f := linked(t)
	tr, err := Pin(f.wt, f.repo, "main")
	if err != nil {
		t.Fatal(err)
	}
	wantCommon, _ := filepath.EvalSymlinks(filepath.Join(f.repo, ".git"))
	gotCommon, _ := filepath.EvalSymlinks(tr.CommonDir)
	if gotCommon != wantCommon {
		t.Errorf("CommonDir = %s, want %s", gotCommon, wantCommon)
	}
	if !strings.HasPrefix(tr.GitDir, filepath.Join(tr.CommonDir, "worktrees")) {
		t.Errorf("GitDir = %s, want a folder under %s/worktrees", tr.GitDir, tr.CommonDir)
	}
	if err := tr.Check(); err != nil {
		t.Errorf("untouched worktree failed Check: %v", err)
	}
}

func TestRepointedDotGitFileRunsNothing(t *testing.T) {
	f := linked(t)
	tr, err := Pin(f.wt, f.repo, "main")
	if err != nil {
		t.Fatal(err)
	}

	repointDotGit(t, f)

	// Control: git that trusts the worktree's .git file runs the forged filter.
	run(t, exec.Command("git", "-C", f.wt, "add", "a.txt"))
	if got := markers(t, f.markerDir); len(got) == 0 {
		t.Fatal("control: plain git did not run the forged filter; the fixture is not hostile")
	}
	if err := os.Remove(filepath.Join(f.markerDir, "filter")); err != nil {
		t.Fatal(err)
	}

	if err := tr.Check(); err == nil || !strings.Contains(err.Error(), ".git file") {
		t.Fatalf("Check on repointed .git = %v, want an error naming the .git file", err)
	}
	// Layer 1: the Tree refuses to start git at all.
	hostCalls(t, tr, f.remote, false)
	// Layer 2: even with the refusal bypassed, the pinned folders mean the forged config is never read.
	hostCalls(t, tr, f.remote, true)
	if got := markers(t, f.markerDir); len(got) != 0 {
		t.Fatalf("host-side git ran a program from the forged git folder: %v", got)
	}
}

func TestRepointedCommondirRunsNothing(t *testing.T) {
	f := linked(t)
	tr, err := Pin(f.wt, f.repo, "main")
	if err != nil {
		t.Fatal(err)
	}

	repointCommondir(t, f, tr.GitDir)

	run(t, exec.Command("git", "-C", f.wt, "add", "a.txt"))
	if got := markers(t, f.markerDir); len(got) == 0 {
		t.Fatal("control: plain git did not run the forged filter via commondir; the fixture is not hostile")
	}
	if err := os.Remove(filepath.Join(f.markerDir, "filter")); err != nil {
		t.Fatal(err)
	}

	if err := tr.Check(); err == nil || !strings.Contains(err.Error(), "commondir") {
		t.Fatalf("Check on repointed commondir = %v, want an error naming commondir", err)
	}
	hostCalls(t, tr, f.remote, false)
	hostCalls(t, tr, f.remote, true)
	if got := markers(t, f.markerDir); len(got) != 0 {
		t.Fatalf("host-side git ran a program from the forged git folder: %v", got)
	}
}

func TestRepointedGitdirFileFailsCheck(t *testing.T) {
	f := linked(t)
	tr, err := Pin(f.wt, f.repo, "main")
	if err != nil {
		t.Fatal(err)
	}
	write(t, filepath.Join(tr.GitDir, "gitdir"), filepath.Join(f.forged, ".git")+"\n", 0o644)
	if err := tr.Check(); err == nil || !strings.Contains(err.Error(), "gitdir") {
		t.Fatalf("Check on repointed gitdir = %v, want an error naming gitdir", err)
	}
}

func TestDeletedPointerFileFailsCheck(t *testing.T) {
	f := linked(t)
	tr, err := Pin(f.wt, f.repo, "main")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(tr.GitDir, "commondir")); err != nil {
		t.Fatal(err)
	}
	if err := tr.Check(); err == nil {
		t.Fatal("Check passed after commondir was deleted")
	}
}

// The ordinary path still works: commit, push and the read-only queries on a
// pinned, untouched worktree.
func TestPinnedCommandNormalCommitAndPush(t *testing.T) {
	f := linked(t)
	if err := os.Remove(filepath.Join(f.wt, ".gitattributes")); err != nil {
		t.Fatal(err)
	}
	tr, err := Pin(f.wt, f.repo, "main")
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	run(t, tr.Command(ctx, "status", "--porcelain"))
	run(t, tr.Command(ctx, "add", "-A"))
	run(t, tr.Command(ctx, "commit", "-qm", "x"))
	run(t, tr.Command(ctx, "push", "-u", f.remote, "HEAD:refs/heads/work"))
	out, err := tr.Command(ctx, "rev-list", "--count", "main..HEAD").Output()
	if err != nil || strings.TrimSpace(string(out)) != "1" {
		t.Fatalf("rev-list = %q, %v; want 1", out, err)
	}
	if err := tr.Check(); err != nil {
		t.Fatalf("Check after normal commit: %v", err)
	}
}

func TestPinnedCommandReplacesInheritedRepoVariables(t *testing.T) {
	f := linked(t)
	tr, err := Pin(f.wt, f.repo, "main")
	if err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"} {
		t.Setenv(k, "/nonexistent/"+k)
	}
	want := map[string]string{"GIT_DIR": tr.GitDir, "GIT_COMMON_DIR": tr.CommonDir, "GIT_WORK_TREE": tr.Path}
	seen := map[string]int{}
	for _, kv := range tr.Command(context.Background(), "status").Env {
		k, v, _ := strings.Cut(kv, "=")
		if k == "GIT_INDEX_FILE" {
			t.Errorf("inherited GIT_INDEX_FILE leaked: %s", kv)
		}
		if w, ok := want[k]; ok {
			seen[k]++
			if v != w {
				t.Errorf("%s = %s, want pinned %s", k, v, w)
			}
		}
	}
	for k := range want {
		if seen[k] != 1 {
			t.Errorf("%s appears %d times in child env, want exactly 1", k, seen[k])
		}
	}
	// The plain Command drops them too, so a stray GIT_DIR cannot redirect it.
	for _, kv := range Command(context.Background(), "status").Env {
		if strings.HasPrefix(kv, "GIT_DIR=") || strings.HasPrefix(kv, "GIT_WORK_TREE=") {
			t.Errorf("plain Command leaked %s", kv)
		}
	}
}

func TestPinPlainCheckout(t *testing.T) {
	root := t.TempDir()
	sh(t, root, "init", "-q", "-b", "main")
	tr, err := Pin(root, root, "main")
	if err != nil {
		t.Fatal(err)
	}
	if tr.GitDir != filepath.Join(root, ".git") || tr.CommonDir != tr.GitDir {
		t.Errorf("plain checkout pinned to %s / %s", tr.GitDir, tr.CommonDir)
	}
	if err := tr.Check(); err != nil {
		t.Error(err)
	}
}
