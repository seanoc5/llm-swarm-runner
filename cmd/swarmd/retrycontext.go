package main

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

const (
	eventIssueRequeued = "issue.requeued"
	eventVerifyFailed  = "verify.failed"
	eventVerifyPassed  = "verify.passed"
	eventTampered      = "worktree.tampered"

	// maxFailureChars bounds the verify output carried into a prompt (tail is kept).
	maxFailureChars = 4000
)

// trimTail keeps the last max bytes of s (failures end with the useful lines).
func trimTail(s string, max int) string {
	s = strings.TrimSpace(s)
	if max <= 0 || len(s) <= max {
		return s
	}
	return "...[truncated]...\n" + s[len(s)-max:]
}

func recordVerifyFailure(ctx context.Context, st *store.Store, project string, issue, attempts int, output string) {
	payload, _ := json.Marshal(map[string]any{"issue": issue, "attempts": attempts, "output": trimTail(output, maxFailureChars)})
	_ = st.AppendEvent(ctx, project, eventVerifyFailed, string(payload))
}

// recordWorktreeTampered leaves a visible reason when a worker's result is refused
// because it rewrote the pointers that say where git lives (#1332).
func recordWorktreeTampered(ctx context.Context, st *store.Store, project string, issue int, reason string) {
	payload, _ := json.Marshal(map[string]any{"issue": issue, "reason": reason})
	_ = st.AppendEvent(ctx, project, eventTampered, string(payload))
}

// recordVerifyPass marks the failure history as resolved: a later attempt passed
// verification, so earlier verify.failed output must not be shown as current.
func recordVerifyPass(ctx context.Context, st *store.Store, project string, issue, attempts int) {
	payload, _ := json.Marshal(map[string]any{"issue": issue, "attempts": attempts})
	_ = st.AppendEvent(ctx, project, eventVerifyPassed, string(payload))
}

// retryContext renders the operator's latest requeue note and, on a retry, the
// last verify failure output. Empty when there is nothing to carry over.
func retryContext(ctx context.Context, st *store.Store, project string, iss store.Issue) string {
	if st == nil {
		return ""
	}
	var b strings.Builder
	if ev, err := st.LatestIssueEvent(ctx, project, eventIssueRequeued, iss.Number); err == nil && ev != nil {
		var p struct {
			Note string `json:"note"`
		}
		if json.Unmarshal([]byte(ev.PayloadJSON), &p) == nil && strings.TrimSpace(p.Note) != "" {
			fmt.Fprintf(&b, "\nOperator requeue note (%s): %s\n", ev.TS, strings.TrimSpace(p.Note))
		}
	}
	if iss.RetryCount > 0 {
		ev, err := st.LatestIssueEvent(ctx, project, eventVerifyFailed, iss.Number)
		// A verify.passed event newer than the failure means a later attempt fixed it.
		if pass, perr := st.LatestIssueEvent(ctx, project, eventVerifyPassed, iss.Number); perr == nil && pass != nil && ev != nil && pass.ID > ev.ID {
			ev = nil
		}
		if err == nil && ev != nil {
			var p struct {
				Output string `json:"output"`
			}
			if json.Unmarshal([]byte(ev.PayloadJSON), &p) == nil && strings.TrimSpace(p.Output) != "" {
				fmt.Fprintf(&b, "\nThe previous attempt failed verification (%s). Last output:\n```\n%s\n```\n", ev.TS, p.Output)
			}
		}
	}
	return b.String()
}

func buildWorkerPrompt(template, repo, title string, iss store.Issue, extra string) string {
	p := fmt.Sprintf("%s\n\n---\nAssigned Issue #%d (%s): %s\n", template, iss.Number, repo, title)
	if extra != "" {
		p += "\n## Context from earlier attempts\n" + extra
	}
	return p
}
