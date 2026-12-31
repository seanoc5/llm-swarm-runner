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
	want := strings.TrimSpace(gitOut(t, f.repo, "rev-parse", "main"))
	if tr.BaseSHA != want {
		t.Errorf("BaseSHA = %s, want main's commit %s", tr.BaseSHA, want)
	}
}

func TestRepointedDotGitFileIsRefused(t *testing.T) {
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
	// The host never reads HEAD, or makes a scratch repository, for a tampered worktree.
	if _, err := tr.NewScratch(context.Background()); err == nil || !strings.Contains(err.Error(), ".git file") {
		t.Fatalf("NewScratch on repointed .git = %v, want a refusal", err)
	}
	if got := markers(t, f.markerDir); len(got) != 0 {
		t.Fatalf("host-side git ran a program from the forged git folder: %v", got)
	}
}

func TestRepointedCommondirIsRefused(t *testing.T) {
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
	if _, err := tr.NewScratch(context.Background()); err == nil {
		t.Fatal("NewScratch accepted a repointed commondir")
	}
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

func TestPinPlainCheckout(t *testing.T) {
	root := t.TempDir()
	sh(t, root, "init", "-q", "-b", "main")
	write(t, filepath.Join(root, "a.txt"), "a\n", 0o644)
	sh(t, root, "add", ".")
	sh(t, root, "commit", "-q", "-m", "init")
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
	t.Run("base that does not resolve", func(t *testing.T) {
		f := linked(t)
		if _, err := Pin(f.wt, f.repo, "no-such-branch"); err == nil {
			t.Fatal("Pin accepted a base ref that is not a commit")
		}
	})
	t.Run("base that looks like an option", func(t *testing.T) {
		f := linked(t)
		if _, err := Pin(f.wt, f.repo, "--all"); err == nil {
			t.Fatal("Pin accepted a base ref that starts with a dash")
		}
	})
}

func gitOut(t *testing.T, dir string, args ...string) string {
	t.Helper()
	out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).Output()
	if err != nil {
		t.Fatalf("git %v: %v", args, err)
	}
	return string(out)
}
