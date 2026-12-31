package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/control"
	"github.com/seanoc5/llm-swarm-runner/internal/driver"
	"github.com/seanoc5/llm-swarm-runner/internal/fsm"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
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

type namedStubDriver struct {
	name string
	fn   func(ctx context.Context, spec driver.RunSpec) driver.RunResult
}

func (s *namedStubDriver) Name() string { return s.name }
func (s *namedStubDriver) Run(ctx context.Context, spec driver.RunSpec, _ func(driver.StreamEvent)) driver.RunResult {
	return s.fn(ctx, spec)
}

func TestDispatcher_RoutesAgyDriverAndStagesHostOAuth(t *testing.T) {
	ctx := context.Background()
	repo := initGitRepo(t)
	tmp := t.TempDir()
	fakeHome := filepath.Join(tmp, "home")
	agyDir := filepath.Join(fakeHome, ".gemini", "antigravity-cli")
	if err := os.MkdirAll(agyDir, 0o700); err != nil {
		t.Fatal(err)
	}
	tokFile := filepath.Join(agyDir, "antigravity-oauth-token")
	jetskiFile := filepath.Join(agyDir, "jetski_state.pbtxt")
	_ = os.WriteFile(tokFile, []byte("oauth-token-fixture"), 0o600)
	_ = os.WriteFile(jetskiFile, []byte("jetski-fixture"), 0o600)

	st, err := store.Open(filepath.Join(tmp, "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	rc := &config.RepoConfig{
		Repo:           "seanoc5/demo-agy",
		LocalPath:      repo,
		DefaultBranch:  "main",
		Driver:         config.DriverAgy,
		Model:          "gemini-4-neon-high",
		ResourceWeight: 1.0,
		MaxWorkers:     1,
		Sandbox:        config.SandboxConfig{Profile: config.SandboxNoDooD, Image: "llm-swarm-runner:latest", CPUs: 2, Memory: "4g"},
		Verify:         config.VerifyConfig{Cmd: "true", TimeoutSecs: 10},
		Queue:          config.QueueConfig{OwnerLabels: []string{"swarmd"}, UnattendedOAuth: true, MaxUnattendedOAuth: 1},
		Governance:     config.GovernanceConfig{RiskFloor: config.RiskFloorConfig{MaxLines: 300}},
	}
	_ = st.UpsertProject(ctx, store.Project{ID: rc.Repo, LocalPath: repo, ConfigSHA: "c1"})
	iss := store.Issue{ProjectID: rc.Repo, Number: 12, State: "eligible", Title: "Use agy", Labels: []string{"swarmd"}}
	_ = st.UpsertIssue(ctx, iss)

	claudeCalled := false
	var gotSpec driver.RunSpec
	claudeDrv := &namedStubDriver{
		name: "claude",
		fn: func(_ context.Context, _ driver.RunSpec) driver.RunResult {
			claudeCalled = true
			return driver.RunResult{ExitCode: 1}
		},
	}
	agyDrv := &namedStubDriver{
		name: "agy",
		fn: func(_ context.Context, spec driver.RunSpec) driver.RunResult {
			gotSpec = spec
			_ = os.MkdirAll(filepath.Join(spec.WorktreePath, ".swarm"), 0o755)
			resJSON := `{"schema_version":1,"outcome":"blocked","risk_claimed":"low","technical_summary":"done"}`
			_ = os.WriteFile(filepath.Join(spec.WorktreePath, ".swarm", "result.json"), []byte(resJSON), 0o644)
			return driver.RunResult{ExitCode: 0, SessionID: "agy-conv-12", TokensIn: 500, TokensOut: 50}
		},
	}

	sched := &fsm.Scheduler{
		Cfg:   config.AdmissionConfig{MaxWeight: 4.0},
		Probe: func() (fsm.HostMetrics, error) { return fsm.HostMetrics{Load1: 1, MemAvailMB: 32000, NumCPU: 16}, nil },
	}
	disp := NewDispatcher(st, sched, claudeDrv, stubToken{}, &stubGHOps{}, filepath.Join(tmp, "wt"), filepath.Join(tmp, "logs"), "prompt")
	disp.Drivers = map[config.DriverName]driver.Driver{
		config.DriverClaude: claudeDrv,
		config.DriverAgy:    agyDrv,
	}
	disp.HomeDir = fakeHome
	disp.APIKey = "sk-ant-should-not-leak"
	disp.VerifyRunner = func(_ context.Context, _, _ string) (string, error) { return "ok", nil }
	disp.SkipPush = true

	launched, reason := disp.TryDispatch(ctx, rc, iss, false, map[int]bool{})
	if !launched {
		t.Fatalf("expected agy unattended OAuth launch, got reason=%q", reason)
	}
	disp.Wait()

	if claudeCalled {
		t.Fatal("claude driver was called for a driver: agy repo")
	}
	if gotSpec.AgyOAuthTokenPath != tokFile {
		t.Errorf("AgyOAuthTokenPath = %q, want %q", gotSpec.AgyOAuthTokenPath, tokFile)
	}
	if gotSpec.AgyJetskiStatePath != jetskiFile {
		t.Errorf("AgyJetskiStatePath = %q, want %q", gotSpec.AgyJetskiStatePath, jetskiFile)
	}
	if gotSpec.AnthropicAPIKey != "" || gotSpec.ClaudeDir != "" || gotSpec.ClaudeStateFile != "" {
		t.Errorf("Claude credentials leaked into agy RunSpec: %+v", gotSpec)
	}
	run, err := st.LatestRunForIssue(ctx, rc.Repo, 12)
	if err != nil {
		t.Fatalf("LatestRunForIssue: %v", err)
	}
	if run.Driver != "agy" || run.SessionID != "agy-conv-12" {
		t.Errorf("recorded run = %+v, want driver=agy session=agy-conv-12", run)
	}
}
