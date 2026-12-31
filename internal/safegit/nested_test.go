package safegit

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

var rearmN int

// cleanLinked is linked() minus the forged-git-folder bits this file does not use:
// an untouched worktree on branch work, pinned against base main.
func cleanLinked(t *testing.T) (linkedFixture, *Tree) {
	t.Helper()
	f := linked(t)
	if err := os.Remove(filepath.Join(f.wt, ".gitattributes")); err != nil {
		t.Fatal(err)
	}
	sh(t, f.wt, "checkout", "--", "a.txt")
	tr, err := Pin(f.wt, f.repo, "main")
	if err != nil {
		t.Fatal(err)
	}
	return f, tr
}

// hostileSub builds a nested repository at <wt>/<rel> whose own config defines a
// clean filter (touching a marker) that its own info/attributes applies to every
// file. This is what a worker can create inside its worktree.
func hostileSub(t *testing.T, f linkedFixture, rel string) string {
	t.Helper()
	sub := filepath.Join(f.wt, filepath.FromSlash(rel))
	if err := os.MkdirAll(sub, 0o755); err != nil {
		t.Fatal(err)
	}
	sh(t, sub, "init", "-q", "-b", "main")
	write(t, filepath.Join(sub, "f.txt"), "x\n", 0o644)
	sh(t, sub, "add", "f.txt")
	sh(t, sub, "commit", "-q", "-m", "sub")
	clean := filepath.Join(filepath.Dir(f.markerDir), "sub-clean.sh")
	write(t, clean, "#!/bin/sh\ntouch '"+filepath.Join(f.markerDir, "subfilter")+"'\ncat\n", 0o755)
	sh(t, sub, "config", "filter.y.clean", clean)
	write(t, filepath.Join(sub, ".git", "info", "attributes"), "* filter=y\n", 0o644)
	rearm(t, sub)
	return sub
}

// rearm gives f.txt a new modification time with the same content, so the next git
// that looks inside the nested repo must compare content, which runs the clean filter.
// A git that refreshed the nested index on an earlier run would otherwise skip it.
func rearm(t *testing.T, sub string) {
	t.Helper()
	rearmN++
	later := time.Now().Add(time.Hour + time.Duration(rearmN)*time.Minute)
	if err := os.Chtimes(filepath.Join(sub, "f.txt"), later, later); err != nil {
		t.Fatal(err)
	}
}

func clearMarkers(t *testing.T, dir string) {
	t.Helper()
	for _, m := range markers(t, dir) {
		if err := os.Remove(filepath.Join(dir, m)); err != nil {
			t.Fatal(err)
		}
	}
}

// commitGitlink commits <rel> as a gitlink, with a .gitmodules that sets
// ignore=none (the override that defeats a diff.ignoreSubmodules setting).
func commitGitlink(t *testing.T, f linkedFixture, rel string) {
	t.Helper()
	write(t, filepath.Join(f.wt, ".gitmodules"),
		"[submodule \""+rel+"\"]\n\tpath = "+rel+"\n\turl = ./"+rel+"\n\tignore = none\n", 0o644)
	sh(t, f.wt, "add", ".gitmodules", rel)
	sh(t, f.wt, "commit", "-q", "-m", "add "+rel)
}

func TestArgsAddsNestedRepoFlags(t *testing.T) {
	cases := []struct {
		args       []string
		sub, extra string
	}{
		{[]string{"status", "--porcelain"}, "status", "--ignore-submodules=all"},
		{[]string{"-C", "/x", "diff", "--name-only", "HEAD"}, "diff", "--ignore-submodules=all"},
		{[]string{"-c", "a.b=c", "diff", "--numstat"}, "diff", "--ignore-submodules=all"},
		{[]string{"push", "-u", "url", "HEAD:x"}, "push", "--recurse-submodules=no"},
	}
	for _, c := range cases {
		got := Args(c.args...)
		i := slices.Index(got, c.sub)
		if i < 0 || i+1 >= len(got) || got[i+1] != c.extra {
			t.Errorf("Args(%v) = %v; want %s right after %s", c.args, got, c.extra, c.sub)
		}
	}
	if got := Args("add", "-A"); slices.Contains(got, "--ignore-submodules=all") {
		t.Errorf("Args(add) got a diff flag: %v", got)
	}
}

// The reported hole: a committed gitlink whose own config/attributes run a
// program. Plain git runs it; the host calls must not.
func TestNestedRepoGitlinkRunsNothing(t *testing.T) {
	f, tr := cleanLinked(t)
	ctx := context.Background()
	sub := hostileSub(t, f, "sub")
	commitGitlink(t, f, "sub")

	for _, args := range [][]string{{"status", "--porcelain"}, {"diff", "--name-only", "HEAD"}} {
		rearm(t, sub)
		run(t, exec.Command("git", append([]string{"-C", f.wt}, args...)...))
		if got := markers(t, f.markerDir); len(got) == 0 {
			t.Fatalf("control: plain git %v did not run the nested repo's filter; the fixture is not hostile", args)
		}
		clearMarkers(t, f.markerDir)
	}

	for _, args := range [][]string{
		{"status", "--porcelain"},
		{"diff", "--name-only", "HEAD"},
		{"diff", "--numstat", "main...HEAD"},
		{"diff", "--no-ext-diff", "main"},
	} {
		rearm(t, sub)
		if out, err := tr.Command(ctx, args...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
	}
	// add and push are refused outright (the gitlink is new); with that refusal
	// bypassed, the calls themselves must still run nothing from the nested repo.
	for _, args := range [][]string{{"add", "-A"}, {"push", f.remote, "HEAD:refs/heads/work"}} {
		cmd := tr.Command(ctx, args...)
		if cmd.Err == nil {
			t.Fatalf("git %v was allowed although the worker added a gitlink", args)
		}
		cmd.Err = nil
		rearm(t, sub)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v (refusal bypassed): %v: %s", args, err, out)
		}
	}
	if got := markers(t, f.markerDir); len(got) != 0 {
		t.Fatalf("host-side git ran a program from the nested repository: %v", got)
	}
}

func TestAddedGitlinkRefused(t *testing.T) {
	ctx := context.Background()
	t.Run("committed", func(t *testing.T) {
		f, tr := cleanLinked(t)
		hostileSub(t, f, "sub")
		commitGitlink(t, f, "sub")
		err := tr.CheckNested(ctx)
		if err == nil || !strings.Contains(err.Error(), "gitlink at sub") {
			t.Fatalf("CheckNested = %v, want a refusal naming the gitlink at sub", err)
		}
		for _, args := range [][]string{{"add", "-A"}, {"checkout", "main", "--", "a.txt"}, {"commit", "-m", "x"}, {"push", f.remote, "HEAD:x"}} {
			if tr.Command(ctx, args...).Err == nil {
				t.Errorf("git %v not refused", args)
			}
		}
	})
	t.Run("staged only", func(t *testing.T) {
		f, tr := cleanLinked(t)
		hostileSub(t, f, "sub")
		sh(t, f.wt, "add", "sub")
		if err := tr.CheckNested(ctx); err == nil || !strings.Contains(err.Error(), "index") {
			t.Fatalf("CheckNested = %v, want a refusal naming the index", err)
		}
	})
	t.Run("plain worktree still fine", func(t *testing.T) {
		f, tr := cleanLinked(t)
		write(t, filepath.Join(f.wt, "b.txt"), "b\n", 0o644)
		if err := tr.CheckNested(ctx); err != nil {
			t.Fatalf("CheckNested on a worktree with no nested repo: %v", err)
		}
	})
}

func TestUntrackedNestedRepoRefused(t *testing.T) {
	ctx := context.Background()
	for _, rel := range []string{"sub", "deep/er/sub"} {
		f, tr := cleanLinked(t)
		hostileSub(t, f, rel)
		err := tr.CheckNested(ctx)
		if err == nil || !strings.Contains(err.Error(), "untracked nested repository at "+rel) {
			t.Fatalf("%s: CheckNested = %v, want an untracked-nested-repository refusal", rel, err)
		}
		cmd := tr.Command(ctx, "add", "-A")
		if cmd.Err == nil {
			t.Fatalf("%s: git add -A not refused", rel)
		}
		// The refusal means nothing was staged, so no nested repo reached the index.
		out, err := exec.Command("git", "-C", f.repo, "--git-dir", tr.GitDir, "ls-files", "-s").Output()
		if err == nil && strings.Contains(string(out), "160000") {
			t.Fatalf("%s: a gitlink was staged: %s", rel, out)
		}
	}
}

// withSubmodule: a repo whose base (main) already has a submodule at libs/sub,
// a linked worktree with it checked out, pinned against main.
func withSubmodule(t *testing.T) (f linkedFixture, tr *Tree, sub string) {
	t.Helper()
	root := t.TempDir()
	f = linkedFixture{
		repo: filepath.Join(root, "repo"), wt: filepath.Join(root, "wt"),
		remote: filepath.Join(root, "remote.git"), markerDir: filepath.Join(root, "markers"),
	}
	subrepo := filepath.Join(root, "subrepo")
	for _, d := range []string{f.repo, subrepo, f.markerDir} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	sh(t, root, "init", "--bare", "-q", f.remote)
	sh(t, subrepo, "init", "-q", "-b", "main")
	write(t, filepath.Join(subrepo, "s.txt"), "s\n", 0o644)
	sh(t, subrepo, "add", ".")
	sh(t, subrepo, "commit", "-q", "-m", "sub")
	sh(t, f.repo, "init", "-q", "-b", "main")
	write(t, filepath.Join(f.repo, "a.txt"), "a\n", 0o644)
	sh(t, f.repo, "add", ".")
	sh(t, f.repo, "commit", "-q", "-m", "init")
	sh(t, f.repo, "-c", "protocol.file.allow=always", "submodule", "add", "-q", subrepo, "libs/sub")
	sh(t, f.repo, "commit", "-q", "-m", "add submodule")
	sh(t, f.repo, "worktree", "add", "-q", "-b", "work", f.wt)
	sh(t, f.wt, "-c", "protocol.file.allow=always", "submodule", "update", "--init", "-q")
	var err error
	if tr, err = Pin(f.wt, f.repo, "main"); err != nil {
		t.Fatal(err)
	}
	return f, tr, filepath.Join(f.wt, "libs", "sub")
}

func TestRepoWithSubmoduleInBaseStillWorks(t *testing.T) {
	f, tr, _ := withSubmodule(t)
	ctx := context.Background()
	if err := tr.CheckNested(ctx); err != nil {
		t.Fatalf("CheckNested on an unchanged base submodule: %v", err)
	}
	write(t, filepath.Join(f.wt, "a.txt"), "changed\n", 0o644)
	run(t, tr.Command(ctx, "status", "--porcelain"))
	run(t, tr.Command(ctx, "diff", "--name-only", "HEAD"))
	run(t, tr.Command(ctx, "add", "-A"))
	run(t, tr.Command(ctx, "commit", "-qm", "x"))
	run(t, tr.Command(ctx, "push", "-u", f.remote, "HEAD:refs/heads/work"))
	run(t, tr.Command(ctx, "diff", "--numstat", "main...HEAD"))
}

func TestChangedBaseSubmoduleRefused(t *testing.T) {
	f, tr, sub := withSubmodule(t)
	sh(t, sub, "commit", "-q", "--allow-empty", "-m", "moved")
	sh(t, f.wt, "add", "libs/sub")
	if err := tr.CheckNested(context.Background()); err == nil || !strings.Contains(err.Error(), "libs/sub") {
		t.Fatalf("CheckNested after moving a submodule commit = %v, want a refusal naming libs/sub", err)
	}
}

func TestSwappedSubmoduleGitFolderRefused(t *testing.T) {
	_, tr, sub := withSubmodule(t)
	// The worker replaces the submodule's pointer file with a repository of its own.
	if err := os.Remove(filepath.Join(sub, ".git")); err != nil {
		t.Fatal(err)
	}
	sh(t, sub, "init", "-q", "-b", "main")
	err := tr.CheckNested(context.Background())
	if err == nil || !strings.Contains(err.Error(), "libs/sub") {
		t.Fatalf("CheckNested with a swapped submodule .git = %v, want a refusal naming libs/sub", err)
	}
}

func TestPinRefusesPointerOutsideProjectRepo(t *testing.T) {
	t.Run(".git file to a foreign folder", func(t *testing.T) {
		f := linked(t)
		repointDotGit(t, f)
		if _, err := Pin(f.wt, f.repo, "main"); err == nil || !strings.Contains(err.Error(), "common git folder") {
			t.Fatalf("Pin = %v, want a refusal naming the common git folder", err)
		}
	})
	t.Run("commondir to a foreign folder", func(t *testing.T) {
		f := linked(t)
		tr, err := Pin(f.wt, f.repo, "main")
		if err != nil {
			t.Fatal(err)
		}
		repointCommondir(t, f, tr.GitDir)
		if _, err := Pin(f.wt, f.repo, "main"); err == nil || !strings.Contains(err.Error(), "common git folder") {
			t.Fatalf("Pin = %v, want a refusal naming the common git folder", err)
		}
	})
	t.Run(".git file to the project repo's own .git", func(t *testing.T) {
		f := linked(t)
		write(t, filepath.Join(f.wt, ".git"), "gitdir: "+filepath.Join(f.repo, ".git")+"\n", 0o644)
		if _, err := Pin(f.wt, f.repo, "main"); err == nil || !strings.Contains(err.Error(), "worktrees/<name>") {
			t.Fatalf("Pin = %v, want a refusal: git folder is not under worktrees/", err)
		}
	})
	t.Run("plain checkout of another repo", func(t *testing.T) {
		other, repo := t.TempDir(), t.TempDir()
		sh(t, other, "init", "-q", "-b", "main")
		sh(t, repo, "init", "-q", "-b", "main")
		if _, err := Pin(other, repo, "main"); err == nil {
			t.Fatal("Pin accepted a checkout that is not the project repo")
		}
	})
	t.Run("empty project repo path", func(t *testing.T) {
		f := linked(t)
		if _, err := Pin(f.wt, "", "main"); err == nil {
			t.Fatal("Pin accepted an empty project repo path")
		}
	})
}
