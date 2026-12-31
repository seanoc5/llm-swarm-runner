package safegit

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The scratch repository reads the worker's commits through alternates and never
// consults the shared repository's branch names or the worker's folders.
func TestScratchReadsWorkerHeadAndPinnedBase(t *testing.T) {
	f := linked(t)
	if err := os.Remove(filepath.Join(f.wt, ".gitattributes")); err != nil {
		t.Fatal(err)
	}
	tr, err := Pin(f.wt, f.repo, "main")
	if err != nil {
		t.Fatal(err)
	}
	baseWas := strings.TrimSpace(gitOut(t, f.repo, "rev-parse", "main"))
	write(t, filepath.Join(f.wt, "b.txt"), "b\n", 0o644)
	sh(t, f.wt, "add", "b.txt")
	sh(t, f.wt, "commit", "-q", "-m", "worker")
	workerHead := strings.TrimSpace(gitOut(t, f.wt, "rev-parse", "HEAD"))
	// A worker with a writable .git moves main onto its own commit.
	sh(t, f.repo, "update-ref", "refs/heads/main", workerHead)

	ctx := context.Background()
	sc, err := tr.NewScratch(ctx)
	if err != nil {
		t.Fatal(err)
	}
	dir := sc.Dir
	if sc.Head != workerHead || sc.Base != baseWas {
		t.Fatalf("Head/Base = %s/%s, want %s/%s", sc.Head, sc.Base, workerHead, baseWas)
	}
	n, err := sc.CommitsAhead(ctx, sc.Head)
	if err != nil || n != 1 {
		t.Fatalf("CommitsAhead = %d, %v; want 1 despite main having moved", n, err)
	}
	out, err := sc.Numstat(ctx, sc.Head)
	if err != nil || !strings.Contains(string(out), "1\t0\tb.txt") {
		t.Fatalf("Numstat = %q, %v", out, err)
	}
	if err := sc.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(dir); !os.IsNotExist(err) {
		t.Fatalf("scratch folder %s still exists after Close (%v)", dir, err)
	}
}

func TestScratchPushSendsExactlyTheCommit(t *testing.T) {
	f := linked(t)
	os.Remove(filepath.Join(f.wt, ".gitattributes"))
	tr, err := Pin(f.wt, f.repo, "main")
	if err != nil {
		t.Fatal(err)
	}
	write(t, filepath.Join(f.wt, "a.txt"), "changed\n", 0o644)
	sh(t, f.wt, "commit", "-q", "-am", "worker")
	want := strings.TrimSpace(gitOut(t, f.wt, "rev-parse", "HEAD"))
	ctx := context.Background()
	sc, err := tr.NewScratch(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer sc.Close()
	if out, err := sc.Push(ctx, f.remote, sc.Head, "fix/x"); err != nil {
		t.Fatalf("push: %v: %s", err, out)
	}
	if got := strings.TrimSpace(gitOut(t, f.remote, "rev-parse", "refs/heads/fix/x")); got != want {
		t.Fatalf("remote branch = %s, want %s", got, want)
	}
	if _, err := sc.Push(ctx, f.remote, "main", "x"); err == nil {
		t.Fatal("Push accepted a branch name instead of a commit id")
	}
}

func TestNewScratchRefusesTamperedWorktree(t *testing.T) {
	f := linked(t)
	tr, err := Pin(f.wt, f.repo, "main")
	if err != nil {
		t.Fatal(err)
	}
	repointDotGit(t, f)
	if sc, err := tr.NewScratch(context.Background()); err == nil {
		sc.Close()
		t.Fatal("NewScratch accepted a repointed .git")
	}
}

func TestScratchIgnoresHostileSharedConfig(t *testing.T) {
	wt, remote, markerDir := hostile(t)
	_ = wt
	// hostile() makes a linked worktree of an unpinned repo; pin it via its pointers.
	repo := filepath.Join(filepath.Dir(wt), "repo")
	tr, err := Pin(wt, repo, "main")
	if err != nil {
		t.Fatal(err)
	}
	sh(t, wt, "-c", "core.hooksPath=/dev/null", "commit", "-q", "-am", "worker")
	// The setup commit above is plain git and trips the hostile fsmonitor; start counting after it.
	for _, m := range markers(t, markerDir) {
		os.Remove(filepath.Join(markerDir, m))
	}
	ctx := context.Background()
	sc, err := tr.NewScratch(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer sc.Close()
	if _, err := sc.Numstat(ctx, sc.Head); err != nil {
		t.Fatal(err)
	}
	if out, err := sc.Push(ctx, remote, sc.Head, "work"); err != nil {
		t.Fatalf("push: %v: %s", err, out)
	}
	if got := markers(t, markerDir); len(got) != 0 {
		t.Fatalf("scratch calls ran programs from the shared config: %v", got)
	}
}

// A worker can write objects/info/commit-graph into the shared objects folder, and git
// trusts its parent links. Every call must switch the graph (and multi-pack-index) off.
func TestScratchCallsDisableCommitGraph(t *testing.T) {
	s := &Scratch{Dir: t.TempDir()}
	args := strings.Join(s.Command(context.Background(), "merge-base", "a", "b").Args, " ")
	for _, want := range []string{"-c core.commitGraph=false", "-c core.multiPackIndex=false"} {
		if !strings.Contains(args, want) {
			t.Fatalf("scratch command lacks %q: %s", want, args)
		}
	}
	if got := strings.Join(Command(context.Background(), "status").Args, " "); !strings.Contains(got, "core.commitGraph=false") {
		t.Fatalf("plain Command lacks core.commitGraph=false: %s", got)
	}
}
