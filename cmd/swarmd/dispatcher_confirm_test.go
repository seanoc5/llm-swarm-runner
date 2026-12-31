package main

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/driver"
	"github.com/seanoc5/llm-swarm-runner/internal/fsm"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

// confirmFixture is a dispatcher in api auth mode (so background launches are allowed)
// with a 30s spawn stagger and a controllable clock and ConfirmOpen.
type confirmFixture struct {
	d     *Dispatcher
	st    *store.Store
	rc    *config.RepoConfig
	now   time.Time
	calls map[int]int // ConfirmOpen calls per issue number
	open  map[int]bool
	err   map[int]error
}

func newConfirmFixture(t *testing.T) *confirmFixture {
	t.Helper()
	ctx := context.Background()
	repo := initGitRepo(t)
	tmp := t.TempDir()
	st, err := store.Open(filepath.Join(tmp, "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	rc := &config.RepoConfig{
		Repo: "seanoc5/confirm-test", LocalPath: repo, DefaultBranch: "main",
		Driver: config.DriverClaude, ResourceWeight: 0.5, MaxWorkers: 4,
		Sandbox: config.SandboxConfig{Profile: config.SandboxNoDooD, Image: "img", CPUs: 2, Memory: "4g"},
		Verify:  config.VerifyConfig{Cmd: "true", TimeoutSecs: 10},
	}
	_ = st.UpsertProject(ctx, store.Project{ID: rc.Repo, LocalPath: repo, ConfigSHA: "c1"})
	sched := &fsm.Scheduler{
		Cfg:   config.AdmissionConfig{MaxWeight: 4.0, SpawnStaggerSecs: 30},
		Probe: func() (fsm.HostMetrics, error) { return fsm.HostMetrics{Load1: 1, MemAvailMB: 32000, NumCPU: 16}, nil },
	}
	drv := &stubDriver{fn: func(_ context.Context, _ driver.RunSpec) driver.RunResult { return driver.RunResult{ExitCode: 0} }}
	d := NewDispatcher(st, sched, drv, stubToken{}, &stubGHOps{}, filepath.Join(tmp, "wt"), filepath.Join(tmp, "logs"), "prompt")
	d.AuthMode, d.APIKey = "api", "sk-test"
	d.VerifyRunner = func(_ context.Context, _, _ string) (string, error) { return "ok", nil }
	d.SkipPush = true
	f := &confirmFixture{d: d, st: st, rc: rc, now: time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC),
		calls: map[int]int{}, open: map[int]bool{}, err: map[int]error{}}
	d.Now = func() time.Time { return f.now }
	d.ConfirmOpen = func(_ context.Context, _ *config.RepoConfig, iss store.Issue) (bool, error) {
		f.calls[iss.Number]++
		return f.open[iss.Number], f.err[iss.Number]
	}
	return f
}

func (f *confirmFixture) issue(n int) store.Issue {
	iss := store.Issue{ProjectID: f.rc.Repo, Number: n, State: "eligible", Title: "t"}
	_ = f.st.UpsertIssue(context.Background(), iss)
	return iss
}

func (f *confirmFixture) assertNoRunAndReleased(t *testing.T) {
	t.Helper()
	runs, err := f.st.ListRuns(context.Background(), 50)
	if err != nil || len(runs) != 0 {
		t.Fatalf("expected no run rows, got %d (err=%v)", len(runs), err)
	}
	if w := f.d.ActiveWeight(); w != 0 {
		t.Fatalf("capacity not released: active weight %.2f", w)
	}
}

func TestDispatch_BackgroundAbortsClosedAndError(t *testing.T) {
	ctx := context.Background()
	f := newConfirmFixture(t)
	closed, broken, next := f.issue(1), f.issue(2), f.issue(3)
	f.open[2], f.err[2] = false, errors.New("boom")
	f.open[3] = true

	if launched, reason := f.d.TryDispatch(ctx, f.rc, closed, false, nil); !launched {
		t.Fatalf("background launch is admitted before the worker confirms, got %q", reason)
	}
	f.d.Wait()
	f.assertNoRunAndReleased(t)

	f.now = f.now.Add(time.Minute) // clear the spawn stagger
	if launched, _ := f.d.TryDispatch(ctx, f.rc, broken, false, nil); !launched {
		t.Fatal("erroring issue should still be admitted the first time")
	}
	f.d.Wait()
	f.assertNoRunAndReleased(t)

	// The next issue can start: the aborted launches freed their capacity.
	f.now = f.now.Add(time.Minute)
	if launched, reason := f.d.TryDispatch(ctx, f.rc, next, false, nil); !launched {
		t.Fatalf("next issue must start after aborts, got %q", reason)
	}
	f.d.Wait()
	if f.calls[1] != 1 || f.calls[2] != 1 || f.calls[3] != 1 {
		t.Fatalf("want exactly one ConfirmOpen per launch, got %v", f.calls)
	}
}

func TestDispatch_ErrorSkipPeriod(t *testing.T) {
	ctx := context.Background()
	f := newConfirmFixture(t)
	iss := f.issue(5)
	f.err[5] = errors.New("github 500")

	if launched, _ := f.d.TryDispatch(ctx, f.rc, iss, false, nil); !launched {
		t.Fatal("first attempt should be admitted")
	}
	f.d.Wait()

	// Inside the skip window: refused up front, no stagger slot used, no extra REST call.
	f.now = f.now.Add(time.Minute)
	launched, reason := f.d.TryDispatch(ctx, f.rc, iss, false, nil)
	if launched || reason != "confirm_open_failed_recently" {
		t.Fatalf("want skip refusal, got (%v, %q)", launched, reason)
	}
	if f.calls[5] != 1 {
		t.Fatalf("skipped issue must not call ConfirmOpen again, calls=%d", f.calls[5])
	}

	// A manual run is not subject to the skip.
	f.open[5], f.err[5] = true, nil
	if launched, reason := f.d.DispatchManual(ctx, f.rc, iss, false, nil); !launched {
		t.Fatalf("manual run ignores the skip, got %q", reason)
	}
	f.d.Wait()

	// After the window the issue is tried again.
	f.err[5] = errors.New("still down")
	f.now = f.now.Add(confirmErrorSkip + time.Minute)
	before := f.calls[5]
	if launched, reason := f.d.TryDispatch(ctx, f.rc, iss, false, nil); !launched {
		t.Fatalf("skip should have expired, got %q", reason)
	}
	f.d.Wait()
	if f.calls[5] != before+1 {
		t.Fatalf("expected one retry after the window, calls=%d", f.calls[5])
	}
}

func TestDispatchManual_RefusesClosedAndError(t *testing.T) {
	ctx := context.Background()
	f := newConfirmFixture(t)
	closed, broken, fine := f.issue(1), f.issue(2), f.issue(3)
	f.err[2] = errors.New("boom")
	f.open[3] = true

	launched, reason := f.d.DispatchManual(ctx, f.rc, closed, false, nil)
	if launched || reason != "issue_closed_on_github" {
		t.Fatalf("closed: got (%v, %q)", launched, reason)
	}
	launched, reason = f.d.DispatchManual(ctx, f.rc, broken, false, nil)
	if launched || !strings.HasPrefix(reason, "cannot_confirm_issue_open: ") || !strings.Contains(reason, "boom") {
		t.Fatalf("error: got (%v, %q)", launched, reason)
	}
	f.assertNoRunAndReleased(t)

	// Refusals before admission leave the stagger slot free, and a good issue asks once only.
	if launched, reason := f.d.DispatchManual(ctx, f.rc, fine, false, nil); !launched {
		t.Fatalf("open issue must launch, got %q", reason)
	}
	f.d.Wait()
	if f.calls[3] != 1 {
		t.Fatalf("manual run must confirm exactly once (not again in the worker), calls=%d", f.calls[3])
	}
}
