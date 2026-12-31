package main

import (
	"context"
	"path/filepath"
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/fsm"
	"github.com/seanoc5/llm-swarm-runner/internal/ghsync"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

const repairRepo = "seanoc5/fand-etl"

// repairFixture is a repo with issue 9 (state pr_open) whose PR 4 swarmd produced.
type repairFixture struct {
	t      *testing.T
	dbPath string
	st     *store.Store
	rc     *config.RepoConfig
	gh     *fakeSyncGitHub
	disp   *Dispatcher
}

func newRepairFixture(t *testing.T) *repairFixture {
	t.Helper()
	f := &repairFixture{t: t, dbPath: filepath.Join(t.TempDir(), "swarm.db")}
	f.rc = &config.RepoConfig{Repo: repairRepo, LocalPath: t.TempDir(), DefaultBranch: "main"}
	f.open()
	ctx := context.Background()
	if err := f.st.UpsertProject(ctx, store.Project{ID: repairRepo, LocalPath: f.rc.LocalPath, ConfigSHA: "c1"}); err != nil {
		t.Fatal(err)
	}
	f.setIssueState("pr_open")
	if err := f.st.InsertRun(ctx, store.Run{ID: "r1", ProjectID: repairRepo, IssueNumber: 9, PRNumber: 4, Kind: "worker", Driver: "claude", Status: "done"}); err != nil {
		t.Fatal(err)
	}
	f.gh = &fakeSyncGitHub{checkRunsResp: func(sha, etag string) (*ghsync.CheckRunsResult, error) {
		return &ghsync.CheckRunsResult{CIState: "RED", ETag: `W/"r"`, CheckRuns: []ghsync.CheckRun{
			{Name: "go test", Status: "completed", Conclusion: "failure"},
			{Name: "lint", Status: "completed", Conclusion: "success"},
		}}, nil
	}}
	return f
}

// open (re)opens the database like a daemon restart: all in-memory state is new.
func (f *repairFixture) open() {
	f.t.Helper()
	if f.st != nil {
		_ = f.st.Close()
	}
	st, err := store.Open(f.dbPath)
	if err != nil {
		f.t.Fatal(err)
	}
	f.t.Cleanup(func() { _ = st.Close() })
	f.st = st
	f.disp = &Dispatcher{Store: st}
}

func (f *repairFixture) setIssueState(state string) {
	f.t.Helper()
	iss, err := f.st.GetIssue(context.Background(), repairRepo, 9)
	if err != nil {
		iss = &store.Issue{ProjectID: repairRepo, Number: 9, Title: "T"}
	}
	iss.State = state
	if err := f.st.UpsertIssue(context.Background(), *iss); err != nil {
		f.t.Fatal(err)
	}
}

func (f *repairFixture) issue() *store.Issue {
	f.t.Helper()
	iss, err := f.st.GetIssue(context.Background(), repairRepo, 9)
	if err != nil {
		f.t.Fatal(err)
	}
	return iss
}

// sync reads one snapshot holding PR 4 at head, with the given mergeable value.
func (f *repairFixture) sync(head, mergeable string, extra ...ghsync.RemotePR) {
	f.t.Helper()
	f.gh.snapshot = &ghsync.RepoSnapshot{PRsComplete: true, PullRequests: append([]ghsync.RemotePR{
		{Number: 4, HeadSHA: head, BaseBranch: "main", Mergeable: mergeable, RollupState: "FAILURE", AuthorLogin: "swarm-runner", AuthorBot: true},
	}, extra...)}
	p := fullSync
	p.Repairer = f.disp
	if _, err := syncProject(context.Background(), f.st, f.gh, &fsm.Engine{Store: f.st}, f.rc, p); err != nil {
		f.t.Fatal(err)
	}
}

func (f *repairFixture) repairs() int {
	f.t.Helper()
	evs, err := f.st.ListIssueEvents(context.Background(), repairRepo, eventPRRepair, 9)
	if err != nil {
		f.t.Fatal(err)
	}
	return len(evs)
}

func (f *repairFixture) openDecisions() int {
	f.t.Helper()
	decs, err := f.st.ListDecisions(context.Background(), "open")
	if err != nil {
		f.t.Fatal(err)
	}
	return len(decs)
}

func TestRepair_RedCIQueuesRunWithFailureText(t *testing.T) {
	f := newRepairFixture(t)
	f.sync("h1", "MERGEABLE")

	if iss := f.issue(); iss.State != "eligible" {
		t.Fatalf("red CI on swarmd's PR should make the issue eligible, state=%q", iss.State)
	}
	if f.repairs() != 1 || f.openDecisions() != 0 {
		t.Fatalf("want 1 repair and no decision, got repairs=%d decisions=%d", f.repairs(), f.openDecisions())
	}
	iss := f.issue()
	prompt := buildWorkerPrompt("tmpl", repairRepo, iss.Title, *iss, retryContext(context.Background(), f.st, repairRepo, *iss))
	for _, want := range []string{"CI is red on PR #4", "go test: failure", "Automatic PR repair request"} {
		if !strings.Contains(prompt, want) {
			t.Errorf("prompt missing %q:\n%s", want, prompt)
		}
	}
	if strings.Contains(prompt, "lint: success") {
		t.Errorf("passing check leaked into the failure text:\n%s", prompt)
	}
}

func TestRepair_ConflictQueuesRun(t *testing.T) {
	f := newRepairFixture(t)
	// A conflicting PR gets no CI run: checks stay pending.
	f.gh.checkRunsResp = pendingChecks
	f.sync("h1", "CONFLICTING")

	if f.issue().State != "eligible" || f.repairs() != 1 || f.openDecisions() != 0 {
		t.Fatalf("conflict should queue a repair: state=%q repairs=%d decisions=%d", f.issue().State, f.repairs(), f.openDecisions())
	}
	iss := f.issue()
	if got := retryContext(context.Background(), f.st, repairRepo, *iss); !strings.Contains(got, "conflicts with main") {
		t.Fatalf("prompt context missing the conflict:\n%s", got)
	}
}

func TestRepair_SameHeadSeenTwiceQueuesOnce(t *testing.T) {
	f := newRepairFixture(t)
	f.sync("h1", "MERGEABLE")
	f.sync("h1", "MERGEABLE") // repair queued, not yet started
	f.setIssueState("running")
	f.sync("h1", "MERGEABLE") // repair running
	if f.repairs() != 1 || f.openDecisions() != 0 {
		t.Fatalf("same head must queue one repair and no decision, got repairs=%d decisions=%d", f.repairs(), f.openDecisions())
	}

	// The run ended without pushing: still red on the same head, so ask the operator.
	f.setIssueState("pr_open")
	f.sync("h1", "MERGEABLE")
	if f.repairs() != 1 || f.openDecisions() != 1 {
		t.Fatalf("red repaired head after the run ended should reach the operator, repairs=%d decisions=%d", f.repairs(), f.openDecisions())
	}
	if f.issue().State != "pr_open" {
		t.Fatalf("operator path must not requeue, state=%q", f.issue().State)
	}
}

func TestRepair_LimitThenOperatorDecision(t *testing.T) {
	f := newRepairFixture(t)
	for i, head := range []string{"h1", "h2"} {
		f.sync(head, "MERGEABLE")
		if f.repairs() != i+1 || f.issue().State != "eligible" {
			t.Fatalf("head %s: want repair %d queued, got repairs=%d state=%q", head, i+1, f.repairs(), f.issue().State)
		}
		f.setIssueState("pr_open") // run finished, pushed the next head
	}
	f.sync("h3", "MERGEABLE")
	if f.repairs() != maxRepairRuns || f.issue().State != "pr_open" {
		t.Fatalf("third red head must not queue: repairs=%d state=%q", f.repairs(), f.issue().State)
	}
	if f.openDecisions() != 1 {
		t.Fatalf("limit reached should open the operator decision, got %d", f.openDecisions())
	}
}

func TestRepair_RestartKeepsCountAndHeadMemory(t *testing.T) {
	f := newRepairFixture(t)
	for _, head := range []string{"h1", "h2"} {
		f.sync(head, "MERGEABLE")
		f.setIssueState("pr_open")
	}
	f.open() // daemon restart: fresh store handle and dispatcher
	f.sync("h3", "MERGEABLE")
	if f.repairs() != maxRepairRuns || f.issue().State != "pr_open" || f.openDecisions() != 1 {
		t.Fatalf("restart reset the budget: repairs=%d state=%q decisions=%d", f.repairs(), f.issue().State, f.openDecisions())
	}

	// A restart in the middle of a repair must not queue a second run for the same head.
	g := newRepairFixture(t)
	g.sync("h1", "MERGEABLE")
	g.open()
	g.sync("h1", "MERGEABLE")
	if g.repairs() != 1 || g.openDecisions() != 0 {
		t.Fatalf("restart re-queued the same head: repairs=%d decisions=%d", g.repairs(), g.openDecisions())
	}
}

func TestRepair_ForeignPRIsNeverRepaired(t *testing.T) {
	f := newRepairFixture(t)
	// PR 5 is a human's red PR with no run row; PR 6 is bot-authored (so it is synced)
	// but has no run row either. Neither may touch issue 9 or write a repair event.
	f.sync("h1", "MERGEABLE",
		ghsync.RemotePR{Number: 5, HeadSHA: "x5", BaseBranch: "main", Mergeable: "CONFLICTING", RollupState: "FAILURE", AuthorLogin: "seanoc5"},
		ghsync.RemotePR{Number: 6, HeadSHA: "x6", BaseBranch: "main", Mergeable: "CONFLICTING", RollupState: "FAILURE", AuthorLogin: "swarm-runner", AuthorBot: true},
	)
	evs, err := f.st.ListIssueEvents(context.Background(), repairRepo, eventPRRepair, 0)
	if err != nil || len(evs) != 0 {
		t.Fatalf("repair event for a PR without a run: %v %+v", err, evs)
	}
	// Only PR 4 (swarmd's own) was repaired.
	if f.repairs() != 1 {
		t.Fatalf("want exactly the own PR repaired, got %d", f.repairs())
	}
	if pr, err := f.st.GetPullRequest(context.Background(), repairRepo, 5); err == nil {
		t.Fatalf("foreign PR stored: %+v", pr)
	}

	// With only the foreign PRs present the issue stays untouched.
	g := newRepairFixture(t)
	g.gh.snapshot = &ghsync.RepoSnapshot{PRsComplete: true, PullRequests: []ghsync.RemotePR{
		{Number: 5, HeadSHA: "x5", BaseBranch: "main", Mergeable: "CONFLICTING", RollupState: "FAILURE", AuthorLogin: "seanoc5"},
	}}
	p := fullSync
	p.Repairer = g.disp
	if _, err := syncProject(context.Background(), g.st, g.gh, &fsm.Engine{Store: g.st}, g.rc, p); err != nil {
		t.Fatal(err)
	}
	if g.issue().State != "pr_open" || g.repairs() != 0 {
		t.Fatalf("foreign PR changed issue state=%q repairs=%d", g.issue().State, g.repairs())
	}
}
