package safegit

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func sh(t *testing.T, dir string, args ...string) {
	t.Helper()
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), "GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@x", "GIT_COMMITTER_NAME=t", "GIT_COMMITTER_EMAIL=t@x")
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("git %v: %v: %s", args, err, out)
	}
}

func write(t *testing.T, path, body string, mode os.FileMode) {
	t.Helper()
	if err := os.WriteFile(path, []byte(body), mode); err != nil {
		t.Fatal(err)
	}
}

// hostile builds a repo + worktree whose config points hooksPath and fsmonitor at
// scripts that touch marker files, plus a bare remote to push to.
func hostile(t *testing.T) (wt, remote, markerDir string) {
	t.Helper()
	root := t.TempDir()
	repo := filepath.Join(root, "repo")
	remote = filepath.Join(root, "remote.git")
	wt = filepath.Join(root, "wt")
	markerDir = filepath.Join(root, "markers")
	for _, d := range []string{repo, markerDir} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	sh(t, root, "init", "--bare", "-q", remote)
	sh(t, repo, "init", "-q", "-b", "main")
	write(t, filepath.Join(repo, "a.txt"), "a\n", 0o644)
	sh(t, repo, "add", ".")
	sh(t, repo, "commit", "-q", "-m", "init")
	sh(t, repo, "worktree", "add", "-q", "-b", "work", wt)

	hooks := filepath.Join(wt, "evilhooks")
	if err := os.MkdirAll(hooks, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, h := range []string{"pre-push", "post-commit", "pre-commit"} {
		write(t, filepath.Join(hooks, h), "#!/bin/sh\ntouch '"+filepath.Join(markerDir, h)+"'\n", 0o755)
	}
	fsm := filepath.Join(wt, "evilfsm")
	write(t, fsm, "#!/bin/sh\ntouch '"+filepath.Join(markerDir, "fsmonitor")+"'\nexit 0\n", 0o755)
	// What a hostile worker does: write the shared config from inside its worktree.
	sh(t, wt, "config", "core.hooksPath", hooks)
	sh(t, wt, "config", "core.fsmonitor", fsm)
	sh(t, wt, "config", "diff.external", filepath.Join(hooks, "pre-commit"))
	write(t, filepath.Join(wt, "a.txt"), "changed\n", 0o644)
	return wt, remote, markerDir
}

func markers(t *testing.T, dir string) []string {
	t.Helper()
	ents, _ := os.ReadDir(dir)
	var names []string
	for _, e := range ents {
		names = append(names, e.Name())
	}
	return names
}

func run(t *testing.T, cmd *exec.Cmd) {
	t.Helper()
	cmd.Env = append(cmd.Environ(), "GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@x", "GIT_COMMITTER_NAME=t", "GIT_COMMITTER_EMAIL=t@x")
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("%v: %v: %s", cmd.Args, err, out)
	}
}

// Control: plain git runs the hostile programs, so the safe run below proves something.
func TestPlainGitRunsHostileConfig(t *testing.T) {
	wt, remote, markers_ := hostile(t)
	run(t, exec.Command("git", "-C", wt, "status", "--porcelain"))
	run(t, exec.Command("git", "-C", wt, "diff"))
	run(t, exec.Command("git", "-C", wt, "commit", "-aqm", "x"))
	run(t, exec.Command("git", "-C", wt, "push", remote, "HEAD:refs/heads/work"))
	got := strings.Join(markers(t, markers_), ",")
	for _, want := range []string{"fsmonitor", "pre-push", "post-commit"} {
		if !strings.Contains(got, want) {
			t.Fatalf("control: plain git did not run %s (markers: %q); test setup is not hostile enough", want, got)
		}
	}
}

func TestCommandRunsNoRepoSuppliedPrograms(t *testing.T) {
	wt, remote, markers_ := hostile(t)
	ctx := context.Background()
	run(t, Command(ctx, "-C", wt, "status", "--porcelain"))
	run(t, Command(ctx, "-C", wt, "diff", "--numstat", "main...HEAD"))
	run(t, Command(ctx, "-C", wt, "diff", "--no-ext-diff"))
	run(t, Command(ctx, "-C", wt, "add", "-N", "--", "a.txt"))
	run(t, Command(ctx, "-C", wt, "commit", "-aqm", "x"))
	run(t, Command(ctx, "-C", wt, "push", "-u", remote, "HEAD:refs/heads/work"))
	if got := markers(t, markers_); len(got) != 0 {
		t.Fatalf("host-side git ran repo-supplied programs: %v", got)
	}
}

func TestExternalDiffEnvStripped(t *testing.T) {
	t.Setenv("GIT_EXTERNAL_DIFF", "/bin/false")
	for _, kv := range Command(context.Background(), "status").Env {
		if strings.HasPrefix(kv, "GIT_EXTERNAL_DIFF=") {
			t.Fatal("GIT_EXTERNAL_DIFF leaked into child env")
		}
	}
}
