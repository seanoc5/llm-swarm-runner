package main

import (
	"context"
	"fmt"
	"log"
	"strconv"
	"strings"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/fsm"
	"github.com/seanoc5/llm-swarm-runner/internal/ghsync"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

// SyncGitHubClient is the narrow GitHub interface used by syncProject (allows deterministic tests).
type SyncGitHubClient interface {
	FetchRepoSnapshot(ctx context.Context, owner, repo string) (*ghsync.RepoSnapshot, error)
	FetchCheckRuns(ctx context.Context, owner, repo, sha, etag string) (*ghsync.CheckRunsResult, error)
}

func isTerminalCIState(ciState string) bool {
	switch strings.ToUpper(strings.TrimSpace(ciState)) {
	case "GREEN", "REBASED_GREEN", "RED", "NONE":
		return true
	default:
		return false
	}
}

// syncProject fetches a single repo's GraphQL snapshot, reconciles open/closed
// issues and PRs in SQLite, gates REST CheckRuns lookups on HeadSHA/RollupState
// changes with ETag caching (#1247), expires stale PR decisions, and steps the FSM.
// Returns the set of currently open issue numbers on GitHub.
func syncProject(
	ctx context.Context,
	st *store.Store,
	gh SyncGitHubClient,
	engine *fsm.Engine,
	rc *config.RepoConfig,
) (map[int]bool, error) {
	parts := strings.SplitN(rc.Repo, "/", 2)
	if len(parts) != 2 {
		return nil, fmt.Errorf("invalid repo slug %q", rc.Repo)
	}
	owner, repo := parts[0], parts[1]

	snap, err := gh.FetchRepoSnapshot(ctx, owner, repo)
	if err != nil {
		return nil, err
	}

	openIssueSet := make(map[int]bool, len(snap.Issues))
	for _, iss := range snap.Issues {
		openIssueSet[iss.Number] = true
		existing, err := st.GetIssue(ctx, rc.Repo, iss.Number)
		state := "eligible"
		worktree, branch, container := "", "", ""
		retries := 0
		if err == nil {
			state = existing.State
			if state == "closed" {
				// Reopened on GitHub.
				state = "eligible"
			}
			worktree = existing.WorktreePath
			branch = existing.BranchName
			container = existing.ContainerID
			retries = existing.RetryCount
		}
		_ = st.UpsertIssue(ctx, store.Issue{
			ProjectID:    rc.Repo,
			Number:       iss.Number,
			State:        state,
			Title:        iss.Title,
			Labels:       iss.Labels,
			WorktreePath: worktree,
			BranchName:   branch,
			ContainerID:  container,
			RetryCount:   retries,
		})
	}

	// Only mark missing issues closed when snapshot was not truncated at SnapshotIssueLimit.
	if len(snap.Issues) < ghsync.SnapshotIssueLimit {
		if openStored, err := st.ListOpenIssues(ctx, rc.Repo); err == nil {
			for _, si := range openStored {
				if !openIssueSet[si.Number] {
					_ = st.MarkIssueClosed(ctx, rc.Repo, si.Number)
				}
			}
		}
	}

	openPRSet := make(map[int]bool, len(snap.PullRequests))
	for _, rpr := range snap.PullRequests {
		openPRSet[rpr.Number] = true
		existing, getErr := st.GetPullRequest(ctx, rc.Repo, rpr.Number)

		fsmState := "ci_wait"
		holdReason := ""
		riskClaimed := ""
		riskEffective := ""
		var riskReasons []string
		ciState := "PENDING"
		etag := ""
		needCheckRuns := true

		if getErr == nil {
			fsmState = existing.FSMState
			if fsmState == "closed" || fsmState == "merged" {
				fsmState = "ci_wait"
			}
			holdReason = existing.HoldReason
			riskClaimed = existing.RiskClaimed
			riskEffective = existing.RiskEffective
			riskReasons = existing.RiskReasons

			if existing.HeadSHA == rpr.HeadSHA {
				// Same commit: preserve cached CI state and ETag; skip REST completely
				// when GraphQL rollup is unchanged and CI state is already terminal.
				if existing.CIState != "" {
					ciState = existing.CIState
				}
				etag = existing.CheckRunsETag
				if existing.RollupState == rpr.RollupState && isTerminalCIState(existing.CIState) {
					needCheckRuns = false
				}
			} else if existing.HeadSHA != "" {
				// New commit pushed to PR: invalidate old ETag, expire old SHA-pinned decisions, re-run CI wait.
				_, _ = st.ExpireDecisionsNotMatchingSHA(ctx, rc.Repo, "pr", strconv.Itoa(rpr.Number), rpr.HeadSHA)
				fsmState = "ci_wait"
			}
		}

		if needCheckRuns {
			if chk, chkErr := gh.FetchCheckRuns(ctx, owner, repo, rpr.HeadSHA, etag); chkErr == nil {
				if chk.NotModified {
					// HTTP 304: keep existing ciState and etag untouched.
					if chk.ETag != "" {
						etag = chk.ETag
					}
				} else {
					ciState = chk.CIState
					etag = chk.ETag
				}
			}
		}

		if rpr.IsDraft {
			fsmState = "draft"
		}
		prRow := store.PullRequest{
			ProjectID:     rc.Repo,
			Number:        rpr.Number,
			HeadSHA:       rpr.HeadSHA,
			BaseBranch:    rpr.BaseBranch,
			IsDraft:       rpr.IsDraft,
			Mergeable:     rpr.Mergeable,
			CIState:       ciState,
			CheckRunsETag: etag,
			RollupState:   rpr.RollupState,
			RiskClaimed:   riskClaimed,
			RiskEffective: riskEffective,
			RiskReasons:   riskReasons,
			HoldReason:    holdReason,
			FSMState:      fsmState,
		}
		_ = st.UpsertPullRequest(ctx, prRow)
		if engine != nil {
			if _, stepErr := engine.StepPR(ctx, rc, prRow, ""); stepErr != nil {
				log.Printf("[%s#%d] FSM step error: %v", rc.Repo, rpr.Number, stepErr)
			}
		}
	}

	// Reconcile PRs that were merged/closed on GitHub and expire their stale open decisions.
	if len(snap.PullRequests) < ghsync.SnapshotPRLimit {
		if openStoredPRs, err := st.ListOpenPullRequests(ctx, rc.Repo); err == nil {
			for _, spr := range openStoredPRs {
				if !openPRSet[spr.Number] {
					_ = st.MarkPullRequestClosed(ctx, rc.Repo, spr.Number)
					if n, err := st.ExpireDecisionsForRef(ctx, rc.Repo, "pr", strconv.Itoa(spr.Number), "pr_closed_on_github"); err == nil && n > 0 {
						log.Printf("[%s#%d] PR closed on GitHub; expired %d stale decision(s)", rc.Repo, spr.Number, n)
					}
				}
			}
		}
	}

	_ = st.UpdateProjectSync(ctx, rc.Repo, "")
	return openIssueSet, nil
}
