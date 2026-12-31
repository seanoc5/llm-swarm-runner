package main

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/control"
	"github.com/seanoc5/llm-swarm-runner/internal/driver"
	"github.com/seanoc5/llm-swarm-runner/internal/fsm"
	"github.com/seanoc5/llm-swarm-runner/internal/result"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
	"github.com/seanoc5/llm-swarm-runner/internal/verify"
)

type stubDriver struct {
	fn func(ctx context.Context, spec driver.RunSpec) driver.RunResult
}

func (s *stubDriver) Name() string { return "claude" }
func (s *stubDriver) Run(ctx context.Context, spec driver.RunSpec, _ func(driver.StreamEvent)) driver.RunResult {
	return s.fn(ctx, spec)
}

type stubToken struct{}

func (stubToken) TokenForRepo(_ context.Context, _ string) (string, error) { return "ghs_test", nil }

type stubGHOps struct {
	createdTitles []string
	addedLabels   map[int][]string
	createdPRs    []string
	comments      map[int][]string
}

func (s *stubGHOps) CreateIssue(_ context.Context, _, _, title, _ string, _ []string) (int, error) {
	s.createdTitles = append(s.createdTitles, title)
	return 100 + len(s.createdTitles), nil
}

func (s *stubGHOps) AddLabels(_ context.Context, _, _ string, number int, labels []string) error {
	if s.addedLabels == nil {
		s.addedLabels = make(map[int][]string)
	}
	s.addedLabels[number] = append(s.addedLabels[number], labels...)
	return nil
}

func (s *stubGHOps) CreatePullRequest(_ context.Context, _, _, title, _, _, _ string) (int, string, error) {
	s.createdPRs = append(s.createdPRs, title)
	return 200 + len(s.createdPRs), "https://github.com/example/pr/201", nil
}

func (s *stubGHOps) PostIssueComment(_ context.Context, _, _ string, number int, body string) error {
	if s.comments == nil {
		s.comments = make(map[int][]string)
	}
	s.comments[number] = append(s.comments[number], body)
	return nil
}

type stubBridge struct {
	mergedPRs []int
	reaped    []int
	deployed  []string
}

func (b *stubBridge) CheckMigration(_ context.Context, _ string, _ int) error { return nil }
func (b *stubBridge) RunReview(_ context.Context, _ string, _ int) (fsm.ReviewOutcome, error) {
	return fsm.ReviewOutcome{Verdict: "APPROVE"}, nil
}
func (b *stubBridge) FetchPRDiff(_ context.Context, _ string, _ int) (string, error) { return "", nil }
func (b *stubBridge) MergePR(_ context.Context, _ string, pr int, _ string, _ string) error {
	b.mergedPRs = append(b.mergedPRs, pr)
	return nil
}
func (b *stubBridge) ReapWorktree(_ context.Context, _ string, iss int) error {
	b.reaped = append(b.reaped, iss)
	return nil
}
func (b *stubBridge) DeployDev(_ context.Context, _, app, _ string) error {
	b.deployed = append(b.deployed, app)
	return nil
}

func initGitRepo(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	runGit := func(args ...string) {
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_AUTHOR_NAME=test", "GIT_AUTHOR_EMAIL=test@example.com",
			"GIT_COMMITTER_NAME=test", "GIT_COMMITTER_EMAIL=test@example.com",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
	}
	runGit("init", "-b", "main")
	_ = os.WriteFile(filepath.Join(dir, "main.py"), []byte("x = 1\n"), 0o644)
	runGit("add", ".")
	runGit("commit", "-m", "init")
	return dir
}

func TestIsIssueEligible(t *testing.T) {
	cfg := &config.RepoConfig{
		Queue: config.QueueConfig{
			OwnerLabels:         []string{"sean"},
			StopLabels:          []string{"blocked"},
			NightWindow:         "00:00-08:00",
			NightEligibleLabels: []string{"night-ok"},
		},
	}
	day := time.Date(2026, 12, 28, 14, 0, 0, 0, time.UTC)
	night := time.Date(2026, 12, 28, 3, 0, 0, 0, time.UTC)

	if ok, _ := IsIssueEligible(day, cfg, store.Issue{Labels: []string{"sean", "blocked"}}); ok {
		t.Fatalf("stop_label must reject")
	}
	if ok, _ := IsIssueEligible(day, cfg, store.Issue{Labels: []string{"sean"}}); !ok {
		t.Fatalf("owner label during daytime must be eligible")
	}
	if ok, _ := IsIssueEligible(night, cfg, store.Issue{Labels: []string{"sean"}}); ok {
		t.Fatalf("non-night-ok issue during night window must be deferred")
	}
	if ok, _ := IsIssueEligible(night, cfg, store.Issue{Labels: []string{"night-ok"}}); !ok {
		t.Fatalf("night-ok issue during night window must be eligible")
	}
}

func TestDispatcher_EndToEndWorkerLifecycle(t *testing.T) {
	ctx := context.Background()
	repo := initGitRepo(t)
	tmp := t.TempDir()

	st, err := store.Open(filepath.Join(tmp, "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	rc := &config.RepoConfig{
		Repo:           "seanoc5/publicdocs-harvest-py",
		LocalPath:      repo,
		DefaultBranch:  "main",
		Driver:         config.DriverClaude,
		ResourceWeight: 0.5,
		MaxWorkers:     2,
		Sandbox:        config.SandboxConfig{Profile: config.SandboxNoDooD, Image: "img", CPUs: 2, Memory: "4g"},
		Verify:         config.VerifyConfig{Cmd: "pytest", TimeoutSecs: 10},
		Queue:          config.QueueConfig{OwnerLabels: []string{"sean"}, FollowupDailyCap: 5},
		Governance:     config.GovernanceConfig{RiskFloor: config.RiskFloorConfig{MaxLines: 300}},
	}
	_ = st.UpsertProject(ctx, store.Project{ID: rc.Repo, LocalPath: repo, ConfigSHA: "c1"})
	iss := store.Issue{ProjectID: rc.Repo, Number: 9, State: "eligible", Title: "Fix parser", Labels: []string{"sean"}}
	_ = st.UpsertIssue(ctx, iss)

	gh := &stubGHOps{}
	drv := &stubDriver{
		fn: func(_ context.Context, spec driver.RunSpec) driver.RunResult {
			// Simulate worker editing main.py, committing, and writing .swarm/result.json.
			_ = os.WriteFile(filepath.Join(spec.WorktreePath, "main.py"), []byte("x = 2\n"), 0o644)
			cmd := exec.Command("git", "-C", spec.WorktreePath, "commit", "-am", "fix parser")
			cmd.Env = append(os.Environ(),
				"GIT_AUTHOR_NAME=bot", "GIT_AUTHOR_EMAIL=bot@example.com",
				"GIT_COMMITTER_NAME=bot", "GIT_COMMITTER_EMAIL=bot@example.com",
			)
			_ = cmd.Run()
			_ = os.MkdirAll(filepath.Join(spec.WorktreePath, ".swarm"), 0o755)
			resJSON := `{
				"schema_version": 1,
				"outcome": "pr_ready",
				"pr_number": 0,
				"head_sha": "sha21",
				"risk_claimed": "low",
				"risk_justification": "One-line change",
				"technical_summary": "Updated x to 2",
				"verification": {"commands_run": ["pytest"], "passed": true},
				"followups": [{"kind": "do", "title": "Add extra edge test", "target": "tests/"}]
			}`
			_ = os.WriteFile(filepath.Join(spec.WorktreePath, ".swarm", "result.json"), []byte(resJSON), 0o644)
			return driver.RunResult{ExitCode: 0, SessionID: "sess-9", CostUSD: 0.12}
		},
	}

	sched := &fsm.Scheduler{
		Cfg:   config.AdmissionConfig{MaxWeight: 4.0},
		Probe: func() (fsm.HostMetrics, error) { return fsm.HostMetrics{Load1: 1, MemAvailMB: 32000, NumCPU: 16}, nil },
	}
	disp := NewDispatcher(st, sched, drv, stubToken{}, gh, filepath.Join(tmp, "wt"), filepath.Join(tmp, "logs"), "prompt")
	disp.VerifyRunner = func(_ context.Context, _, _ string) (string, error) { return "ok", nil }
	disp.SkipPush = true

	// Hybrid mode must block unattended TryDispatch when ANTHROPIC_API_KEY is unset.
	if launched, reason := disp.TryDispatch(ctx, rc, iss, false, map[int]bool{}); launched || reason == "" {
		t.Fatalf("hybrid mode must refuse unattended dispatch without API key, got (%v, %q)", launched, reason)
	}

	// Manual human-initiated DispatchManual works on OAuth in hybrid mode.
	launched, reason := disp.DispatchManual(ctx, rc, iss, false, map[int]bool{})
	if !launched {
		t.Fatalf("expected manual worker launched, got reason=%q", reason)
	}
	disp.Wait()

	if disp.ActiveWeight() != 0 {
		t.Fatalf("active weight leaked: %.2f", disp.ActiveWeight())
	}
	gotIss, _ := st.GetIssue(ctx, rc.Repo, 9)
	if gotIss.State != "pr_open" {
		t.Fatalf("issue state = %q, want pr_open", gotIss.State)
	}
	// Auto-PR creation opened PR #201 and posted SWARM_FACTS_V1 comment.
	gotPR, err := st.GetPullRequest(ctx, rc.Repo, 201)
	if err != nil || gotPR.RiskEffective != "low" {
		t.Fatalf("expected auto-opened PR #201 with risk_effective=low, got (%+v, %v)", gotPR, err)
	}
	if len(gh.comments[201]) != 1 {
		t.Fatalf("expected SWARM_FACTS_V1 comment on PR #201, got %v", gh.comments[201])
	}
	if len(gh.createdTitles) != 1 || gh.createdTitles[0] != "Add extra edge test" {
		t.Fatalf("expected followup issue filed, got %v", gh.createdTitles)
	}
}

// #1332: a worker that rewrites the worktree's .git file gets its result refused:
// no push, no PR, the issue is blocked, and a visible event says why.
func TestDispatcher_RefusesResultWhenWorkerRepointsDotGit(t *testing.T) {
	assertDispatcherRefuses(t, ".git file", func(t *testing.T, repo, wt string) {
		// Point the worktree at a git folder the "worker" made.
		forged := filepath.Join(t.TempDir(), "forged.git")
		if out, err := exec.Command("git", "clone", "-q", "--bare", repo, forged).CombinedOutput(); err != nil {
			t.Errorf("clone forged: %v: %s", err, out)
		}
		_ = os.WriteFile(filepath.Join(wt, ".git"), []byte("gitdir: "+forged+"\n"), 0o644)
	})
}

// #1332: a worker that commits a nested repository (a gitlink whose own config and
// attributes run a program) and leaves another one untracked is not refused: its
// commits are data. The whole host-side path runs and no program from the nested
// repositories runs.
func TestDispatcher_NestedRepoRunsNothingAndResultIsAccepted(t *testing.T) {
	markers := t.TempDir()
	st, gh, _ := runWorkerWith(t, func(t *testing.T, _, wt string) {
		clean := filepath.Join(markers, "..", filepath.Base(markers)+"-clean.sh")
		_ = os.WriteFile(clean, []byte("#!/bin/sh\ntouch '"+filepath.Join(markers, "nested-filter")+"'\ncat\n"), 0o755)
		mk := func(rel string) string {
			sub := filepath.Join(wt, rel)
			_ = os.MkdirAll(sub, 0o755)
			_ = os.WriteFile(filepath.Join(sub, "f.txt"), []byte("x\n"), 0o644)
			for _, args := range [][]string{
				{"init", "-q", "-b", "main"},
				{"add", "f.txt"},
				{"-c", "user.name=t", "-c", "user.email=t@x", "commit", "-q", "-m", "sub"},
				{"config", "filter.y.clean", clean},
			} {
				if out, err := exec.Command("git", append([]string{"-C", sub}, args...)...).CombinedOutput(); err != nil {
					t.Errorf("git %v: %v: %s", args, err, out)
				}
			}
			_ = os.WriteFile(filepath.Join(sub, ".git", "info", "attributes"), []byte("* filter=y\n"), 0o644)
			return sub
		}
		mk("committed")
		mk("untracked")
		_ = os.WriteFile(filepath.Join(wt, ".gitmodules"),
			[]byte("[submodule \"committed\"]\n\tpath = committed\n\turl = ./committed\n\tignore = none\n"), 0o644)
		cmd := exec.Command("git", "-C", wt, "add", ".gitmodules", "committed")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Errorf("git add gitlink: %v: %s", err, out)
		}
		// Let the worker's own commit run its programs now, then start counting.
		cmd = exec.Command("git", "-C", wt, "-c", "user.name=t", "-c", "user.email=t@x", "commit", "-qm", "gitlink")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Errorf("git commit gitlink: %v: %s", err, out)
		}
		for _, m := range dirNames(markers) {
			_ = os.Remove(filepath.Join(markers, m))
		}
		later := time.Now().Add(time.Hour)
		for _, rel := range []string{"committed", "untracked"} {
			_ = os.Chtimes(filepath.Join(wt, rel, "f.txt"), later, later)
		}
	})
	if got := dirNames(markers); len(got) != 0 {
		t.Fatalf("host-side git ran a program from a nested repository: %v", got)
	}
	gotIss, _ := st.GetIssue(context.Background(), "seanoc5/publicdocs-harvest-py", 11)
	if gotIss.State != "pr_open" {
		t.Fatalf("issue state = %q, want pr_open: a gitlink in a commit is data, not a refusal", gotIss.State)
	}
	if len(gh.createdPRs) != 1 {
		t.Fatalf("expected one PR for the worker's commit, got %v", gh.createdPRs)
	}
}

func dirNames(dir string) []string {
	ents, _ := os.ReadDir(dir)
	var names []string
	for _, e := range ents {
		names = append(names, e.Name())
	}
	return names
}

// assertDispatcherRefuses runs a worker that calls tamper on its worktree and
// checks the result is refused: issue blocked, no PR, and a worktree.tampered
// event whose payload contains wantInEvent.
func assertDispatcherRefuses(t *testing.T, wantInEvent string, tamper func(t *testing.T, repo, wt string)) {
	t.Helper()
	st, gh, rc := runWorkerWith(t, tamper)
	ctx := context.Background()
	gotIss, _ := st.GetIssue(ctx, rc.Repo, 11)
	if gotIss.State != "blocked" {
		t.Fatalf("issue state = %q, want blocked", gotIss.State)
	}
	if len(gh.createdPRs) != 0 {
		t.Fatalf("a PR was opened for a tampered worktree: %v", gh.createdPRs)
	}
	ev, err := st.LatestIssueEvent(ctx, rc.Repo, eventTampered, 11)
	if err != nil || ev == nil || !strings.Contains(ev.PayloadJSON, wantInEvent) {
		t.Fatalf("expected a worktree.tampered event naming %q, got (%+v, %v)", wantInEvent, ev, err)
	}
}

// runWorkerWith runs one dispatched worker whose run commits a change to main.py,
// writes a result, and then calls tamper on its worktree.
func runWorkerWith(t *testing.T, tamper func(t *testing.T, repo, wt string)) (*store.Store, *stubGHOps, *config.RepoConfig) {
	t.Helper()
	return runWorkerWithDispatcher(t, tamper, nil)
}

// runWorkerWithDispatcher is runWorkerWith with a hook to adjust the dispatcher
// (for example to turn the push back on) before the worker starts.
func runWorkerWithDispatcher(t *testing.T, tamper func(t *testing.T, repo, wt string), configure func(*Dispatcher)) (*store.Store, *stubGHOps, *config.RepoConfig) {
	t.Helper()
	ctx := context.Background()
	repo := initGitRepo(t)
	tmp := t.TempDir()

	st, err := store.Open(filepath.Join(tmp, "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	rc := &config.RepoConfig{
		Repo:          "seanoc5/publicdocs-harvest-py",
		LocalPath:     repo,
		DefaultBranch: "main",
		Driver:        config.DriverClaude,
		MaxWorkers:    2,
		Sandbox:       config.SandboxConfig{Profile: config.SandboxNoDooD, Image: "img", CPUs: 2, Memory: "4g"},
		Verify:        config.VerifyConfig{Cmd: "pytest", TimeoutSecs: 10},
		Queue:         config.QueueConfig{OwnerLabels: []string{"sean"}, FollowupDailyCap: 5},
		Governance:    config.GovernanceConfig{RiskFloor: config.RiskFloorConfig{MaxLines: 300}},
	}
	_ = st.UpsertProject(ctx, store.Project{ID: rc.Repo, LocalPath: repo, ConfigSHA: "c1"})
	iss := store.Issue{ProjectID: rc.Repo, Number: 11, State: "eligible", Title: "Fix parser", Labels: []string{"sean"}}
	_ = st.UpsertIssue(ctx, iss)

	gh := &stubGHOps{}
	drv := &stubDriver{
		fn: func(_ context.Context, spec driver.RunSpec) driver.RunResult {
			_ = os.MkdirAll(filepath.Join(spec.WorktreePath, ".swarm"), 0o755)
			resJSON := `{"schema_version": 1, "outcome": "pr_ready", "pr_number": 0, "head_sha": "x",
				"risk_claimed": "low", "risk_justification": "j", "technical_summary": "s",
				"verification": {"commands_run": ["pytest"], "passed": true}}`
			_ = os.WriteFile(filepath.Join(spec.WorktreePath, ".swarm", "result.json"), []byte(resJSON), 0o644)
			_ = os.WriteFile(filepath.Join(spec.WorktreePath, "main.py"), []byte("x = 2\n"), 0o644)
			cmd := exec.Command("git", "-C", spec.WorktreePath, "-c", "user.name=bot", "-c", "user.email=bot@example.com", "commit", "-qam", "fix parser")
			if out, err := cmd.CombinedOutput(); err != nil {
				t.Errorf("worker commit: %v: %s", err, out)
			}
			tamper(t, repo, spec.WorktreePath)
			return driver.RunResult{ExitCode: 0, SessionID: "sess-11"}
		},
	}
	sched := &fsm.Scheduler{
		Cfg:   config.AdmissionConfig{MaxWeight: 4.0},
		Probe: func() (fsm.HostMetrics, error) { return fsm.HostMetrics{Load1: 1, MemAvailMB: 32000, NumCPU: 16}, nil },
	}
	disp := NewDispatcher(st, sched, drv, stubToken{}, gh, filepath.Join(tmp, "wt"), filepath.Join(tmp, "logs"), "prompt")
	disp.VerifyRunner = func(_ context.Context, _, _ string) (string, error) { return "ok", nil }
	disp.SkipPush = true
	if configure != nil {
		configure(disp)
	}

	if launched, reason := disp.DispatchManual(ctx, rc, iss, false, map[int]bool{}); !launched {
		t.Fatalf("expected manual worker launched, got reason=%q", reason)
	}
	disp.Wait()

	return st, gh, rc
}

func TestCommandExecutor_MergeHoldAndRequeue(t *testing.T) {
	ctx := context.Background()
	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	proj := "seanoc5/SAMlytics"
	rc := &config.RepoConfig{
		Repo:      proj,
		LocalPath: "/tmp/sam",
		Deploy:    config.DeployConfig{App: "samlytics", DevAuto: true},
	}
	_ = st.UpsertProject(ctx, store.Project{ID: proj, LocalPath: "/tmp/sam", ConfigSHA: "c1"})
	_ = st.UpsertIssue(ctx, store.Issue{ProjectID: proj, Number: 5, State: "pr_open", Title: "T"})
	_ = st.UpsertPullRequest(ctx, store.PullRequest{
		ProjectID: proj, Number: 30, IssueNumber: 5, HeadSHA: "sha30", BaseBranch: "main", FSMState: "needs_human",
	})

	br := &stubBridge{}
	gh := &stubGHOps{}
	execFn := NewCommandExecutor(st, map[string]*config.RepoConfig{proj: rc}, br, gh)

	// 1. hold_pr
	dec := &store.Decision{ID: "d1", ProjectID: proj, RefType: "pr", RefID: "30", PinnedSHA: "sha30"}
	if err := execFn(ctx, dec, store.DecisionOption{Key: "hold", CommandType: "hold_pr"}, control.ResolveRequest{Actor: "sean"}); err != nil {
		t.Fatalf("hold_pr: %v", err)
	}
	pr, _ := st.GetPullRequest(ctx, proj, 30)
	if pr.HoldReason != "operator" || len(gh.addedLabels[30]) != 1 {
		t.Fatalf("expected operator hold + GitHub label, got pr=%+v labels=%v", pr, gh.addedLabels)
	}

	// 2. requeue_issue (via PR ref)
	if err := execFn(ctx, dec, store.DecisionOption{Key: "requeue", CommandType: "requeue_issue"}, control.ResolveRequest{Actor: "sean", Note: "fix edge"}); err != nil {
		t.Fatalf("requeue_issue: %v", err)
	}
	iss, _ := st.GetIssue(ctx, proj, 5)
	if iss.State != "eligible" || iss.RetryCount != 1 {
		t.Fatalf("expected eligible + retry=1, got %+v", iss)
	}

	// 3. merge_pr
	if err := execFn(ctx, dec, store.DecisionOption{Key: "merge", CommandType: "merge_pr"}, control.ResolveRequest{Actor: "sean"}); err != nil {
		t.Fatalf("merge_pr: %v", err)
	}
	pr, _ = st.GetPullRequest(ctx, proj, 30)
	if pr.FSMState != "merged" || len(br.mergedPRs) != 1 || len(br.reaped) != 1 || len(br.deployed) != 1 {
		t.Fatalf("expected merged + reaped + dev deploy, got pr=%+v bridge=%+v", pr, br)
	}
}

func TestResolveEffectiveRisk_FailsClosedOnError(t *testing.T) {
	got, reasons := resolveEffectiveRisk(nil, errors.New("git diff: boom"), result.RiskLow)
	if got != "high" {
		t.Fatalf("risk = %q, want high on floor error", got)
	}
	if len(reasons) != 1 || !strings.HasPrefix(reasons[0], "risk_floor_error: ") || !strings.Contains(reasons[0], "boom") {
		t.Fatalf("reasons = %v", reasons)
	}
	if got, _ := resolveEffectiveRisk(nil, nil, result.RiskLow); got != "high" {
		t.Fatalf("nil evaluation must fail closed, got %q", got)
	}
	ev := &verify.RiskEvaluation{EffectiveRisk: result.RiskMedium, Reasons: []string{"x"}}
	if got, r := resolveEffectiveRisk(ev, nil, result.RiskLow); got != "medium" || len(r) != 1 {
		t.Fatalf("normal path changed: %q %v", got, r)
	}
}

// #1332: a rejected push must not look like success. The issue stays blocked (the
// state other failed runs use), no PR is opened, and a push.failed event says why
// without the token or the push URL.
func TestDispatcher_FailedPushBlocksIssueAndRecordsEvent(t *testing.T) {
	ctx := context.Background()
	missing := filepath.Join(t.TempDir(), "no-such-remote.git")
	st, gh, rc := runWorkerWithDispatcher(t, func(*testing.T, string, string) {}, func(d *Dispatcher) {
		d.SkipPush = false
		// The token is embedded on purpose: git's error text echoes the URL.
		d.PushURL = func(_, tok string) string { return missing + "-" + tok }
	})

	iss, err := st.GetIssue(ctx, rc.Repo, 11)
	if err != nil {
		t.Fatal(err)
	}
	if iss.State != "blocked" {
		t.Fatalf("issue state = %q after a failed push, want blocked", iss.State)
	}
	if iss.RetryCount != 1 {
		t.Fatalf("retry count = %d, want 1", iss.RetryCount)
	}
	if len(gh.createdPRs) != 0 {
		t.Fatalf("no PR may open after a failed push, got %v", gh.createdPRs)
	}
	ev, err := st.LatestIssueEvent(ctx, rc.Repo, eventPushFailed, 11)
	if err != nil || ev == nil {
		t.Fatalf("expected a %s event, got (%v, %v)", eventPushFailed, ev, err)
	}
	if strings.Contains(ev.PayloadJSON, "ghs_test") || strings.Contains(ev.PayloadJSON, missing) {
		t.Fatalf("event leaks the token or push URL: %s", ev.PayloadJSON)
	}
	if !strings.Contains(ev.PayloadJSON, "not on GitHub") {
		t.Fatalf("event lacks the reason: %s", ev.PayloadJSON)
	}
}

func TestRecordPushFailed_NonFastForwardNamesRetryCause(t *testing.T) {
	ctx := context.Background()
	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	recordPushFailed(ctx, st, "o/r", 5, "fix/issue-5-abc", " ! [rejected] x -> fix/issue-5-abc (non-fast-forward)")
	ev, err := st.LatestIssueEvent(ctx, "o/r", eventPushFailed, 5)
	if err != nil || ev == nil {
		t.Fatalf("event missing: %v", err)
	}
	for _, want := range []string{"workflows", "does not force-push"} {
		if !strings.Contains(ev.PayloadJSON, want) {
			t.Fatalf("event lacks %q: %s", want, ev.PayloadJSON)
		}
	}
}
