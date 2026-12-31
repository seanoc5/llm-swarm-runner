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
	eventPRRepair      = "pr.repair"

	// eventRepairStopped and eventPushRefused record a repair run swarmd stopped on purpose (issue #1321).
	eventRepairStopped = "pr.repair_stopped"
	eventPushRefused   = "pr.push_refused"

	// maxFailureChars bounds the verify output carried into a prompt (tail is kept).
	maxFailureChars = 4000
	// maxRepairRuns bounds automatic repair runs per issue before asking the operator.
	maxRepairRuns = 2
	// repairActor is the actor recorded on the requeue note a repair writes.
	repairActor = "swarmd-repair"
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
			Note  string `json:"note"`
			Actor string `json:"actor"`
		}
		if json.Unmarshal([]byte(ev.PayloadJSON), &p) == nil && strings.TrimSpace(p.Note) != "" {
			who := "Operator requeue note"
			if p.Actor == repairActor {
				who = "Automatic PR repair request"
			}
			fmt.Fprintf(&b, "\n%s (%s): %s\n", who, ev.TS, strings.TrimSpace(p.Note))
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

// repairContext describes a red-CI or conflicting PR for the repair prompt.
func repairContext(pr store.PullRequest, ciSummary string) string {
	var b strings.Builder
	if pr.Mergeable == "CONFLICTING" {
		fmt.Fprintf(&b, "PR #%d conflicts with %s: run `git fetch origin %s` first, then merge origin/%s into your branch (git merge, never rebase, never force-push; this overrides any instruction to rebase) and resolve the conflicts, then push normally.\n", pr.Number, pr.BaseBranch, pr.BaseBranch, pr.BaseBranch)
	}
	if pr.CIState == "RED" {
		fmt.Fprintf(&b, "CI is red on PR #%d (head %s). If you merge origin/%s, run `git fetch origin %s` first so you merge the current base.\n", pr.Number, pr.HeadSHA, pr.BaseBranch, pr.BaseBranch)
		if strings.TrimSpace(ciSummary) != "" {
			fmt.Fprintf(&b, "Failure output:\n```\n%s\n```\n", trimTail(ciSummary, maxFailureChars))
		}
	}
	return b.String()
}

// PRRepairer is what syncProject asks, before stepping a PR, whether a red or
// conflicting PR should be handed back to a worker (issue #1321).
type PRRepairer interface {
	// RepairPR returns handled=true when the PR is being repaired (a run was just
	// queued, or one is already queued or running), so the caller must not open an
	// operator decision. handled=false means no repair: none needed, not a swarmd-run
	// PR, limit reached, or the repaired head is still red. ciSummary is called only
	// when a run is actually queued.
	RepairPR(ctx context.Context, project string, pr store.PullRequest, ciSummary func() string) (handled bool, reason string)
}

type repairEvent struct {
	PR   int    `json:"pr"`
	Head string `json:"head"`
}

// RepairPR queues one bounded repair run for a swarmd-run PR with red CI or a
// merge conflict. Both bounds are read from stored events, so a restart changes
// nothing: at most maxRepairRuns per issue, and one per head commit.
func (d *Dispatcher) RepairPR(ctx context.Context, project string, pr store.PullRequest, ciSummary func() string) (bool, string) {
	if pr.CIState != "RED" && pr.Mergeable != "CONFLICTING" {
		return false, "no_repair_needed"
	}
	// Drafts are work in progress, holds are the operator's, and a PR already waiting
	// on a person (or finished) is not repaired behind their back.
	switch {
	case pr.IsDraft:
		return false, "draft"
	case pr.HoldReason != "":
		return false, "held"
	case pr.FSMState == "needs_human" || pr.FSMState == "merged" || pr.FSMState == "closed":
		return false, "pr_" + pr.FSMState
	}
	// Only PRs swarmd itself produced (a runs row names the PR); never a foreign PR (#1310).
	own, err := d.Store.HasRunForPR(ctx, project, pr.Number)
	if err != nil {
		return false, "ownership_check_error"
	}
	if !own {
		return false, "not_swarmd_run"
	}
	issueNum := pr.IssueNumber
	if issueNum == 0 {
		if issueNum, err = d.Store.IssueForPR(ctx, project, pr.Number); err != nil || issueNum == 0 {
			return false, "issue_not_found"
		}
	}
	iss, err := d.Store.GetIssue(ctx, project, issueNum)
	if err != nil {
		return false, "issue_not_found"
	}
	if iss.State == "closed" {
		return false, "issue_closed"
	}
	evs, err := d.Store.ListIssueEvents(ctx, project, eventPRRepair, issueNum)
	if err != nil {
		return false, "repair_count_error"
	}
	active := iss.State == "eligible" || iss.State == "running"
	for _, ev := range evs {
		var re repairEvent
		if json.Unmarshal([]byte(ev.PayloadJSON), &re) == nil && re.PR == pr.Number && re.Head == pr.HeadSHA {
			if active {
				return true, "repair_in_flight"
			}
			// The repair run ended and this head is still red: ask the operator.
			return false, "head_already_repaired"
		}
	}
	if len(evs) >= maxRepairRuns {
		return false, "repair_limit_reached"
	}
	if active {
		// A worker is queued or running for this issue and will push a new head.
		return true, "worker_active"
	}
	summary := ""
	if ciSummary != nil {
		summary = ciSummary()
	}
	text := repairContext(pr, summary)
	// Record the repair first: it is the bound, so a failed write must not requeue.
	payload, _ := json.Marshal(map[string]any{"issue": issueNum, "pr": pr.Number, "head": pr.HeadSHA, "context": text})
	if err := d.Store.AppendEvent(ctx, project, eventPRRepair, string(payload)); err != nil {
		return false, "repair_record_error"
	}
	// The note's event goes in before the issue becomes eligible, as for an operator requeue.
	note, _ := json.Marshal(map[string]any{"issue": issueNum, "note": text, "actor": repairActor})
	if err := d.Store.AppendEvent(ctx, project, eventIssueRequeued, string(note)); err != nil {
		return false, "repair_record_error"
	}
	iss.State = "eligible"
	iss.RetryCount++
	if err := d.Store.UpsertIssue(ctx, *iss); err != nil {
		return false, "requeue_error"
	}
	return true, "repair_queued"
}
