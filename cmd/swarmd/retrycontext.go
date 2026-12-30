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
	eventPRRepair      = "pr.repair"

	// maxFailureChars bounds the verify output carried into a prompt (tail is kept).
	maxFailureChars = 4000
	// maxRepairRuns bounds automatic repair runs per issue before asking the operator.
	maxRepairRuns = 2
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
		if ev, err := st.LatestIssueEvent(ctx, project, eventVerifyFailed, iss.Number); err == nil && ev != nil {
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

// repairAllowed reports whether another automatic repair run may start for the
// issue's PR; once the limit is reached the operator is asked instead.
func repairAllowed(ctx context.Context, st *store.Store, project string, issue int) (bool, error) {
	n, err := st.CountIssueEvents(ctx, project, eventPRRepair, issue)
	if err != nil {
		return false, err
	}
	return n < maxRepairRuns, nil
}

// repairContext describes a red-CI or conflicting PR for the repair prompt.
func repairContext(pr store.PullRequest, ciSummary string) string {
	var b strings.Builder
	if pr.Mergeable == "CONFLICTING" {
		fmt.Fprintf(&b, "PR #%d conflicts with %s: rebase onto it and resolve the conflicts.\n", pr.Number, pr.BaseBranch)
	}
	if pr.CIState == "RED" {
		fmt.Fprintf(&b, "CI is red on PR #%d (head %s).\n", pr.Number, pr.HeadSHA)
		if strings.TrimSpace(ciSummary) != "" {
			fmt.Fprintf(&b, "Failure output:\n```\n%s\n```\n", trimTail(ciSummary, maxFailureChars))
		}
	}
	return b.String()
}

// RepairPR queues one bounded repair run for a PR with red CI or a merge
// conflict. It returns false (caller should ask the operator) when the PR needs
// no repair or the per-issue repair limit is reached.
func (d *Dispatcher) RepairPR(ctx context.Context, project string, pr store.PullRequest, ciSummary string) (bool, string) {
	if pr.CIState != "RED" && pr.Mergeable != "CONFLICTING" {
		return false, "no_repair_needed"
	}
	ok, err := repairAllowed(ctx, d.Store, project, pr.IssueNumber)
	if err != nil {
		return false, "repair_count_error"
	}
	if !ok {
		return false, "repair_limit_reached"
	}
	iss, err := d.Store.GetIssue(ctx, project, pr.IssueNumber)
	if err != nil {
		return false, "issue_not_found"
	}
	payload, _ := json.Marshal(map[string]any{"issue": pr.IssueNumber, "pr": pr.Number, "head": pr.HeadSHA, "context": repairContext(pr, ciSummary)})
	_ = d.Store.AppendEvent(ctx, project, eventPRRepair, string(payload))
	note, _ := json.Marshal(map[string]any{"issue": pr.IssueNumber, "note": repairContext(pr, ciSummary), "actor": "swarmd-repair"})
	_ = d.Store.AppendEvent(ctx, project, eventIssueRequeued, string(note))
	iss.State = "eligible"
	iss.RetryCount++
	if err := d.Store.UpsertIssue(ctx, *iss); err != nil {
		return false, "requeue_error"
	}
	return true, ""
}
