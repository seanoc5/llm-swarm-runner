package main

import (
	"context"
	"path/filepath"
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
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
