package main

import (
	"context"
	"path/filepath"
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/control"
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
	if err := st.UpsertProject(ctx, store.Project{ID: proj, LocalPath: "/tmp/r", ConfigSHA: "c1"}); err != nil {
		t.Fatalf("UpsertProject: %v", err)
	}
	iss := store.Issue{ProjectID: proj, Number: 7, Title: "T", RetryCount: 1}

	if got := retryContext(ctx, st, proj, iss); got != "" {
		t.Fatalf("expected empty context, got %q", got)
	}
	for _, payload := range []string{
		`{"issue":7,"note":"old note"}`,
		`{"issue":8,"note":"other issue"}`,
		`{"issue":7,"note":"use the helper, not a copy"}`,
	} {
		if err := st.AppendEvent(ctx, proj, eventIssueRequeued, payload); err != nil {
			t.Fatalf("AppendEvent: %v", err)
		}
	}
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

// Attempt 1 fails verification, attempt 2 passes (then ends for another
// reason): attempt 3's prompt must not claim the previous attempt failed.
func TestRetryContext_PassedVerifyClearsEarlierFailure(t *testing.T) {
	ctx := context.Background()
	st := openTestStore(t)
	proj := "o/r"
	if err := st.UpsertProject(ctx, store.Project{ID: proj, LocalPath: "/tmp/r", ConfigSHA: "c1"}); err != nil {
		t.Fatalf("UpsertProject: %v", err)
	}
	iss := store.Issue{ProjectID: proj, Number: 7, Title: "T", RetryCount: 1}

	recordVerifyFailure(ctx, st, proj, 7, 1, "FAIL TestFoo: boom")
	if got := retryContext(ctx, st, proj, iss); !strings.Contains(got, "boom") {
		t.Fatalf("attempt 2 should see the failure, got %q", got)
	}

	recordVerifyPass(ctx, st, proj, 7, 1)
	iss.RetryCount = 2
	got := retryContext(ctx, st, proj, iss)
	if strings.Contains(got, "failed verification") || strings.Contains(got, "boom") {
		t.Fatalf("attempt 3 prompt claims a stale failure:\n%s", got)
	}

	// A fresh failure after the pass is shown again.
	recordVerifyFailure(ctx, st, proj, 7, 1, "FAIL TestBar: bang")
	if got := retryContext(ctx, st, proj, iss); !strings.Contains(got, "bang") {
		t.Fatalf("new failure should be shown, got %q", got)
	}
}

func TestTrimTail(t *testing.T) {
	long := strings.Repeat("a", 100) + "END"
	got := trimTail(long, 10)
	if !strings.HasSuffix(got, "aaaaaaaEND") || len(got) > 40 {
		t.Fatalf("bad trim: %q", got)
	}
}

// TestRequeueIssue_NoteReachesNextPrompt drives the operator's requeue through
// the command executor and checks the prompt built for the requeued issue.
func TestRequeueIssue_NoteReachesNextPrompt(t *testing.T) {
	ctx := context.Background()
	st := openTestStore(t)
	proj := "o/r"
	if err := st.UpsertProject(ctx, store.Project{ID: proj, LocalPath: "/tmp/r", ConfigSHA: "c1"}); err != nil {
		t.Fatalf("UpsertProject: %v", err)
	}
	if err := st.UpsertIssue(ctx, store.Issue{ProjectID: proj, Number: 5, State: "pr_open", Title: "T"}); err != nil {
		t.Fatalf("UpsertIssue: %v", err)
	}
	execFn := NewCommandExecutor(st, map[string]*config.RepoConfig{proj: {Repo: proj, LocalPath: "/tmp/r"}}, &stubBridge{}, &stubGHOps{})

	dec := &store.Decision{ID: "d1", ProjectID: proj, RefType: "issue", RefID: "5"}
	opt := store.DecisionOption{Key: "requeue", CommandType: "requeue_issue"}
	if err := execFn(ctx, dec, opt, control.ResolveRequest{Actor: "sean", Note: "reuse the existing helper"}); err != nil {
		t.Fatalf("requeue_issue: %v", err)
	}

	iss, err := st.GetIssue(ctx, proj, 5)
	if err != nil {
		t.Fatalf("GetIssue: %v", err)
	}
	if iss.State != "eligible" || iss.RetryCount != 1 {
		t.Fatalf("expected eligible + retry=1, got %+v", iss)
	}
	prompt := buildWorkerPrompt("tmpl", proj, iss.Title, *iss, retryContext(ctx, st, proj, *iss))
	if !strings.Contains(prompt, "reuse the existing helper") {
		t.Fatalf("prompt missing requeue note:\n%s", prompt)
	}
}
