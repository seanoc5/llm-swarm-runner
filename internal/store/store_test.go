package store

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"
)

func TestStore_WALModeAndAllTablesCRUD(t *testing.T) {
	ctx := context.Background()
	dbPath := filepath.Join(t.TempDir(), "swarm.db")

	st, err := Open(dbPath)
	if err != nil {
		t.Fatalf("Open failed: %v", err)
	}
	defer st.Close()

	// Verify WAL journal mode is active on file DB.
	var mode string
	if err := st.DB().QueryRow("PRAGMA journal_mode").Scan(&mode); err != nil {
		t.Fatalf("pragma journal_mode: %v", err)
	}
	if mode != "wal" {
		t.Fatalf("journal_mode = %q, want wal", mode)
	}

	// 1. Projects
	proj := Project{
		ID:        "seanoc5/publicdocs-harvest-py",
		LocalPath: "/opt/work/oconeco/publicdocs-harvest-py",
		ConfigSHA: "abc123",
	}
	if err := st.UpsertProject(ctx, proj); err != nil {
		t.Fatalf("UpsertProject: %v", err)
	}
	if err := st.UpdateProjectSync(ctx, proj.ID, `W/"etag-1"`); err != nil {
		t.Fatalf("UpdateProjectSync: %v", err)
	}
	projs, err := st.ListProjects(ctx)
	if err != nil || len(projs) != 1 || projs[0].LastRestETag != `W/"etag-1"` {
		t.Fatalf("ListProjects got %+v, err=%v", projs, err)
	}

	// 2. Issues
	iss := Issue{
		ProjectID: proj.ID,
		Number:    7,
		State:     "eligible",
		Title:     "Fix parser",
		Labels:    []string{"night-ok"},
		DependsOn: []int{3},
	}
	if err := st.UpsertIssue(ctx, iss); err != nil {
		t.Fatalf("UpsertIssue: %v", err)
	}
	gotIss, err := st.GetIssue(ctx, proj.ID, 7)
	if err != nil || gotIss.Title != "Fix parser" || len(gotIss.DependsOn) != 1 {
		t.Fatalf("GetIssue got %+v, err=%v", gotIss, err)
	}

	// 3. Runs
	run := Run{
		ID:            "01JTESTRUN0000000000000001",
		ProjectID:     proj.ID,
		IssueNumber:   7,
		Kind:          "worker",
		Driver:        "claude",
		Model:         "claude-sonnet-5-5",
		Status:        "running",
		StreamLogPath: "/tmp/run.ndjson",
	}
	if err := st.InsertRun(ctx, run); err != nil {
		t.Fatalf("InsertRun: %v", err)
	}
	run.Status = "ok"
	run.SessionID = "sess-abc"
	run.CostUSD = 0.42
	if err := st.FinishRun(ctx, run); err != nil {
		t.Fatalf("FinishRun: %v", err)
	}
	gotRun, err := st.LatestRunForIssue(ctx, proj.ID, 7)
	if err != nil || gotRun.SessionID != "sess-abc" || gotRun.Status != "ok" {
		t.Fatalf("LatestRunForIssue got %+v, err=%v", gotRun, err)
	}

	// 4. Pull Requests (C3 authoritative risk_effective + hold_reason)
	pr := PullRequest{
		ProjectID:     proj.ID,
		Number:        12,
		IssueNumber:   7,
		HeadSHA:       "deadbeef",
		BaseBranch:    "main",
		Mergeable:     "MERGEABLE",
		CIState:       "GREEN",
		RiskClaimed:   "low",
		RiskEffective: "medium",
		RiskReasons:   []string{"max_lines>300"},
		HoldReason:    "",
		FSMState:      "reviewing",
	}
	if err := st.UpsertPullRequest(ctx, pr); err != nil {
		t.Fatalf("UpsertPullRequest: %v", err)
	}
	gotPR, err := st.GetPullRequest(ctx, proj.ID, 12)
	if err != nil || gotPR.RiskEffective != "medium" || len(gotPR.RiskReasons) != 1 {
		t.Fatalf("GetPullRequest got %+v, err=%v", gotPR, err)
	}

	// 5. Decisions
	dec := Decision{
		ID:        "01JTESTDEC0000000000000001",
		ProjectID: proj.ID,
		Kind:      "merge_approval",
		RefType:   "pr",
		RefID:     "12",
		PinnedSHA: "deadbeef",
		FactsJSON: `{"risk":"medium"}`,
		Options:   []DecisionOption{{Key: "merge", CommandType: "merge_pr", PinnedSHA: "deadbeef"}},
	}
	if err := st.OpenDecision(ctx, dec); err != nil {
		t.Fatalf("OpenDecision: %v", err)
	}
	openDecs, err := st.ListDecisions(ctx, "open")
	if err != nil || len(openDecs) != 1 {
		t.Fatalf("ListDecisions got %+v, err=%v", openDecs, err)
	}
	if err := st.ResolveDecision(ctx, dec.ID, "resolved", `{"option":"merge"}`); err != nil {
		t.Fatalf("ResolveDecision: %v", err)
	}
	if err := st.ResolveDecision(ctx, dec.ID, "resolved", `{}`); err == nil {
		t.Fatalf("expected error resolving an already-resolved decision")
	}

	// 6. Desk Outbox (idempotent on event_id)
	if err := st.EnqueueOutbox(ctx, "evt-1", "decision.opened", `{"id":"1"}`); err != nil {
		t.Fatalf("EnqueueOutbox: %v", err)
	}
	if err := st.EnqueueOutbox(ctx, "evt-1", "decision.opened", `{"id":"1"}`); err != nil {
		t.Fatalf("idempotent EnqueueOutbox failed: %v", err)
	}
	pending, err := st.PendingOutbox(ctx, 10)
	if err != nil || len(pending) != 1 {
		t.Fatalf("PendingOutbox got %+v, err=%v", pending, err)
	}
	if err := st.MarkOutboxDelivered(ctx, "evt-1"); err != nil {
		t.Fatalf("MarkOutboxDelivered: %v", err)
	}
	pending, _ = st.PendingOutbox(ctx, 10)
	if len(pending) != 0 {
		t.Fatalf("expected 0 pending outbox after delivery, got %d", len(pending))
	}

	// 7. Commands Applied (single-use replay protection)
	cmd := CommandApplied{
		CommandID:   "cmd-1",
		DecisionID:  dec.ID,
		CommandType: "merge_pr",
		Actor:       "sean",
		PinnedSHA:   "deadbeef",
		PayloadJSON: `{}`,
		Status:      "applied",
		ResultJSON:  `{"merged":true}`,
	}
	if err := st.RecordCommandApplied(ctx, cmd); err != nil {
		t.Fatalf("RecordCommandApplied: %v", err)
	}
	if err := st.RecordCommandApplied(ctx, cmd); !errors.Is(err, ErrAlreadyApplied) {
		t.Fatalf("expected ErrAlreadyApplied on replay, got %v", err)
	}

	// 8. Events + pruning
	if err := st.AppendEvent(ctx, proj.ID, "pr.merged", `{"pr":12}`); err != nil {
		t.Fatalf("AppendEvent: %v", err)
	}
	evts, err := st.ListRecentEvents(ctx, 10)
	if err != nil || len(evts) != 1 || evts[0].Category != "pr.merged" {
		t.Fatalf("ListRecentEvents got %+v, err=%v", evts, err)
	}
	pruned, err := st.PruneOldEvents(ctx, time.Now().UTC().Add(time.Hour))
	if err != nil || pruned != 1 {
		t.Fatalf("PruneOldEvents pruned=%d err=%v", pruned, err)
	}
}
