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
	"github.com/seanoc5/llm-swarm-runner/internal/result"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

type publishGitHub struct{ created int }

func (g *publishGitHub) CreateIssue(context.Context, string, string, string, string, []string) (int, error) {
	return 0, nil
}
func (g *publishGitHub) AddLabels(context.Context, string, string, int, []string) error { return nil }
func (g *publishGitHub) CreatePullRequest(context.Context, string, string, string, string, string, string) (int, string, error) {
	g.created++
	return 99, "", nil
}
func (g *publishGitHub) PostIssueComment(context.Context, string, string, int, string) error {
	return nil
}

func publishFixture(t *testing.T, withPR bool) (*Dispatcher, *publishGitHub, *int, *config.RepoConfig) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	ctx := context.Background()
	rc := &config.RepoConfig{Repo: repairRepo, LocalPath: t.TempDir(), DefaultBranch: "main"}
	if err := st.UpsertProject(ctx, store.Project{ID: repairRepo, LocalPath: rc.LocalPath, ConfigSHA: "c"}); err != nil {
		t.Fatal(err)
	}
	if withPR {
		if err := st.InsertRun(ctx, store.Run{ID: "r1", ProjectID: repairRepo, IssueNumber: 9, PRNumber: 4, Kind: "worker", Driver: "claude", Status: "done"}); err != nil {
			t.Fatal(err)
		}
		if err := st.UpsertPullRequest(ctx, store.PullRequest{ProjectID: repairRepo, Number: 4, IssueNumber: 9, FSMState: "ci_wait"}); err != nil {
			t.Fatal(err)
		}
	}
	gh := &publishGitHub{}
	pushes := 0
	d := &Dispatcher{Store: st, GitHub: gh, Push: func(context.Context, string, string, string, string) error {
		pushes++
		return nil
	}}
	return d, gh, &pushes, rc
}

// A repair run (open swarmd PR already in the store) must push once and create no PR,
// whether the worker reports the PR number or 0 (issue #1321).
func TestPublishBranchRepairRunPushesToExistingPR(t *testing.T) {
	for _, reported := range []int{4, 0} {
		d, gh, pushes, rc := publishFixture(t, true)
		res := &result.WorkerResult{Outcome: result.OutcomePRReady, PRNumber: reported}
		got, _ := d.publishBranch(context.Background(), "k", rc, store.Issue{Number: 9, Title: "T"}, "/wt", "fix/issue-9-abc", "tok", 1, res)
		if got != 4 || *pushes != 1 || gh.created != 0 {
			t.Errorf("reported=%d: pr=%d pushes=%d created=%d, want pr=4 pushes=1 created=0", reported, got, *pushes, gh.created)
		}
	}
}

func TestPublishBranchFirstRunCreatesPR(t *testing.T) {
	d, gh, pushes, rc := publishFixture(t, false)
	res := &result.WorkerResult{Outcome: result.OutcomePRReady}
	got, _ := d.publishBranch(context.Background(), "k", rc, store.Issue{Number: 9, Title: "T"}, "/wt", "b", "tok", 1, res)
	if got != 99 || *pushes != 1 || gh.created != 1 {
		t.Errorf("pr=%d pushes=%d created=%d, want 99/1/1", got, *pushes, gh.created)
	}
}

func TestRepairContextConflictSaysMergeNotRebase(t *testing.T) {
	txt := repairContext(store.PullRequest{Number: 4, BaseBranch: "main", Mergeable: "CONFLICTING"}, "")
	if !strings.Contains(txt, "git merge") || !strings.Contains(txt, "never rebase") {
		t.Errorf("conflict repair text must say merge, never rebase: %q", txt)
	}
	if strings.Contains(txt, "rebase onto") {
		t.Errorf("text still tells the worker to rebase: %q", txt)
	}
}

// The branch must be the stored PR's head ref: a different branch is refused, not pushed
// (issue #1321). An unrecorded head ref (older rows) cannot be judged and is allowed.
func TestPublishBranchRefusesBranchThatIsNotThePRHeadRef(t *testing.T) {
	cases := []struct {
		name, headRef, branch string
		wantPR, wantPushes    int
		wantRefused           bool
	}{
		{"mismatch refused", "fix/issue-9-abc", "fix/issue-9-other", 0, 0, true},
		{"match pushes", "fix/issue-9-abc", "fix/issue-9-abc", 4, 1, false},
		{"unrecorded allowed", "", "fix/issue-9-other", 4, 1, false},
	}
	for _, c := range cases {
		d, gh, pushes, rc := publishFixture(t, true)
		ctx := context.Background()
		if err := d.Store.UpsertPullRequest(ctx, store.PullRequest{ProjectID: repairRepo, Number: 4, IssueNumber: 9, FSMState: "ci_wait", HeadRef: c.headRef}); err != nil {
			t.Fatal(err)
		}
		res := &result.WorkerResult{Outcome: result.OutcomePRReady, PRNumber: 4}
		got, refused := d.publishBranch(ctx, "k", rc, store.Issue{Number: 9, Title: "T"}, "/wt", c.branch, "tok", 1, res)
		if got != c.wantPR || *pushes != c.wantPushes || gh.created != 0 || (refused != "") != c.wantRefused {
			t.Errorf("%s: pr=%d pushes=%d created=%d refused=%q; want pr=%d pushes=%d refused=%v",
				c.name, got, *pushes, gh.created, refused, c.wantPR, c.wantPushes, c.wantRefused)
		}
	}
}

func TestRepairContextTellsWorkerToFetchBeforeMerging(t *testing.T) {
	for _, pr := range []store.PullRequest{
		{Number: 4, BaseBranch: "main", Mergeable: "CONFLICTING"},
		{Number: 4, BaseBranch: "main", CIState: "RED"},
	} {
		if txt := repairContext(pr, ""); !strings.Contains(txt, "git fetch origin main") {
			t.Errorf("repair text must tell the worker to fetch the base first: %q", txt)
		}
	}
}

// runWorkerRepairFixture runs a repair worker (an open swarmd PR #4 is already stored with
// risk "high", head sha "oldsha") that commits and reports PR #4, with the given stored head
// ref and push result. It returns the stored PR, the facts comments posted on it, and the issue.
func runWorkerRepairFixture(t *testing.T, outcome, headRef string, pushErr error) (store.PullRequest, []string, store.Issue) {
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
		Repo: "seanoc5/demo", LocalPath: repo, DefaultBranch: "main", Driver: config.DriverClaude,
		ResourceWeight: 0.5, MaxWorkers: 2,
		Sandbox:    config.SandboxConfig{Profile: config.SandboxNoDooD, Image: "img", CPUs: 2, Memory: "4g"},
		Verify:     config.VerifyConfig{Cmd: "true", TimeoutSecs: 10},
		Governance: config.GovernanceConfig{RiskFloor: config.RiskFloorConfig{MaxLines: 300}},
	}
	_ = st.UpsertProject(ctx, store.Project{ID: rc.Repo, LocalPath: repo, ConfigSHA: "c1"})
	iss := store.Issue{ProjectID: rc.Repo, Number: 9, State: "eligible", Title: "Fix"}
	_ = st.UpsertIssue(ctx, iss)
	_ = st.InsertRun(ctx, store.Run{ID: "r0", ProjectID: rc.Repo, IssueNumber: 9, PRNumber: 4, Kind: "worker", Driver: "claude", Status: "done"})
	_ = st.UpsertPullRequest(ctx, store.PullRequest{ProjectID: rc.Repo, Number: 4, IssueNumber: 9, FSMState: "ci_wait",
		HeadSHA: "oldsha", HeadRef: headRef, RiskClaimed: "high", RiskEffective: "high"})

	gh := &stubGHOps{}
	drv := &stubDriver{fn: func(_ context.Context, spec driver.RunSpec) driver.RunResult {
		_ = os.WriteFile(filepath.Join(spec.WorktreePath, "main.py"), []byte("x = 2\n"), 0o644)
		cmd := exec.Command("git", "-C", spec.WorktreePath, "commit", "-am", "repair")
		cmd.Env = append(os.Environ(),
			"GIT_AUTHOR_NAME=bot", "GIT_AUTHOR_EMAIL=bot@example.com",
			"GIT_COMMITTER_NAME=bot", "GIT_COMMITTER_EMAIL=bot@example.com")
		_ = cmd.Run()
		_ = os.MkdirAll(filepath.Join(spec.WorktreePath, ".swarm"), 0o755)
		_ = os.WriteFile(filepath.Join(spec.WorktreePath, ".swarm", "result.json"), []byte(`{
			"schema_version": 1, "outcome": "`+outcome+`", "pr_number": 4, "head_sha": "sha",
			"risk_claimed": "low", "risk_justification": "x", "technical_summary": "s",
			"verification": {"commands_run": ["true"], "passed": true}}`), 0o644)
		return driver.RunResult{ExitCode: 0, SessionID: "s"}
	}}
	sched := &fsm.Scheduler{
		Cfg:   config.AdmissionConfig{MaxWeight: 4.0},
		Probe: func() (fsm.HostMetrics, error) { return fsm.HostMetrics{Load1: 1, MemAvailMB: 32000, NumCPU: 16}, nil },
	}
	disp := NewDispatcher(st, sched, drv, stubToken{}, gh, filepath.Join(tmp, "wt"), filepath.Join(tmp, "logs"), "prompt")
	disp.VerifyRunner = func(_ context.Context, _, _ string) (string, error) { return "ok", nil }
	disp.SkipPush = true
	disp.Push = func(context.Context, string, string, string, string) error { return pushErr }
	if launched, reason := disp.DispatchManual(ctx, rc, iss, false, map[int]bool{}); !launched {
		t.Fatalf("not launched: %q", reason)
	}
	disp.Wait()
	pr, err := st.GetPullRequest(ctx, rc.Repo, 4)
	if err != nil {
		t.Fatal(err)
	}
	if pr == nil {
		t.Fatal("stored PR #4 is nil")
	}
	gotIss, err := st.GetIssue(ctx, rc.Repo, 9)
	if err != nil || gotIss == nil {
		t.Fatalf("issue lookup: %v (issue %v)", err, gotIss)
	}
	return *pr, gh.comments[4], *gotIss
}

// A refused or failed repair push must leave the stored risk, head SHA and facts comment
// alone (the code never reached the PR); a good push updates all three (issue #1321).
func TestRunWorkerRepairPushOutcomeControlsRecordedFacts(t *testing.T) {
	cases := []struct {
		name, outcome, headRef string
		pushErr                error
		wantUpdated            bool
	}{
		{"refused push", "pr_ready", "fix/issue-9-other", nil, false},
		{"failed push", "pr_ready", "", errors.New("rejected"), false},
		{"good push", "pr_ready", "", nil, true},
		{"blocked outcome reporting the PR", "blocked", "", nil, false},
		{"needs_decision outcome reporting the PR", "needs_decision", "", nil, false},
	}
	for _, c := range cases {
		pr, comments, iss := runWorkerRepairFixture(t, c.outcome, c.headRef, c.pushErr)
		if c.wantUpdated {
			if pr.HeadSHA == "oldsha" || pr.RiskEffective == "high" || len(comments) != 1 || iss.State != "pr_open" {
				t.Errorf("%s: want updated facts, got sha=%q risk=%q comments=%d issue=%q", c.name, pr.HeadSHA, pr.RiskEffective, len(comments), iss.State)
			}
			continue
		}
		if pr.HeadSHA != "oldsha" || pr.RiskEffective != "high" || pr.RiskClaimed != "high" || len(comments) != 0 || iss.State != "blocked" {
			t.Errorf("%s: want unchanged facts, got sha=%q risk=%q/%q comments=%d issue=%q", c.name, pr.HeadSHA, pr.RiskClaimed, pr.RiskEffective, len(comments), iss.State)
		}
	}
}
