package main

import (
	"context"
	"path/filepath"
	"testing"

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
}

func (f *fakeSyncGitHub) FetchRepoSnapshot(ctx context.Context, owner, repo string) (*ghsync.RepoSnapshot, error) {
	return f.snapshot, nil
}

func (f *fakeSyncGitHub) FetchCheckRuns(ctx context.Context, owner, repo, sha, etag string) (*ghsync.CheckRunsResult, error) {
	f.calls = append(f.calls, checkRunCall{SHA: sha, ETag: etag})
	return f.checkRunsResp(sha, etag)
}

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
				{Number: 329, HeadSHA: "sha1111111", BaseBranch: "main", Mergeable: "MERGEABLE", RollupState: "PENDING"},
			},
		},
		checkRunsResp: func(sha, etag string) (*ghsync.CheckRunsResult, error) {
			if etag == `W/"e1"` {
				return &ghsync.CheckRunsResult{NotModified: true, ETag: etag}, nil
			}
			return &ghsync.CheckRunsResult{CIState: "PENDING", ETag: `W/"e1"`}, nil
		},
	}

	// Tick 1: initial PENDING PR -> fetches check-runs with empty ETag and stores W/"e1".
	if _, err := syncProject(ctx, st, gh, engine, rc); err != nil {
		t.Fatal(err)
	}
	if len(gh.calls) != 1 || gh.calls[0].ETag != "" {
		t.Fatalf("tick 1 calls = %+v, want 1 call with empty ETag", gh.calls)
	}

	// Tick 2: still PENDING -> sends cached ETag W/"e1", receives 304 NotModified, preserves CIState.
	if _, err := syncProject(ctx, st, gh, engine, rc); err != nil {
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
	if _, err := syncProject(ctx, st, gh, engine, rc); err != nil {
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
	if _, err := syncProject(ctx, st, gh, engine, rc); err != nil {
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
	if _, err := syncProject(ctx, st, gh, engine, rc); err != nil {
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
	if _, err := syncProject(ctx, st, gh, engine, rc); err != nil {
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
	_, _ = syncProject(ctx, st, gh, engine, rc)
	decs, _ = st.ListDecisions(ctx, "open")
	if len(decs) != 1 {
		t.Fatalf("expected 1 open decision for sha2222222, got %d", len(decs))
	}

	// Tick 7: PR #329 and issue #10 closed on GitHub -> both closed in store, decision expired.
	gh.snapshot.PullRequests = nil
	gh.snapshot.Issues = nil
	if _, err := syncProject(ctx, st, gh, engine, rc); err != nil {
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
