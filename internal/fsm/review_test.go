package fsm

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

func stubReviewScript(t *testing.T, code int, text string) string {
	t.Helper()
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "scripts"), 0o755); err != nil {
		t.Fatal(err)
	}
	body := fmt.Sprintf("#!/bin/sh\necho '%s'\nexit %d\n", text, code)
	if err := os.WriteFile(filepath.Join(root, "scripts", "self-review-pr.sh"), []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	return root
}

func TestRunReview_ExitCodeMapping(t *testing.T) {
	cases := []struct {
		code int
		want string
	}{
		{0, "APPROVE"},
		{3, "APPROVE_WITH_CAVEATS"},
		{2, "BLOCK"},
		{4, ReviewNotRun},
		{1, ReviewNotRun},
		{5, ReviewNotRun},
		{127, ReviewNotRun},
		{255, ReviewNotRun},
	}
	for _, c := range cases {
		t.Run(fmt.Sprint(c.code), func(t *testing.T) {
			b := &ScriptGateBridge{RunnerRoot: stubReviewScript(t, c.code, "caveat text here")}
			out, err := b.RunReview(context.Background(), t.TempDir(), 7)
			if err != nil {
				t.Fatalf("err = %v", err)
			}
			if out.Verdict != c.want {
				t.Fatalf("exit %d: verdict %q, want %q", c.code, out.Verdict, c.want)
			}
			if !strings.Contains(out.Summary, "caveat text here") {
				t.Fatalf("summary lost script text: %q", out.Summary)
			}
		})
	}
}

func TestRunReview_MissingScriptIsNotApproval(t *testing.T) {
	b := &ScriptGateBridge{RunnerRoot: t.TempDir()}
	out, _ := b.RunReview(context.Background(), t.TempDir(), 7)
	if out.Verdict != ReviewNotRun {
		t.Fatalf("verdict %q, want %q", out.Verdict, ReviewNotRun)
	}
}

func reviewingEngine(t *testing.T, out ReviewOutcome) (store.PullRequest, *store.Store) {
	t.Helper()
	ctx := context.Background()
	st := newTestStore(t)
	eng := &Engine{Store: st, Bridge: &fakeBridge{reviewOut: out}}
	cfg := &config.RepoConfig{Repo: "seanoc5/publicdocs-harvest-py", LocalPath: "/tmp/publicdocs"}
	pr := store.PullRequest{ProjectID: cfg.Repo, Number: 9, HeadSHA: "abc", FSMState: "reviewing", RiskEffective: "medium", CIState: "GREEN"}
	got, err := eng.StepPR(ctx, cfg, pr, "{}")
	if err != nil {
		t.Fatal(err)
	}
	return got, st
}

func TestFSM_ReviewVerdictHolds(t *testing.T) {
	cases := []struct {
		verdict, wantHold, wantReason string
	}{
		{"APPROVE_WITH_CAVEATS", "", "review caveats: the caveat"},
		{"BLOCK", "review", "review BLOCK: the caveat"},
		{ReviewNotRun, "review", "review did not run: the caveat"},
		{"SOMETHING_NEW", "review", "unrecognized verdict"},
	}
	for _, c := range cases {
		t.Run(c.verdict, func(t *testing.T) {
			pr, st := reviewingEngine(t, ReviewOutcome{Verdict: c.verdict, Summary: "the caveat"})
			if pr.FSMState != "needs_human" {
				t.Fatalf("state %q, want needs_human", pr.FSMState)
			}
			if pr.HoldReason != c.wantHold {
				t.Fatalf("hold %q, want %q", pr.HoldReason, c.wantHold)
			}
			decs, err := st.ListDecisions(context.Background(), "")
			if err != nil || len(decs) != 1 {
				t.Fatalf("decisions = %d, err %v; want 1", len(decs), err)
			}
			payload := decs[0].FactsJSON
			if !strings.Contains(payload, c.wantReason) {
				t.Fatalf("event %s lacks %q", payload, c.wantReason)
			}
		})
	}
}
