package fsm

import (
	"context"
	"encoding/json"
	"fmt"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
	"github.com/seanoc5/llm-swarm-runner/internal/ulid"
)

// ReviewOutcome summarizes an independent fresh-context PR review.
type ReviewOutcome struct {
	Verdict string // APPROVE | APPROVE_WITH_CAVEATS | BLOCK
	Summary string
	Model   string
}

// GateBridge abstracts Phase 1 deterministic safety scripts so the FSM can be
// thoroughly tested without live GitHub/Docker calls and seamlessly ported to
// pure Go in Phase 2a (ADR 0010 / C3).
type GateBridge interface {
	CheckMigration(ctx context.Context, repoPath string, prNumber int) error
	RunReview(ctx context.Context, repoPath string, prNumber int) (ReviewOutcome, error)
	FetchPRDiff(ctx context.Context, repoPath string, prNumber int) (string, error)
	MergePR(ctx context.Context, repoPath string, prNumber int, headSHA string, risk string) error
	ReapWorktree(ctx context.Context, repoPath string, issueNumber int) error
	DeployDev(ctx context.Context, repoPath, app, commitSHA string) error
}

// ScriptGateBridge calls the existing deterministic Bash safety scripts in Phase 1.
type ScriptGateBridge struct {
	RunnerRoot string
}

func (b *ScriptGateBridge) script(name string) string {
	return filepath.Join(b.RunnerRoot, "scripts", name)
}

func (b *ScriptGateBridge) CheckMigration(ctx context.Context, repoPath string, prNumber int) error {
	cmd := exec.CommandContext(ctx, b.script("migration-collision-check.sh"), strconv.Itoa(prNumber))
	cmd.Dir = repoPath
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("migration-collision-check failed: %w: %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}

func (b *ScriptGateBridge) RunReview(ctx context.Context, repoPath string, prNumber int) (ReviewOutcome, error) {
	cmd := exec.CommandContext(ctx, b.script("self-review-pr.sh"), strconv.Itoa(prNumber))
	cmd.Dir = repoPath
	out, err := cmd.CombinedOutput()
	text := string(out)
	if err != nil {
		return ReviewOutcome{Verdict: "BLOCK", Summary: strings.TrimSpace(text)}, err
	}
	switch {
	case strings.Contains(text, "APPROVE_WITH_CAVEATS"):
		return ReviewOutcome{Verdict: "APPROVE_WITH_CAVEATS", Summary: strings.TrimSpace(text)}, nil
	case strings.Contains(text, "BLOCK"):
		return ReviewOutcome{Verdict: "BLOCK", Summary: strings.TrimSpace(text)}, nil
	case strings.Contains(text, "APPROVE"):
		return ReviewOutcome{Verdict: "APPROVE", Summary: strings.TrimSpace(text)}, nil
	default:
		return ReviewOutcome{Verdict: "APPROVE_WITH_CAVEATS", Summary: "unrecognized review marker (fail-closed)"}, nil
	}
}

func (b *ScriptGateBridge) FetchPRDiff(ctx context.Context, repoPath string, prNumber int) (string, error) {
	cmd := exec.CommandContext(ctx, "gh", "pr", "diff", strconv.Itoa(prNumber))
	cmd.Dir = repoPath
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("gh pr diff #%d: %w", prNumber, err)
	}
	return string(out), nil
}

func (b *ScriptGateBridge) MergePR(ctx context.Context, repoPath string, prNumber int, headSHA string, risk string) error {
	// Fail closed: a merge must be bound to the commit that was approved
	// (issue #1313). swarm-merge.sh --expect-head refuses if the PR head moved.
	if strings.TrimSpace(headSHA) == "" {
		return fmt.Errorf("swarm-merge.sh PR #%d: refusing to merge without an approved head SHA", prNumber)
	}
	args := []string{strconv.Itoa(prNumber), "--expect-head", headSHA}
	switch risk {
	case "low":
		args = append(args, "--auto-low")
	case "medium":
		args = append(args, "--auto-medium")
	}
	cmd := exec.CommandContext(ctx, b.script("swarm-merge.sh"), args...)
	cmd.Dir = repoPath
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("swarm-merge.sh PR #%d (%s): %w: %s", prNumber, headSHA, err, strings.TrimSpace(string(out)))
	}
	return nil
}

func (b *ScriptGateBridge) ReapWorktree(ctx context.Context, repoPath string, issueNumber int) error {
	if issueNumber <= 0 {
		return nil
	}
	cmd := exec.CommandContext(ctx, b.script("kill-worktree.sh"), fmt.Sprintf("iss-%d", issueNumber))
	cmd.Dir = repoPath
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("kill-worktree.sh iss-%d: %w: %s", issueNumber, err, strings.TrimSpace(string(out)))
	}
	return nil
}

func (b *ScriptGateBridge) DeployDev(ctx context.Context, repoPath, app, commitSHA string) error {
	if app == "" {
		return nil
	}
	cmd := exec.CommandContext(ctx, b.script("coord-deploy.sh"), "run", "m", "--commit", commitSHA)
	cmd.Dir = repoPath
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("coord-deploy.sh m %s: %w: %s", app, err, strings.TrimSpace(string(out)))
	}
	return nil
}

// Engine drives deterministic PR state transitions backed by SQLite.
type Engine struct {
	Store      *store.Store
	Bridge     GateBridge
	Sanity     SanityChecker
	AgyEnabled bool // Phase 3 flag; false in Phases 1-2 (C4)
}

// StepPR advances one pull request by a single deterministic state transition
// and persists the updated state + transition event to SQLite.
func (e *Engine) StepPR(ctx context.Context, repoCfg *config.RepoConfig, pr store.PullRequest, resultJSON string) (store.PullRequest, error) {
	// Authoritative hold check from SQLite (ADR 0010 / C3).
	if pr.HoldReason != "" && pr.FSMState != "needs_human" && pr.FSMState != "merged" && pr.FSMState != "closed" {
		return pr, nil
	}

	prev := pr.FSMState
	var decisionReason string

	switch pr.FSMState {
	case "draft":
		if !pr.IsDraft {
			pr.FSMState = "verifying"
		}
	case "verifying":
		pr.FSMState = "ci_wait"
	case "ci_wait":
		switch pr.CIState {
		case "PENDING", "":
			return pr, nil
		case "RED":
			pr.HoldReason = "ci"
			pr.FSMState = "needs_human"
			decisionReason = "CI checks failed"
		case "GREEN", "REBASED_GREEN", "NONE":
			risk := pr.RiskEffective
			if risk == "" {
				risk = pr.RiskClaimed
			}
			switch risk {
			case "low":
				if repoCfg.Governance.Automerge.Low {
					pr.FSMState = "sanity_check"
				} else {
					pr.FSMState = "needs_human"
					decisionReason = "automerge.low disabled"
				}
			case "medium":
				pr.FSMState = "reviewing"
			case "high":
				// ADR 0010 / C4: automerge.high is forced OFF in Phases 1-2.
				if !repoCfg.EffectiveAutomergeHigh(e.AgyEnabled) {
					pr.FSMState = "needs_human"
					decisionReason = "high-risk PR requires operator approval (automerge.high disabled)"
				} else {
					pr.FSMState = "reviewing"
				}
			default:
				// Fail closed on unknown/missing risk.
				pr.FSMState = "needs_human"
				decisionReason = "missing or unknown risk_effective (fail-closed)"
			}
		}
	case "sanity_check":
		if e.Sanity == nil {
			pr.FSMState = "needs_human"
			decisionReason = "sanity checker not configured (fail-closed)"
		} else {
			diff, diffErr := e.Bridge.FetchPRDiff(ctx, repoCfg.LocalPath, pr.Number)
			if diffErr != nil {
				pr.FSMState = "needs_human"
				decisionReason = "failed to fetch diff for Gate 6 sanity check: " + diffErr.Error()
			} else {
				verdict := e.Sanity.Check(ctx, SanityInput{
					Repo:       repoCfg.Repo,
					PRNumber:   pr.Number,
					HeadSHA:    pr.HeadSHA,
					ResultJSON: resultJSON,
					Diff:       diff,
				})
				if verdict.SafeForLowAutomerge {
					pr.FSMState = "merge_gate"
				} else {
					pr.FSMState = "needs_human"
					decisionReason = "Gate 6 sanity check flagged: " + strings.Join(verdict.Concerns, "; ")
				}
			}
		}
	case "reviewing":
		out, err := e.Bridge.RunReview(ctx, repoCfg.LocalPath, pr.Number)
		if err != nil || out.Verdict == "BLOCK" {
			pr.HoldReason = "review"
			pr.FSMState = "needs_human"
			decisionReason = "independent review BLOCK: " + out.Summary
		} else if out.Verdict == "APPROVE" {
			risk := pr.RiskEffective
			if risk == "" {
				risk = pr.RiskClaimed
			}
			allowAuto := (risk == "medium" && repoCfg.Governance.Automerge.Medium) ||
				(risk == "high" && repoCfg.EffectiveAutomergeHigh(e.AgyEnabled))
			if allowAuto {
				pr.FSMState = "merge_gate"
			} else {
				pr.FSMState = "needs_human"
				decisionReason = "independent review APPROVE; operator merge approval required"
			}
		} else {
			pr.FSMState = "needs_human"
			decisionReason = "independent review caveats: " + out.Summary
		}
	case "merge_gate":
		if pr.IsDraft || pr.HoldReason != "" || pr.Mergeable != "MERGEABLE" {
			pr.FSMState = "needs_human"
			decisionReason = fmt.Sprintf("merge_gate precondition failed (draft=%v hold=%q mergeable=%q)", pr.IsDraft, pr.HoldReason, pr.Mergeable)
		} else if repoCfg.Governance.MigrationGate {
			if err := e.Bridge.CheckMigration(ctx, repoCfg.LocalPath, pr.Number); err != nil {
				pr.HoldReason = "migration"
				pr.FSMState = "needs_human"
				decisionReason = err.Error()
			}
		}
		if pr.FSMState == "merge_gate" {
			risk := pr.RiskEffective
			if risk == "" {
				risk = pr.RiskClaimed
			}
			if err := e.Bridge.MergePR(ctx, repoCfg.LocalPath, pr.Number, pr.HeadSHA, risk); err != nil {
				pr.FSMState = "needs_human"
				decisionReason = "merge failed: " + err.Error()
			} else {
				pr.FSMState = "merged"
				_ = e.Bridge.ReapWorktree(ctx, repoCfg.LocalPath, pr.IssueNumber)
				if repoCfg.Deploy.App != "" && repoCfg.Deploy.DevAuto {
					_ = e.Bridge.DeployDev(ctx, repoCfg.LocalPath, repoCfg.Deploy.App, pr.HeadSHA)
				}
			}
		}
	}

	if pr.FSMState != prev {
		if err := e.Store.UpsertPullRequest(ctx, pr); err != nil {
			return pr, err
		}
		payload, _ := json.Marshal(map[string]any{
			"pr":     pr.Number,
			"from":   prev,
			"to":     pr.FSMState,
			"sha":    pr.HeadSHA,
			"reason": decisionReason,
		})
		_ = e.Store.AppendEvent(ctx, pr.ProjectID, "pr.transition", string(payload))
		_ = e.Store.EnqueueOutbox(ctx, ulid.New(), "pr.facts_updated", string(payload))

		if pr.FSMState == "needs_human" {
			decID := ulid.New()
			facts, _ := json.Marshal(map[string]any{
				"pr":             pr.Number,
				"head_sha":       pr.HeadSHA,
				"risk_claimed":   pr.RiskClaimed,
				"risk_effective": pr.RiskEffective,
				"risk_reasons":   pr.RiskReasons,
				"ci_state":       pr.CIState,
				"hold_reason":    pr.HoldReason,
				"reason":         decisionReason,
			})
			dec := store.Decision{
				ID:        decID,
				ProjectID: pr.ProjectID,
				Kind:      "merge_approval",
				RefType:   "pr",
				RefID:     strconv.Itoa(pr.Number),
				PinnedSHA: pr.HeadSHA,
				FactsJSON: string(facts),
				Options: []store.DecisionOption{
					{Key: "merge", CommandType: "merge_pr", PinnedSHA: pr.HeadSHA},
					{Key: "hold", CommandType: "hold_pr", PinnedSHA: pr.HeadSHA},
					{Key: "requeue", CommandType: "requeue_issue", RequiresNote: true},
				},
			}
			if err := e.Store.OpenDecision(ctx, dec); err != nil {
				return pr, err
			}
			decEvt, _ := json.Marshal(dec)
			_ = e.Store.EnqueueOutbox(ctx, ulid.New(), "decision.opened", string(decEvt))
		}
	}
	return pr, nil
}
