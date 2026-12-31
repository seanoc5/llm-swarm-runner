package control

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

func TestControlServer_UnixSocketEndToEnd(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	tmp := t.TempDir()
	st, err := store.Open(filepath.Join(tmp, "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	projID := "seanoc5/publicdocs-harvest-py"
	_ = st.UpsertProject(ctx, store.Project{ID: projID, LocalPath: "/tmp/publicdocs", ConfigSHA: "c1"})
	_ = st.UpsertIssue(ctx, store.Issue{
		ProjectID:    projID,
		Number:       7,
		State:        "running",
		Title:        "Fix parser",
		WorktreePath: "/tmp/wt-7",
		ContainerID:  "swarm-publicdocs-7",
	})

	logPath := filepath.Join(tmp, "run-7.ndjson")
	ndjson := `{"type":"system","subtype":"init","session_id":"sess-7"}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash"},{"type":"text","text":"Running pytest"}]}}
`
	if err := os.WriteFile(logPath, []byte(ndjson), 0o644); err != nil {
		t.Fatal(err)
	}
	_ = st.InsertRun(ctx, store.Run{
		ID:            "run-7",
		ProjectID:     projID,
		IssueNumber:   7,
		Kind:          "worker",
		Driver:        "claude",
		SessionID:     "sess-7",
		Status:        "running",
		StreamLogPath: logPath,
	})
	_ = st.UpsertPullRequest(ctx, store.PullRequest{
		ProjectID:     projID,
		Number:        12,
		IssueNumber:   7,
		HeadSHA:       "sha-v1",
		BaseBranch:    "main",
		Mergeable:     "MERGEABLE",
		CIState:       "GREEN",
		RiskEffective: "medium",
		FSMState:      "needs_human",
	})
	_ = st.OpenDecision(ctx, store.Decision{
		ID:        "dec-1",
		ProjectID: projID,
		Kind:      "merge_approval",
		RefType:   "pr",
		RefID:     "12",
		PinnedSHA: "sha-v1",
		FactsJSON: `{"pr":12}`,
		Options: []store.DecisionOption{
			{Key: "merge", CommandType: "merge_pr", PinnedSHA: "sha-v1"},
		},
	})

	sockPath := filepath.Join(tmp, "swarmd.sock")
	srv := NewServer("minti9", st, nil)
	if _, _, err := srv.ListenUnix(ctx, sockPath); err != nil {
		t.Fatalf("ListenUnix: %v", err)
	}

	client := NewClient(sockPath)

	// 1. Status
	snap, err := client.Status(ctx)
	if err != nil {
		t.Fatalf("Status: %v", err)
	}
	if len(snap.Projects) != 1 || len(snap.Decisions) != 1 {
		t.Fatalf("unexpected status snapshot: %+v", snap)
	}

	// 2. Inspect + Tail (accepts short repo name too!)
	info, err := client.InspectRun(ctx, "publicdocs-harvest-py", 7)
	if err != nil || info.SessionID != "sess-7" {
		t.Fatalf("InspectRun got (%+v, %v)", info, err)
	}
	var tailBuf bytes.Buffer
	if err := client.TailRun(ctx, "publicdocs-harvest-py", 7, false, false, &tailBuf); err != nil {
		t.Fatalf("TailRun: %v", err)
	}
	if !strings.Contains(tailBuf.String(), "Running pytest") {
		t.Fatalf("expected formatted stream output, got %q", tailBuf.String())
	}

	// 3. Stale SHA refusal (simulate PR head moving to sha-v2 before decide)
	_ = st.UpsertPullRequest(ctx, store.PullRequest{
		ProjectID:     projID,
		Number:        12,
		IssueNumber:   7,
		HeadSHA:       "sha-v2",
		BaseBranch:    "main",
		Mergeable:     "MERGEABLE",
		CIState:       "GREEN",
		RiskEffective: "medium",
		FSMState:      "needs_human",
	})
	if _, err := client.ResolveDecision(ctx, "dec-1", ResolveRequest{Option: "merge", Actor: "sean"}); err == nil || !strings.Contains(err.Error(), "head_sha_moved") {
		t.Fatalf("expected head_sha_moved refusal, got err=%v", err)
	}

	// 4. Matching SHA resolves cleanly and records command.
	_ = st.UpsertPullRequest(ctx, store.PullRequest{
		ProjectID:     projID,
		Number:        12,
		IssueNumber:   7,
		HeadSHA:       "sha-v1",
		BaseBranch:    "main",
		Mergeable:     "MERGEABLE",
		CIState:       "GREEN",
		RiskEffective: "medium",
		FSMState:      "needs_human",
	})
	res, err := client.ResolveDecision(ctx, "dec-1", ResolveRequest{Option: "merge", Actor: "sean"})
	if err != nil || res.Status != "applied" {
		t.Fatalf("ResolveDecision got (%+v, %v)", res, err)
	}
}

func TestControlServer_StatusExposesSlug(t *testing.T) {
	ctx := context.Background()
	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	_ = st.UpsertProject(ctx, store.Project{ID: "seanoc5/oconeco-ui", LocalPath: "/a", ConfigSHA: "c"})
	_ = st.UpsertProject(ctx, store.Project{ID: "seanoc5/publicdocs-harvest-py", LocalPath: "/b", ConfigSHA: "c"})
	srv := NewServer("h", st, nil)
	srv.Slugs = map[string]string{"seanoc5/publicdocs-harvest-py": "pdocs"} // oconeco-ui falls back to auto

	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/v1/status", nil))
	var snap StatusSnapshot
	if err := json.Unmarshal(rec.Body.Bytes(), &snap); err != nil {
		t.Fatalf("decode: %v (%s)", err, rec.Body.String())
	}
	got := map[string]string{}
	for _, p := range snap.Projects {
		got[p.ID] = p.Slug
	}
	if got["seanoc5/publicdocs-harvest-py"] != "pdocs" || got["seanoc5/oconeco-ui"] != "ocui" {
		t.Errorf("slugs = %v", got)
	}
	if !strings.Contains(rec.Body.String(), `"id":"seanoc5/oconeco-ui"`) {
		t.Errorf("canonical id must remain in snapshot: %s", rec.Body.String())
	}
}

// A silent event (user tool result, prints nothing) still advances the carried
// time, so a later event without its own time shows the silent event's time.
func TestRunTail_CarriesTimeThroughSilentEvents(t *testing.T) {
	ctx := context.Background()
	tmp := t.TempDir()
	st, err := store.Open(filepath.Join(tmp, "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	projID := "seanoc5/tail-proj"
	_ = st.UpsertProject(ctx, store.Project{ID: projID, LocalPath: "/tmp/tail", ConfigSHA: "c1"})
	_ = st.UpsertIssue(ctx, store.Issue{ProjectID: projID, Number: 9, State: "running", Title: "t", WorktreePath: "/tmp/wt-9"})

	logPath := filepath.Join(tmp, "run-9.ndjson")
	ndjson := strings.Join([]string{
		`{"type":"assistant","message":{"content":[{"type":"text","text":"no time yet"}]}}`,
		`{"type":"assistant","timestamp":"2026-12-30T10:00:00Z","message":{"content":[{"type":"text","text":"first"}]}}`,
		`{"type":"user","timestamp":"2026-12-30T10:09:00Z","message":{"content":[{"type":"tool_result"}]}}`,
		`{"type":"assistant","message":{"content":[{"type":"text","text":"after silent"}]}}`,
	}, "\n") + "\n"
	if err := os.WriteFile(logPath, []byte(ndjson), 0o644); err != nil {
		t.Fatal(err)
	}
	_ = st.InsertRun(ctx, store.Run{ID: "run-9", ProjectID: projID, IssueNumber: 9, Kind: "worker", Driver: "claude", Status: "running", StreamLogPath: logPath})

	srv := NewServer("h", st, nil)
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/v1/runs/tail?project=tail-proj&issue=9", nil))
	want := "assistant: no time yet\n" +
		"[2026-12-30T10:00:00Z] assistant: first\n" +
		"[2026-12-30T10:09:00Z] assistant: after silent\n"
	if got := rec.Body.String(); got != want {
		t.Fatalf("tail output:\n got %q\nwant %q", got, want)
	}
}
