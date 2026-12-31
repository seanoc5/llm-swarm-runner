package ghsync

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"
)

type staticToken struct{ tok string }

func (s staticToken) TokenForRepo(_ context.Context, _ string) (string, error) {
	return s.tok, nil
}

func TestClient_BatchedGraphQLAndRESTETag(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer ghs_test" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch r.URL.Path {
		case "/graphql":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"data": map[string]any{
					"repository": map[string]any{
						"issues": map[string]any{
							"nodes": []map[string]any{
								{
									"number": 10,
									"title":  "Add parser test",
									"body":   "Details",
									"state":  "OPEN",
									"labels": map[string]any{"nodes": []map[string]any{{"name": "night-ok"}}},
								},
							},
						},
						"pullRequests": map[string]any{
							"nodes": []map[string]any{
								{
									"number":      15,
									"title":       "Fix parser",
									"headRefOid":  "abc1234",
									"headRefName": "fix/issue-10",
									"baseRefName": "main",
									"isDraft":     false,
									"mergeable":   "MERGEABLE",
									"author":      map[string]any{"login": "swarm-runner[bot]", "__typename": "Bot"},
									"labels":      map[string]any{"nodes": []map[string]any{}},
									"closingIssuesReferences": map[string]any{
										"nodes": []map[string]any{{"number": 10}},
									},
									"commits": map[string]any{
										"nodes": []map[string]any{
											{"commit": map[string]any{"statusCheckRollup": map[string]any{"state": "SUCCESS"}}},
										},
									},
								},
							},
						},
					},
				},
			})
		case "/repos/seanoc5/publicdocs-harvest-py/commits/abc1234/check-runs":
			if r.Header.Get("If-None-Match") == `W/"chk-1"` {
				w.WriteHeader(http.StatusNotModified)
				return
			}
			w.Header().Set("ETag", `W/"chk-1"`)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"check_runs": []map[string]any{
					{"name": "pytest", "status": "completed", "conclusion": "success"},
					{"name": "ruff", "status": "completed", "conclusion": "skipped"},
				},
			})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	client := NewClient(staticToken{tok: "ghs_test"}, srv.URL, srv.Client())
	ctx := context.Background()

	snap, err := client.FetchRepoSnapshot(ctx, "seanoc5", "publicdocs-harvest-py", SnapshotOptions{Full: true})
	if err != nil {
		t.Fatalf("FetchRepoSnapshot: %v", err)
	}
	if len(snap.Issues) != 1 || snap.Issues[0].Number != 10 {
		t.Fatalf("unexpected issues: %+v", snap.Issues)
	}
	if len(snap.PullRequests) != 1 || !snap.PullRequests[0].AuthorBot || snap.PullRequests[0].HeadSHA != "abc1234" {
		t.Fatalf("unexpected PRs: %+v", snap.PullRequests)
	}

	// First REST check-runs fetch returns 200 + ETag.
	res1, err := client.FetchCheckRuns(ctx, "seanoc5", "publicdocs-harvest-py", "abc1234", "")
	if err != nil {
		t.Fatalf("FetchCheckRuns 1: %v", err)
	}
	if res1.NotModified || res1.CIState != "GREEN" || res1.ETag != `W/"chk-1"` {
		t.Fatalf("unexpected check-runs res1: %+v", res1)
	}

	// Second fetch with ETag returns 304 Not Modified.
	res2, err := client.FetchCheckRuns(ctx, "seanoc5", "publicdocs-harvest-py", "abc1234", res1.ETag)
	if err != nil {
		t.Fatalf("FetchCheckRuns 2: %v", err)
	}
	if !res2.NotModified {
		t.Fatalf("expected NotModified=true on 304, got %+v", res2)
	}
}

func TestSummarizeCheckRuns(t *testing.T) {
	if got := SummarizeCheckRuns(nil); got != "NONE" {
		t.Errorf("empty -> %s, want NONE", got)
	}
	if got := SummarizeCheckRuns([]CheckRun{{Name: "a", Status: "in_progress"}}); got != "PENDING" {
		t.Errorf("in_progress -> %s, want PENDING", got)
	}
	if got := SummarizeCheckRuns([]CheckRun{
		{Name: "a", Status: "completed", Conclusion: "success"},
		{Name: "b", Status: "completed", Conclusion: "failure"},
	}); got != "RED" {
		t.Errorf("failure -> %s, want RED", got)
	}
}

// pagedGitHub serves a fake repo with nIssues open issues (numbers 1..nIssues, issue n last
// updated n hours after base, so the newest-updated issue is nIssues) and nPRs open PRs,
// 100 per GraphQL page, honouring the cursor variable. gqlCalls counts GraphQL requests.
func pagedGitHub(t *testing.T, nIssues, nPRs int, base time.Time, gqlCalls *int) *httptest.Server {
	t.Helper()
	page := func(total int, cursor string, node func(i int) map[string]any, newestFirst bool) map[string]any {
		start := 0
		if cursor != "" {
			start, _ = strconv.Atoi(strings.TrimPrefix(cursor, "c"))
		}
		end := start + 100
		if end > total {
			end = total
		}
		nodes := []map[string]any{}
		for i := start; i < end; i++ {
			idx := i
			if newestFirst {
				idx = total - 1 - i
			}
			nodes = append(nodes, node(idx+1))
		}
		return map[string]any{
			"totalCount": total,
			"pageInfo":   map[string]any{"hasNextPage": end < total, "endCursor": fmt.Sprintf("c%d", end)},
			"nodes":      nodes,
		}
	}
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/graphql" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		*gqlCalls++
		var req struct {
			Query     string         `json:"query"`
			Variables map[string]any `json:"variables"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		cursor, _ := req.Variables["cursor"].(string)
		repo := map[string]any{}
		if strings.Contains(req.Query, "issues(first") {
			repo["issues"] = page(nIssues, cursor, func(n int) map[string]any {
				return map[string]any{
					"number": n, "title": fmt.Sprintf("issue %d", n), "state": "OPEN",
					"updatedAt": base.Add(time.Duration(n) * time.Hour).Format(time.RFC3339),
					"labels":    map[string]any{"nodes": []map[string]any{}},
				}
			}, true)
		} else {
			repo["pullRequests"] = page(nPRs, cursor, func(n int) map[string]any {
				return map[string]any{
					"number": n, "title": fmt.Sprintf("pr %d", n), "headRefOid": fmt.Sprintf("sha%04d", n),
					"updatedAt": base.Add(time.Duration(n) * time.Hour).Format(time.RFC3339),
					"labels":    map[string]any{"nodes": []map[string]any{}},
				}
			}, true)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"data": map[string]any{"repository": repo}})
	}))
}

func TestFetchRepoSnapshot_PagesWholeLargeRepo(t *testing.T) {
	calls := 0
	base := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	srv := pagedGitHub(t, 203, 100, base, &calls)
	defer srv.Close()
	client := NewClient(staticToken{tok: "t"}, srv.URL, srv.Client())

	snap, err := client.FetchRepoSnapshot(context.Background(), "o", "r", SnapshotOptions{Full: true})
	if err != nil {
		t.Fatal(err)
	}
	if len(snap.Issues) != 203 || snap.IssuesTotal != 203 || !snap.IssuesComplete || snap.IssuesCapped {
		t.Fatalf("issues: got %d of %d complete=%v capped=%v", len(snap.Issues), snap.IssuesTotal, snap.IssuesComplete, snap.IssuesCapped)
	}
	if len(snap.PullRequests) != 100 || snap.PRsTotal != 100 || !snap.PRsComplete || snap.PRsCapped {
		t.Fatalf("PRs: got %d of %d complete=%v capped=%v", len(snap.PullRequests), snap.PRsTotal, snap.PRsComplete, snap.PRsCapped)
	}
	if calls != 4 { // 3 issue pages + 1 PR page
		t.Fatalf("graphql calls = %d, want 4", calls)
	}
	if snap.Issues[0].Number != 203 || snap.Issues[202].Number != 1 {
		t.Fatalf("issues should arrive newest-updated first, got %d..%d", snap.Issues[0].Number, snap.Issues[202].Number)
	}
}

func TestFetchRepoSnapshot_PageCapIsFlaggedNotComplete(t *testing.T) {
	calls := 0
	srv := pagedGitHub(t, 203, 100, time.Now().Add(-1000*time.Hour), &calls)
	defer srv.Close()
	client := NewClient(staticToken{tok: "t"}, srv.URL, srv.Client())

	snap, err := client.FetchRepoSnapshot(context.Background(), "o", "r", SnapshotOptions{Full: true, MaxPages: 2})
	if err != nil {
		t.Fatal(err)
	}
	if len(snap.Issues) != 200 || !snap.IssuesCapped || snap.IssuesComplete {
		t.Fatalf("capped issues: got %d capped=%v complete=%v", len(snap.Issues), snap.IssuesCapped, snap.IssuesComplete)
	}
	if !snap.PRsComplete || snap.PRsCapped {
		t.Fatalf("one-page PR list must still be complete: %+v", snap)
	}
}

func TestFetchRepoSnapshot_IncrementalStopsAtFirstOlderIssue(t *testing.T) {
	calls := 0
	base := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	srv := pagedGitHub(t, 203, 5, base, &calls)
	defer srv.Close()
	client := NewClient(staticToken{tok: "t"}, srv.URL, srv.Client())

	// Issue n was updated at base+n hours; Since = base+198h keeps issues 198..203 only.
	snap, err := client.FetchRepoSnapshot(context.Background(), "o", "r", SnapshotOptions{Since: base.Add(198 * time.Hour)})
	if err != nil {
		t.Fatal(err)
	}
	if len(snap.Issues) != 6 || snap.Issues[5].Number != 198 {
		t.Fatalf("incremental issues = %d (last %d), want 6 ending at 198", len(snap.Issues), snap.Issues[len(snap.Issues)-1].Number)
	}
	if snap.IssuesComplete {
		t.Fatal("an early-stopped read must not be flagged complete")
	}
	if len(snap.PullRequests) != 5 || !snap.PRsComplete {
		t.Fatalf("PRs are always read in full: got %d complete=%v", len(snap.PullRequests), snap.PRsComplete)
	}
	if calls != 2 { // 1 issue page + 1 PR page
		t.Fatalf("graphql calls = %d, want 2", calls)
	}
}

func TestClient_IssueIsOpen(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/repos/o/r/issues/1":
			_, _ = w.Write([]byte(`{"state":"open"}`))
		case "/repos/o/r/issues/2":
			_, _ = w.Write([]byte(`{"state":"closed"}`))
		case "/repos/o/r/issues/4":
			w.WriteHeader(http.StatusGone)
		case "/repos/o/r/issues/6": // transferred: 301 to another repo's open issue
			http.Redirect(w, r, "/repos/o/new/issues/9", http.StatusMovedPermanently)
		case "/repos/o/new/issues/9":
			_, _ = w.Write([]byte(`{"state":"open","repository_url":"https://api.github.com/repos/o/new"}`))
		case "/repos/o/r/issues/7": // body names a different repo, no redirect
			_, _ = w.Write([]byte(`{"state":"open","repository_url":"https://api.github.com/repos/o/other"}`))
		case "/repos/o/r/issues/8":
			_, _ = w.Write([]byte(`{"state":"open","repository_url":"https://api.github.com/repos/O/R"}`))
		case "/repos/o/r/issues/5":
			w.WriteHeader(http.StatusInternalServerError)
		case "/repos/o/r": // the configured repo is itself, so other-repo answers are transfers
			_, _ = w.Write([]byte(`{"full_name":"o/r"}`))
		case "/repos/o/old/issues/3": // configured repo renamed: every issue answers 301
			http.Redirect(w, r, "/repos/o/ren/issues/3", http.StatusMovedPermanently)
		case "/repos/o/ren/issues/3":
			_, _ = w.Write([]byte(`{"state":"open","repository_url":"https://api.github.com/repos/o/ren"}`))
		case "/repos/o/old":
			http.Redirect(w, r, "/repos/o/ren", http.StatusMovedPermanently)
		case "/repos/o/ren":
			_, _ = w.Write([]byte(`{"full_name":"o/ren"}`))
		case "/repos/o/bad/issues/3": // redirected, but the repo check itself fails
			http.Redirect(w, r, "/repos/o/elsewhere/issues/3", http.StatusMovedPermanently)
		case "/repos/o/elsewhere/issues/3":
			_, _ = w.Write([]byte(`{"state":"open","repository_url":"https://api.github.com/repos/o/elsewhere"}`))
		case "/repos/o/bad":
			w.WriteHeader(http.StatusInternalServerError)
		// Real GitHub 301s point at numeric-id URLs that name no owner/repo.
		case "/repos/o/xfer/issues/3": // transferred: id-form redirect, body names the new repo
			http.Redirect(w, r, "/repositories/222/issues/3", http.StatusMovedPermanently)
		case "/repositories/222/issues/3":
			_, _ = w.Write([]byte(`{"state":"open","repository_url":"https://api.github.com/repos/o/moved"}`))
		case "/repos/o/xfer":
			_, _ = w.Write([]byte(`{"full_name":"o/xfer"}`))
		case "/repos/o/oldid/issues/3": // renamed: id-form redirect, body names the new name
			http.Redirect(w, r, "/repositories/333/issues/3", http.StatusMovedPermanently)
		case "/repositories/333/issues/3":
			_, _ = w.Write([]byte(`{"state":"open","repository_url":"https://api.github.com/repos/o/newid"}`))
		case "/repos/o/oldid":
			http.Redirect(w, r, "/repositories/333", http.StatusMovedPermanently)
		case "/repositories/333":
			_, _ = w.Write([]byte(`{"full_name":"o/newid"}`))
		case "/repos/o/noname/issues/3": // id-form redirect and a body that names no repo
			http.Redirect(w, r, "/repositories/444/issues/3", http.StatusMovedPermanently)
		case "/repositories/444/issues/3":
			_, _ = w.Write([]byte(`{"state":"open"}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()
	client := NewClient(staticToken{tok: "t"}, srv.URL, srv.Client())
	ctx := context.Background()
	if open, err := client.IssueIsOpen(ctx, "o", "r", 1); err != nil || !open {
		t.Fatalf("issue 1: open=%v err=%v", open, err)
	}
	if open, err := client.IssueIsOpen(ctx, "o", "r", 2); err != nil || open {
		t.Fatalf("issue 2: open=%v err=%v", open, err)
	}
	// 404 (deleted/transferred) and 410 mean the issue is gone: not open, no error.
	for _, n := range []int{3, 4} {
		if open, err := client.IssueIsOpen(ctx, "o", "r", n); err != nil || open {
			t.Fatalf("issue %d (gone): open=%v err=%v, want false,nil", n, open, err)
		}
	}
	for _, n := range []int{6, 7} {
		if open, err := client.IssueIsOpen(ctx, "o", "r", n); err != nil || open {
			t.Fatalf("issue %d (other repo): open=%v err=%v, want false,nil", n, open, err)
		}
	}
	if open, err := client.IssueIsOpen(ctx, "o", "r", 8); err != nil || !open {
		t.Fatalf("issue 8 (same repo, own repository_url): open=%v err=%v", open, err)
	}
	// Renamed configured repo: the redirect is followed and the issue stays open.
	if open, err := client.IssueIsOpen(ctx, "o", "old", 3); err != nil || !open {
		t.Fatalf("renamed repo: open=%v err=%v, want true,nil", open, err)
	}
	// Id-form redirects (what GitHub really sends): transfer closes, rename stays open.
	if open, err := client.IssueIsOpen(ctx, "o", "xfer", 3); err != nil || open {
		t.Fatalf("id-form transfer: open=%v err=%v, want false,nil", open, err)
	}
	if open, err := client.IssueIsOpen(ctx, "o", "oldid", 3); err != nil || !open {
		t.Fatalf("id-form rename: open=%v err=%v, want true,nil", open, err)
	}
	// Redirected with no repo named anywhere: an error, never a close.
	if open, err := client.IssueIsOpen(ctx, "o", "noname", 3); err == nil || open {
		t.Fatalf("unnamed redirect: open=%v err=%v, want false,error", open, err)
	}
	// Failed rename-vs-transfer check: an error, so callers never close anything.
	if open, err := client.IssueIsOpen(ctx, "o", "bad", 3); err == nil || open {
		t.Fatalf("failed repo check: open=%v err=%v, want false,error", open, err)
	}
	if _, err := client.IssueIsOpen(ctx, "o", "r", 5); err == nil {
		t.Fatal("a server error must return an error, never a confident answer")
	}
}
