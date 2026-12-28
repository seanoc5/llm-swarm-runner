package ghsync

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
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

	snap, err := client.FetchRepoSnapshot(ctx, "seanoc5", "publicdocs-harvest-py")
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
