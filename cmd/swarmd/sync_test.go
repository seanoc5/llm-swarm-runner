package main

import (
	"context"
	"database/sql"
	"path/filepath"
	"testing"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/fsm"
	"github.com/seanoc5/llm-swarm-runner/internal/ghsync"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

type checkRunCall struct {
	SHA  string
	ETag string
}

type fakeSyncGitHub struct {
	snapshot      *ghsync.RepoSnapshot
	checkRunsResp func(sha, etag string) (*ghsync.CheckRunsResult, error)
	calls         []checkRunCall
	lastOpts      ghsync.SnapshotOptions
	fullReads     int
}

func (f *fakeSyncGitHub) FetchRepoSnapshot(ctx context.Context, owner, repo string, opts ghsync.SnapshotOptions) (*ghsync.RepoSnapshot, error) {
	f.lastOpts = opts
	if opts.Full {
		f.fullReads++
	}
	return f.snapshot, nil
}

func (f *fakeSyncGitHub) FetchCheckRuns(ctx context.Context, owner, repo, sha, etag string) (*ghsync.CheckRunsResult, error) {
	f.calls = append(f.calls, checkRunCall{SHA: sha, ETag: etag})
	return f.checkRunsResp(sha, etag)
}

const testBotLogin = "swarm-runner[bot]"

// fullSync is a complete read by the swarm bot's host config.
var fullSync = syncParams{Opts: ghsync.SnapshotOptions{Full: true}, BotLogin: testBotLogin}

func TestSyncProject_ETagAndRollupSkipAndStaleDecisionExpiry(t *testing.T) {
	ctx := context.Background()
	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	rc := &config.RepoConfig{
		Repo:          "seanoc5/oconeco-ui",
		LocalPath:     t.TempDir(),
		DefaultBranch: "main",
	}
	if err := st.UpsertProject(ctx, store.Project{ID: rc.Repo, LocalPath: rc.LocalPath, ConfigSHA: "c1"}); err != nil {
		t.Fatal(err)
	}
	engine := &fsm.Engine{Store: st}

	gh := &fakeSyncGitHub{
		snapshot: &ghsync.RepoSnapshot{
			Owner: "seanoc5",
			Repo:  "oconeco-ui",
			Issues: []ghsync.RemoteIssue{
				{Number: 10, Title: "Open issue", State: "OPEN"},
			},
			PullRequests: []ghsync.RemotePR{
				// GraphQL reports the App bot's login without the "[bot]" suffix.
				{Number: 329, HeadSHA: "sha1111111", BaseBranch: "main", Mergeable: "MERGEABLE", RollupState: "PENDING", AuthorLogin: "swarm-runner", AuthorBot: true},
			},
			IssuesComplete: true,
			PRsComplete:    true,
		},
		checkRunsResp: func(sha, etag string) (*ghsync.CheckRunsResult, error) {
			if etag == `W/"e1"` {
				return &ghsync.CheckRunsResult{NotModified: true, ETag: etag}, nil
			}
			return &ghsync.CheckRunsResult{CIState: "PENDING", ETag: `W/"e1"`}, nil
		},
	}

	// Tick 1: initial PENDING PR -> fetches check-runs with empty ETag and stores W/"e1".
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	if len(gh.calls) != 1 || gh.calls[0].ETag != "" {
		t.Fatalf("tick 1 calls = %+v, want 1 call with empty ETag", gh.calls)
	}

	// Tick 2: still PENDING -> sends cached ETag W/"e1", receives 304 NotModified, preserves CIState.
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	if len(gh.calls) != 2 || gh.calls[1].ETag != `W/"e1"` {
		t.Fatalf("tick 2 calls = %+v, want cached ETag W/\"e1\"", gh.calls)
	}

	// Tick 3: Rollup transitions to SUCCESS -> fetches check-runs with W/"e1", gets GREEN + W/"e2".
	gh.snapshot.PullRequests[0].RollupState = "SUCCESS"
	gh.checkRunsResp = func(sha, etag string) (*ghsync.CheckRunsResult, error) {
		return &ghsync.CheckRunsResult{CIState: "GREEN", ETag: `W/"e2"`}, nil
	}
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	if len(gh.calls) != 3 || gh.calls[2].ETag != `W/"e1"` {
		t.Fatalf("tick 3 calls = %+v", gh.calls)
	}
	pr, err := st.GetPullRequest(ctx, rc.Repo, 329)
	if err != nil || pr.CIState != "GREEN" || pr.CheckRunsETag != `W/"e2"` || pr.RollupState != "SUCCESS" {
		t.Fatalf("tick 3 PR = %+v, err=%v", pr, err)
	}

	// Tick 4: unchanged HeadSHA + unchanged terminal RollupState (SUCCESS) -> 0 REST calls!
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	if len(gh.calls) != 3 {
		t.Fatalf("tick 4 should skip FetchCheckRuns on unchanged terminal rollup; got %d calls", len(gh.calls))
	}

	// Tick 5: Verify 304 on an already-GREEN PR whose rollup changed preserves GREEN (never resets to PENDING).
	gh.snapshot.PullRequests[0].RollupState = "EXPECTED"
	gh.checkRunsResp = func(sha, etag string) (*ghsync.CheckRunsResult, error) {
		return &ghsync.CheckRunsResult{NotModified: true, ETag: etag}, nil
	}
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	if len(gh.calls) != 4 || gh.calls[3].ETag != `W/"e2"` {
		t.Fatalf("tick 5 calls = %+v", gh.calls)
	}
	pr, _ = st.GetPullRequest(ctx, rc.Repo, 329)
	if pr.CIState != "GREEN" {
		t.Fatalf("304 NotModified clobbered CIState: got %q, want GREEN", pr.CIState)
	}

	// Confirm FSM opened a merge_approval decision for PR #329 on sha1111111.
	decs, err := st.ListDecisions(ctx, "open")
	if err != nil || len(decs) != 1 || decs[0].RefID != "329" {
		t.Fatalf("expected 1 open decision for PR 329, got %+v (err=%v)", decs, err)
	}

	// Tick 6: new commit pushed -> invalidates ETag (sends ""), expires old SHA decision.
	gh.snapshot.PullRequests[0].HeadSHA = "sha2222222"
	gh.snapshot.PullRequests[0].RollupState = "PENDING"
	gh.checkRunsResp = func(sha, etag string) (*ghsync.CheckRunsResult, error) {
		return &ghsync.CheckRunsResult{CIState: "PENDING", ETag: `W/"e3"`}, nil
	}
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	if len(gh.calls) != 5 || gh.calls[4].SHA != "sha2222222" || gh.calls[4].ETag != "" {
		t.Fatalf("tick 6 should reset ETag on new SHA; got %+v", gh.calls[4])
	}
	decs, _ = st.ListDecisions(ctx, "open")
	if len(decs) != 0 {
		t.Fatalf("expected old SHA decision to expire on new commit, still open: %+v", decs)
	}

	// Open a fresh decision for sha2222222, then close PR #329 and issue #10 on GitHub.
	gh.snapshot.PullRequests[0].RollupState = "SUCCESS"
	gh.checkRunsResp = func(sha, etag string) (*ghsync.CheckRunsResult, error) {
		return &ghsync.CheckRunsResult{CIState: "GREEN", ETag: `W/"e4"`}, nil
	}
	_, _ = syncProject(ctx, st, gh, engine, rc, fullSync)
	decs, _ = st.ListDecisions(ctx, "open")
	if len(decs) != 1 {
		t.Fatalf("expected 1 open decision for sha2222222, got %d", len(decs))
	}

	// Tick 7: PR #329 and issue #10 closed on GitHub -> both closed in store, decision expired.
	gh.snapshot.PullRequests = nil
	gh.snapshot.Issues = nil
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	openPRs, _ := st.ListOpenPullRequests(ctx, rc.Repo)
	if len(openPRs) != 0 {
		t.Fatalf("expected 0 open PRs after close, got %+v", openPRs)
	}
	openIssues, _ := st.ListOpenIssues(ctx, rc.Repo)
	if len(openIssues) != 0 {
		t.Fatalf("expected 0 open issues after close, got %+v", openIssues)
	}
	decs, _ = st.ListDecisions(ctx, "open")
	if len(decs) != 0 {
		t.Fatalf("expected stale PR decision to expire when PR closes, still open: %+v", decs)
	}
}

func newSyncFixture(t *testing.T, repo string) (*store.Store, *config.RepoConfig, *fsm.Engine) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	rc := &config.RepoConfig{Repo: repo, LocalPath: t.TempDir(), DefaultBranch: "main"}
	if err := st.UpsertProject(context.Background(), store.Project{ID: rc.Repo, LocalPath: rc.LocalPath, ConfigSHA: "c1"}); err != nil {
		t.Fatal(err)
	}
	return st, rc, &fsm.Engine{Store: st}
}

func pendingChecks(sha, etag string) (*ghsync.CheckRunsResult, error) {
	return &ghsync.CheckRunsResult{CIState: "PENDING", ETag: `W/"p"`}, nil
}

func bigSnapshot(nIssues, nPRs int) *ghsync.RepoSnapshot {
	snap := &ghsync.RepoSnapshot{
		Owner: "seanoc5", Repo: "fand-etl",
		IssuesTotal: nIssues, PRsTotal: nPRs,
		IssuesComplete: true, PRsComplete: true,
	}
	for n := nIssues; n >= 1; n-- { // newest-updated first
		snap.Issues = append(snap.Issues, ghsync.RemoteIssue{Number: n, Title: "issue", State: "OPEN"})
	}
	for n := nPRs; n >= 1; n-- {
		snap.PullRequests = append(snap.PullRequests, ghsync.RemotePR{
			Number: 1000 + n, HeadSHA: "sha", BaseBranch: "main", RollupState: "PENDING", AuthorLogin: "swarm-runner", AuthorBot: true,
		})
	}
	return snap
}

func TestSyncProject_ReadsWholeLargeRepoAndRecordsCoverage(t *testing.T) {
	ctx := context.Background()
	st, rc, engine := newSyncFixture(t, "seanoc5/fand-etl")
	gh := &fakeSyncGitHub{snapshot: bigSnapshot(203, 100), checkRunsResp: pendingChecks}

	res, err := syncProject(ctx, st, gh, engine, rc, fullSync)
	if err != nil {
		t.Fatal(err)
	}
	if !res.FullRead || len(res.OpenIssues) != 203 || len(res.Confirmed) != 203 {
		t.Fatalf("result = full:%v open:%d confirmed:%d, want full 203 203", res.FullRead, len(res.OpenIssues), len(res.Confirmed))
	}
	if issues, _ := st.ListOpenIssues(ctx, rc.Repo); len(issues) != 203 {
		t.Fatalf("stored open issues = %d, want 203", len(issues))
	}
	if prs, _ := st.ListOpenPullRequests(ctx, rc.Repo); len(prs) != 100 {
		t.Fatalf("stored open PRs = %d, want 100", len(prs))
	}
	stats, err := st.GetSyncStats(ctx)
	if err != nil {
		t.Fatal(err)
	}
	got := stats[rc.Repo]
	if got.IssuesRead != 203 || got.IssuesTotal != 203 || got.PRsRead != 100 || got.PRsTotal != 100 || !got.FullRead || got.Capped {
		t.Fatalf("sync stats = %+v", got)
	}
}

func TestSyncProject_ClosureOutsideNewestPageNeedsCompleteRead(t *testing.T) {
	ctx := context.Background()
	st, rc, engine := newSyncFixture(t, "seanoc5/fand-etl")
	gh := &fakeSyncGitHub{snapshot: bigSnapshot(203, 0), checkRunsResp: pendingChecks}
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}

	// Issue 3 is among the oldest-updated, far outside the newest 100. It is closed on GitHub.
	closed := gh.snapshot.Issues[:0:0]
	for _, iss := range gh.snapshot.Issues {
		if iss.Number != 3 {
			closed = append(closed, iss)
		}
	}

	// Incremental read (only the 5 newest issues came back, not complete): nothing may be closed,
	// and issue 3 must still count as open for dependency checks.
	gh.snapshot = &ghsync.RepoSnapshot{Issues: closed[:5], IssuesTotal: 202, PRsComplete: true}
	res, err := syncProject(ctx, st, gh, engine, rc, syncParams{Opts: ghsync.SnapshotOptions{Since: time.Now()}, BotLogin: testBotLogin})
	if err != nil {
		t.Fatal(err)
	}
	if res.FullRead {
		t.Fatal("incremental read must not report FullRead")
	}
	if iss, err := st.GetIssue(ctx, rc.Repo, 3); err != nil || iss.State == "closed" {
		t.Fatalf("issue 3 closed by an incremental read: %+v err=%v", iss, err)
	}
	if !res.OpenIssues[3] || res.Confirmed[3] {
		t.Fatalf("issue 3 must be open-but-unconfirmed after an incremental read: open=%v confirmed=%v", res.OpenIssues[3], res.Confirmed[3])
	}

	// A capped full read is also incomplete: still nothing closed.
	gh.snapshot = &ghsync.RepoSnapshot{Issues: closed[:100], IssuesTotal: 202, IssuesCapped: true, PRsComplete: true}
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	if iss, _ := st.GetIssue(ctx, rc.Repo, 3); iss.State == "closed" {
		t.Fatal("issue 3 closed by a capped read")
	}

	// Complete read without issue 3: now it is closed, and the other 202 stay open.
	gh.snapshot = &ghsync.RepoSnapshot{Issues: closed, IssuesTotal: 202, IssuesComplete: true, PRsComplete: true}
	res, err = syncProject(ctx, st, gh, engine, rc, fullSync)
	if err != nil {
		t.Fatal(err)
	}
	if iss, _ := st.GetIssue(ctx, rc.Repo, 3); iss.State != "closed" {
		t.Fatalf("issue 3 should be closed after a complete read, state=%q", iss.State)
	}
	if res.OpenIssues[3] || len(res.OpenIssues) != 202 {
		t.Fatalf("open issues after complete read = %d (has 3: %v), want 202 without 3", len(res.OpenIssues), res.OpenIssues[3])
	}
}

func TestSyncProject_ForeignPRNeverOpensDecision(t *testing.T) {
	ctx := context.Background()
	st, rc, engine := newSyncFixture(t, "seanoc5/fand-etl")
	green := func(sha, etag string) (*ghsync.CheckRunsResult, error) {
		return &ghsync.CheckRunsResult{CIState: "GREEN", ETag: `W/"g"`}, nil
	}
	gh := &fakeSyncGitHub{checkRunsResp: green, snapshot: &ghsync.RepoSnapshot{
		PRsComplete: true, IssuesComplete: true,
		PullRequests: []ghsync.RemotePR{
			{Number: 1, HeadSHA: "own1", BaseBranch: "main", RollupState: "SUCCESS", AuthorLogin: "swarm-runner", AuthorBot: true},
			{Number: 2, HeadSHA: "tmux2", BaseBranch: "main", RollupState: "SUCCESS", AuthorLogin: "seanoc5"},
			{Number: 3, HeadSHA: "dep3", BaseBranch: "main", RollupState: "SUCCESS", AuthorLogin: "dependabot", AuthorBot: true},
			{Number: 4, HeadSHA: "run4", BaseBranch: "main", RollupState: "SUCCESS", AuthorLogin: "seanoc5"},
		},
	}}
	// PR 4 looks foreign by author but swarmd recorded a worker run that produced it.
	if err := st.InsertRun(ctx, store.Run{ID: "r1", ProjectID: rc.Repo, IssueNumber: 9, PRNumber: 4, Kind: "worker", Driver: "claude", Status: "done"}); err != nil {
		t.Fatal(err)
	}

	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	decs, _ := st.ListDecisions(ctx, "open")
	refs := map[string]bool{}
	for _, d := range decs {
		refs[d.RefID] = true
	}
	if len(decs) != 2 || !refs["1"] || !refs["4"] {
		t.Fatalf("want decisions only for swarmd's own PRs 1 and 4, got %+v", decs)
	}
	for _, c := range gh.calls {
		if c.SHA == "tmux2" || c.SHA == "dep3" {
			t.Fatalf("foreign PR cost a check-runs call: %+v", gh.calls)
		}
	}
	if prs, _ := st.ListOpenPullRequests(ctx, rc.Repo); len(prs) != 2 {
		t.Fatalf("foreign PRs must not be stored, got %d open rows", len(prs))
	}

	// Opting in adopts the foreign PRs too.
	rc.Governance.AdoptForeignPRs = true
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	if decs, _ = st.ListDecisions(ctx, "open"); len(decs) != 4 {
		t.Fatalf("adopt_foreign_prs should open 4 decisions, got %d", len(decs))
	}

	// Opting back out drops the adopted foreign PRs and expires their decisions; own PRs stay.
	rc.Governance.AdoptForeignPRs = false
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	decs, _ = st.ListDecisions(ctx, "open")
	if len(decs) != 2 {
		t.Fatalf("after opting out want 2 open decisions (PRs 1 and 4), got %+v", decs)
	}
}

func TestSyncProject_IncompletePRReadDoesNotClosePRs(t *testing.T) {
	ctx := context.Background()
	st, rc, engine := newSyncFixture(t, "seanoc5/fand-etl")
	gh := &fakeSyncGitHub{snapshot: bigSnapshot(0, 3), checkRunsResp: pendingChecks}
	gh.snapshot.IssuesComplete = true
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	gh.snapshot.PullRequests = gh.snapshot.PullRequests[:1]
	gh.snapshot.PRsComplete = false
	gh.snapshot.PRsCapped = true
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	if prs, _ := st.ListOpenPullRequests(ctx, rc.Repo); len(prs) != 3 {
		t.Fatalf("a capped PR read closed PRs: %d open, want 3", len(prs))
	}
}

func TestSyncPlanner_FullAtStartThenIncrementalThenHourlyAndOnDemand(t *testing.T) {
	p := newSyncPlanner()
	t0 := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	repo := "seanoc5/fand-etl"

	if o := p.options(repo, t0); !o.Full {
		t.Fatal("first read after daemon start must be full")
	}
	// An incomplete "full" read (cap hit) does not count: next tick tries a full read again.
	p.record(repo, t0, true, &syncResult{FullRead: false})
	if o := p.options(repo, t0.Add(time.Minute)); !o.Full {
		t.Fatal("full read that was not complete must be retried")
	}
	p.record(repo, t0.Add(time.Minute), true, &syncResult{FullRead: true})

	o := p.options(repo, t0.Add(2*time.Minute))
	if o.Full || !o.Since.Equal(t0.Add(time.Minute).Add(-incrementalSkew)) {
		t.Fatalf("between full reads want incremental since last start minus skew, got %+v", o)
	}
	p.record(repo, t0.Add(2*time.Minute), false, &syncResult{})
	if o := p.options(repo, t0.Add(time.Minute+fullSyncInterval)); !o.Full {
		t.Fatal("an hour after the last full read the next read must be full")
	}

	p.requestFull(repo)
	if o := p.options(repo, t0.Add(3*time.Minute)); !o.Full {
		t.Fatal("sync now must force a full read")
	}
	p.record(repo, t0.Add(3*time.Minute), true, &syncResult{FullRead: true})
	if o := p.options(repo, t0.Add(4*time.Minute)); o.Full {
		t.Fatal("force flag must clear after a complete full read")
	}
	if o := p.options("seanoc5/other", t0); !o.Full {
		t.Fatal("a repo added later starts with a full read")
	}
}

// tickLikeDaemon runs one swarmd tick for a repo: plan, sync, record.
func tickLikeDaemon(t *testing.T, st *store.Store, gh *fakeSyncGitHub, engine *fsm.Engine, rc *config.RepoConfig, p *syncPlanner, now time.Time) {
	t.Helper()
	opts := p.options(rc.Repo, now)
	res, err := syncProject(context.Background(), st, gh, engine, rc, syncParams{Opts: opts, BotLogin: testBotLogin})
	if err != nil {
		t.Fatal(err)
	}
	p.record(rc.Repo, now, opts.Full, res)
}

func TestSyncPlanner_CappedRepoDoesOneFullReadPerHourAndOneOnSyncNow(t *testing.T) {
	st, rc, engine := newSyncFixture(t, "seanoc5/fand-etl")
	gh := &fakeSyncGitHub{checkRunsResp: pendingChecks, snapshot: bigSnapshot(0, 0)}
	// Above the page cap: the issue list can never come back complete.
	gh.snapshot.IssuesComplete = false
	gh.snapshot.IssuesCapped = true
	p := newSyncPlanner()
	t0 := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)

	for i := 0; i < 60; i++ {
		tickLikeDaemon(t, st, gh, engine, rc, p, t0.Add(time.Duration(i)*time.Minute))
	}
	if gh.fullReads != 1 {
		t.Fatalf("capped repo over 60 one-minute ticks did %d full reads, want 1", gh.fullReads)
	}

	p.requestFull(rc.Repo)
	tickLikeDaemon(t, st, gh, engine, rc, p, t0.Add(60*time.Minute-30*time.Second))
	if gh.fullReads != 2 {
		t.Fatalf("sync now on a capped repo: %d full reads, want 2", gh.fullReads)
	}
	tickLikeDaemon(t, st, gh, engine, rc, p, t0.Add(61*time.Minute))
	if gh.fullReads != 2 {
		t.Fatalf("sync now flag must clear after a capped full read, got %d full reads", gh.fullReads)
	}
}

func TestSyncPlanner_OtherIncompleteFullReadRetriesWithLimit(t *testing.T) {
	st, rc, engine := newSyncFixture(t, "seanoc5/fand-etl")
	gh := &fakeSyncGitHub{checkRunsResp: pendingChecks, snapshot: bigSnapshot(0, 0)}
	// Incomplete but not capped (e.g. count mismatch).
	gh.snapshot.IssuesComplete = false
	p := newSyncPlanner()
	t0 := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)

	for i := 0; i < 20; i++ {
		tickLikeDaemon(t, st, gh, engine, rc, p, t0.Add(time.Duration(i)*time.Minute))
	}
	if gh.fullReads != maxIncompleteFullRetries {
		t.Fatalf("incomplete full read retried %d times in 20 ticks, want %d", gh.fullReads, maxIncompleteFullRetries)
	}
}

func TestSyncProject_StoreErrorInOwnershipCheckKeepsPRAndDecision(t *testing.T) {
	ctx := context.Background()
	dbPath := filepath.Join(t.TempDir(), "swarm.db")
	st, err := store.Open(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	rc := &config.RepoConfig{Repo: "seanoc5/fand-etl", LocalPath: t.TempDir(), DefaultBranch: "main"}
	if err := st.UpsertProject(ctx, store.Project{ID: rc.Repo, LocalPath: rc.LocalPath, ConfigSHA: "c1"}); err != nil {
		t.Fatal(err)
	}
	engine := &fsm.Engine{Store: st}
	green := func(sha, etag string) (*ghsync.CheckRunsResult, error) {
		return &ghsync.CheckRunsResult{CIState: "GREEN", ETag: `W/"g"`}, nil
	}
	// PR 4 is swarmd's own only because a worker run produced it (human author).
	gh := &fakeSyncGitHub{checkRunsResp: green, snapshot: &ghsync.RepoSnapshot{
		PRsComplete: true, IssuesComplete: true,
		PullRequests: []ghsync.RemotePR{
			{Number: 4, HeadSHA: "run4", BaseBranch: "main", RollupState: "SUCCESS", AuthorLogin: "seanoc5"},
		},
	}}
	if err := st.InsertRun(ctx, store.Run{ID: "r1", ProjectID: rc.Repo, IssueNumber: 9, PRNumber: 4, Kind: "worker", Driver: "claude", Status: "done"}); err != nil {
		t.Fatal(err)
	}
	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	if decs, _ := st.ListDecisions(ctx, "open"); len(decs) != 1 {
		t.Fatalf("setup: want 1 open decision for PR 4, got %+v", decs)
	}

	// Break the ownership lookup through a second connection (the runs table disappears).
	raw, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer raw.Close()
	if _, err := raw.Exec(`DROP TABLE runs`); err != nil {
		t.Fatal(err)
	}
	if _, err := st.HasRunForPR(ctx, rc.Repo, 4); err == nil {
		t.Fatal("setup: HasRunForPR should fail once the runs table is gone")
	}

	if _, err := syncProject(ctx, st, gh, engine, rc, fullSync); err != nil {
		t.Fatal(err)
	}
	if prs, _ := st.ListOpenPullRequests(ctx, rc.Repo); len(prs) != 1 || prs[0].Number != 4 {
		t.Fatalf("a store error dropped the PR: %+v", prs)
	}
	if decs, _ := st.ListDecisions(ctx, "open"); len(decs) != 1 {
		t.Fatalf("a store error expired the PR's decision: %+v", decs)
	}
}
