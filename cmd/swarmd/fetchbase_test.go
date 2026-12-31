package main

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/driver"
	"github.com/seanoc5/llm-swarm-runner/internal/fsm"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

func gitIn(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
	cmd.Env = append(os.Environ(),
		"GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@example.com",
		"GIT_COMMITTER_NAME=t", "GIT_COMMITTER_EMAIL=t@example.com")
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v in %s: %v: %s", args, dir, err, out)
	}
	return strings.TrimSpace(string(out))
}

// fetchBase must move origin/<base> to the remote's tip even though the local base is stale.
func TestFetchBaseRefreshesOriginBase(t *testing.T) {
	root := t.TempDir()
	origin := filepath.Join(root, "origin.git")
	gitIn(t, root, "init", "--bare", "-b", "main", origin)
	local := filepath.Join(root, "local")
	gitIn(t, root, "init", "-b", "main", local)
	gitIn(t, local, "remote", "add", "origin", origin)
	if err := os.WriteFile(filepath.Join(local, "a.txt"), []byte("1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	gitIn(t, local, "add", ".")
	gitIn(t, local, "commit", "-m", "one")
	gitIn(t, local, "push", "origin", "main")

	other := filepath.Join(root, "other")
	gitIn(t, root, "clone", origin, other)
	if err := os.WriteFile(filepath.Join(other, "b.txt"), []byte("2\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	gitIn(t, other, "add", ".")
	gitIn(t, other, "commit", "-m", "upstream")
	gitIn(t, other, "push", "origin", "main")
	want := gitIn(t, other, "rev-parse", "HEAD")

	d := &Dispatcher{}
	ref, err := d.prepareBase(context.Background(), local, "o/r", "main", "")
	if err != nil || ref != "origin/main" {
		t.Fatalf("prepareBase = %q, %v; want origin/main, nil", ref, err)
	}
	if got := gitIn(t, local, "rev-parse", "origin/main"); got != want {
		t.Errorf("origin/main = %s, want %s", got, want)
	}
	if got := gitIn(t, local, "rev-parse", "main"); got == want {
		t.Errorf("local main should still be stale, got %s", got)
	}
}

// A failed fetch is reported with the local base name so the caller can refuse to repair.
func TestPrepareBaseReportsFetchFailure(t *testing.T) {
	dir := t.TempDir()
	gitIn(t, dir, "init", "-b", "main")
	d := &Dispatcher{}
	ref, err := d.prepareBase(context.Background(), dir, "o/r", "main", "")
	if err == nil {
		t.Fatalf("expected a fetch error with no origin, got ref %q", ref)
	}
	if ref != "main" {
		t.Errorf("ref on failure = %q, want local main", ref)
	}
}

// A repair run whose base fetch fails must stop before the worker starts, and say why,
// instead of comparing the repaired branch with a stale local base (issue #1321).
func TestRepairRunStopsWhenBaseFetchFails(t *testing.T) {
	ctx := context.Background()
	repo := initGitRepo(t)
	tmp := t.TempDir()
	st, err := store.Open(filepath.Join(tmp, "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	rc := &config.RepoConfig{
		Repo: "seanoc5/demo", LocalPath: repo, DefaultBranch: "main", Driver: config.DriverClaude,
		ResourceWeight: 0.5, MaxWorkers: 2,
		Sandbox: config.SandboxConfig{Profile: config.SandboxNoDooD, Image: "img", CPUs: 2, Memory: "4g"},
		Verify:  config.VerifyConfig{Cmd: "true", TimeoutSecs: 10},
	}
	_ = st.UpsertProject(ctx, store.Project{ID: rc.Repo, LocalPath: repo, ConfigSHA: "c1"})
	iss := store.Issue{ProjectID: rc.Repo, Number: 9, State: "eligible", Title: "Fix"}
	_ = st.UpsertIssue(ctx, iss)
	_ = st.InsertRun(ctx, store.Run{ID: "r0", ProjectID: rc.Repo, IssueNumber: 9, PRNumber: 4, Kind: "worker", Driver: "claude", Status: "done"})
	_ = st.UpsertPullRequest(ctx, store.PullRequest{ProjectID: rc.Repo, Number: 4, IssueNumber: 9, FSMState: "ci_wait"})

	ran := false
	drv := &stubDriver{fn: func(context.Context, driver.RunSpec) driver.RunResult {
		ran = true
		return driver.RunResult{}
	}}
	sched := &fsm.Scheduler{
		Cfg:   config.AdmissionConfig{MaxWeight: 4.0},
		Probe: func() (fsm.HostMetrics, error) { return fsm.HostMetrics{Load1: 1, MemAvailMB: 32000, NumCPU: 16}, nil },
	}
	disp := NewDispatcher(st, sched, drv, stubToken{}, &stubGHOps{}, filepath.Join(tmp, "wt"), filepath.Join(tmp, "logs"), "prompt")
	disp.Fetch = func(context.Context, string, string, string, string) error { return errors.New("network down") }
	if launched, reason := disp.DispatchManual(ctx, rc, iss, false, map[int]bool{}); !launched {
		t.Fatalf("expected launch, got %q", reason)
	}
	disp.Wait()

	if ran {
		t.Error("worker ran although the base fetch failed")
	}
	got, _ := st.GetIssue(ctx, rc.Repo, 9)
	if got.State != "blocked" {
		t.Errorf("issue state = %q, want blocked", got.State)
	}
	var n int
	if err := st.DB().QueryRow(`SELECT COUNT(*) FROM events WHERE category = ?`, eventRepairStopped).Scan(&n); err != nil || n != 1 {
		t.Errorf("repair_stopped events = %d (err=%v), want 1", n, err)
	}
}
