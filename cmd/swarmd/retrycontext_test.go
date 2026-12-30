package main

import (
	"context"
	"path/filepath"
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

func openTestStore(t *testing.T) *store.Store {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	return st
}

func TestRetryContext_NoteAndFailureInPrompt(t *testing.T) {
	ctx := context.Background()
	st := openTestStore(t)
	proj := "o/r"
	iss := store.Issue{ProjectID: proj, Number: 7, Title: "T", RetryCount: 1}

	if got := retryContext(ctx, st, proj, iss); got != "" {
		t.Fatalf("expected empty context, got %q", got)
	}
	_ = st.AppendEvent(ctx, proj, eventIssueRequeued, `{"issue":7,"note":"old note"}`)
	_ = st.AppendEvent(ctx, proj, eventIssueRequeued, `{"issue":8,"note":"other issue"}`)
	_ = st.AppendEvent(ctx, proj, eventIssueRequeued, `{"issue":7,"note":"use the helper, not a copy"}`)
	recordVerifyFailure(ctx, st, proj, 7, 2, "FAIL TestFoo: boom")

	prompt := buildWorkerPrompt("tmpl", proj, iss.Title, iss, retryContext(ctx, st, proj, iss))
	for _, want := range []string{"use the helper, not a copy", "FAIL TestFoo: boom", "Assigned Issue #7"} {
		if !strings.Contains(prompt, want) {
			t.Errorf("prompt missing %q:\n%s", want, prompt)
		}
	}
	if strings.Contains(prompt, "old note") || strings.Contains(prompt, "other issue") {
		t.Errorf("prompt has stale or foreign note:\n%s", prompt)
	}

	// First attempt (RetryCount 0) must not carry a failure.
	iss.RetryCount = 0
	if strings.Contains(retryContext(ctx, st, proj, iss), "boom") {
		t.Error("failure output leaked into a first attempt")
	}
}

func TestTrimTail(t *testing.T) {
	long := strings.Repeat("a", 100) + "END"
	got := trimTail(long, 10)
	if !strings.HasSuffix(got, "aaaaaaaEND") || len(got) > 40 {
		t.Fatalf("bad trim: %q", got)
	}
}

func TestRepairPR_Bounded(t *testing.T) {
	ctx := context.Background()
	st := openTestStore(t)
	proj := "o/r"
	_ = st.UpsertIssue(ctx, store.Issue{ProjectID: proj, Number: 3, State: "pr_open", Title: "T"})
	d := &Dispatcher{Store: st}
	pr := store.PullRequest{ProjectID: proj, Number: 30, IssueNumber: 3, HeadSHA: "abc", BaseBranch: "master", CIState: "RED", Mergeable: "MERGEABLE"}

	if ok, reason := d.RepairPR(ctx, proj, store.PullRequest{CIState: "GREEN", Mergeable: "MERGEABLE", IssueNumber: 3}, ""); ok || reason != "no_repair_needed" {
		t.Fatalf("green PR must not repair, got (%v,%q)", ok, reason)
	}
	for i := 0; i < maxRepairRuns; i++ {
		if ok, reason := d.RepairPR(ctx, proj, pr, "FAIL TestBar"); !ok {
			t.Fatalf("repair %d refused: %s", i+1, reason)
		}
	}
	if ok, reason := d.RepairPR(ctx, proj, pr, "FAIL TestBar"); ok || reason != "repair_limit_reached" {
		t.Fatalf("expected limit reached, got (%v,%q)", ok, reason)
	}
	iss, _ := st.GetIssue(ctx, proj, 3)
	if iss.State != "eligible" {
		t.Fatalf("issue state = %q, want eligible", iss.State)
	}
	if !strings.Contains(retryContext(ctx, st, proj, *iss), "CI is red on PR #30") {
		t.Fatal("repair context missing from next prompt")
	}
}
