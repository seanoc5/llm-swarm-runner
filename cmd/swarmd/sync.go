package main

import (
	"context"
	"fmt"
	"log"
	"strconv"
	"strings"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/fsm"
	"github.com/seanoc5/llm-swarm-runner/internal/ghsync"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

// SyncGitHubClient is the narrow GitHub interface used by syncProject (allows deterministic tests).
type SyncGitHubClient interface {
	FetchRepoSnapshot(ctx context.Context, owner, repo string, opts ghsync.SnapshotOptions) (*ghsync.RepoSnapshot, error)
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

const (
	// fullSyncInterval is how often a repo is read in full (all open issues) so closures are
	// noticed; ticks in between only read issues updated since the previous sync.
	fullSyncInterval = time.Hour
	// incrementalSkew widens the incremental window so clock skew or a slow previous sync
	// cannot hide an issue updated while that sync was running.
	incrementalSkew = 2 * time.Minute
)

// syncPlanner decides per repo whether the next sync is a full or an incremental read.
// A repo with no history (daemon start, newly added repo) always gets a full read. It is
// only touched from the daemon's main loop goroutine, so it needs no locking.
type syncPlanner struct {
	fullEvery time.Duration
	lastFull  map[string]time.Time
	lastStart map[string]time.Time
	forceFull map[string]bool
	// incompleteFull counts consecutive full reads that came back incomplete for a reason
	// other than the page cap (e.g. a count mismatch).
	incompleteFull map[string]int
}

// maxIncompleteFullRetries bounds how many ticks in a row retry an incomplete full read
// before the planner gives up and waits for the next hourly full read.
const maxIncompleteFullRetries = 3

func newSyncPlanner() *syncPlanner {
	return &syncPlanner{
		fullEvery: fullSyncInterval,
		lastFull:  make(map[string]time.Time),
		lastStart: make(map[string]time.Time),
		forceFull: make(map[string]bool),

		incompleteFull: make(map[string]int),
	}
}

// requestFull makes the next sync of repo a full read ("sync now").
func (p *syncPlanner) requestFull(repo string) { p.forceFull[repo] = true }

func (p *syncPlanner) options(repo string, now time.Time) ghsync.SnapshotOptions {
	lf, seen := p.lastFull[repo]
	if !seen || p.forceFull[repo] || now.Sub(lf) >= p.fullEvery {
		return ghsync.SnapshotOptions{Full: true}
	}
	return ghsync.SnapshotOptions{Since: p.lastStart[repo].Add(-incrementalSkew)}
}

// record notes a successful sync that began at start. A full read counts as done for
// scheduling when its issue list came back complete, or when it hit the page cap (a repo
// above the cap can never read complete, and re-reading it every tick would cost a full
// read per tick; closures are still never inferred from it). A read that is incomplete for
// another reason is retried on the next tick, at most maxIncompleteFullRetries times in a
// row, then waits for the next hourly full read.
func (p *syncPlanner) record(repo string, start time.Time, wasFull bool, res *syncResult) {
	p.lastStart[repo] = start
	if !wasFull || res == nil {
		return
	}
	if res.FullRead || res.Capped {
		p.markFullDone(repo, start)
		return
	}
	p.incompleteFull[repo]++
	if p.incompleteFull[repo] >= maxIncompleteFullRetries {
		log.Printf("[%s] full read incomplete %d times in a row; next retry in %s", repo, p.incompleteFull[repo], p.fullEvery)
		p.markFullDone(repo, start)
	}
}

func (p *syncPlanner) markFullDone(repo string, start time.Time) {
	p.lastFull[repo] = start
	delete(p.forceFull, repo)
	delete(p.incompleteFull, repo)
}

// syncParams carries per-tick inputs to syncProject.
type syncParams struct {
	Opts ghsync.SnapshotOptions
	// BotLogin is the GitHub App bot login whose PRs are swarmd's own (e.g. "swarm-runner[bot]").
	BotLogin string
	// Repairer, when set, is asked before each swarmd-run PR is stepped whether a red or
	// conflicting PR gets a repair run instead of an operator decision (issue #1321).
	Repairer PRRepairer
}

// syncResult is what one syncProject call learned.
type syncResult struct {
	// OpenIssues are issues known to be open: everything read this tick, plus (when the
	// read was not complete) every issue the store still believes open.
	OpenIssues map[int]bool
	// Confirmed are issues seen as open on GitHub during this very read.
	Confirmed map[int]bool
	// FullRead is true when the whole open-issue list was read (closures are authoritative).
	FullRead bool
	// Capped is true when the issue read stopped at the page cap (never complete, but the
	// full read is done as far as scheduling goes).
	Capped bool
}

func trimBotSuffix(login string) string {
	return strings.TrimSuffix(strings.ToLower(strings.TrimSpace(login)), "[bot]")
}

// isOwnPR reports whether swarmd created the PR: authored by the swarm GitHub App bot
// (GraphQL reports it without the "[bot]" suffix) or produced by a recorded worker run.
// Other bots (dependabot) and humans' PRs from the tmux swarm are foreign. A store error
// is returned, not turned into "foreign": the caller must leave the PR untouched.
func isOwnPR(ctx context.Context, st *store.Store, repo string, rpr ghsync.RemotePR, botLogin string) (bool, error) {
	if a, b := trimBotSuffix(rpr.AuthorLogin), trimBotSuffix(botLogin); a != "" && a == b {
		return true, nil
	}
	return st.HasRunForPR(ctx, repo, rpr.Number)
}

// failedChecksSummary lists the failing check runs of a commit for a repair prompt.
func failedChecksSummary(ctx context.Context, gh SyncGitHubClient, owner, repo, sha string) string {
	chk, err := gh.FetchCheckRuns(ctx, owner, repo, sha, "")
	if err != nil || chk == nil {
		return ""
	}
	var lines []string
	for _, cr := range chk.CheckRuns {
		switch cr.Conclusion {
		case "failure", "timed_out", "cancelled", "action_required":
			lines = append(lines, fmt.Sprintf("%s: %s", cr.Name, cr.Conclusion))
		}
	}
	return strings.Join(lines, "\n")
}

// syncProject fetches a single repo's GraphQL snapshot, reconciles open/closed
// issues and PRs in SQLite, gates REST CheckRuns lookups on HeadSHA/RollupState
// changes with ETag caching (#1247), expires stale PR decisions, and steps the FSM.
// Issues are only marked closed after a complete read of the open-issue list; PRs that
// swarmd did not create never reach the FSM unless the repo opts in (issue #1310).
func syncProject(
	ctx context.Context,
	st *store.Store,
	gh SyncGitHubClient,
	engine *fsm.Engine,
	rc *config.RepoConfig,
	params syncParams,
) (*syncResult, error) {
	parts := strings.SplitN(rc.Repo, "/", 2)
	if len(parts) != 2 {
		return nil, fmt.Errorf("invalid repo slug %q", rc.Repo)
	}
	owner, repo := parts[0], parts[1]

	snap, err := gh.FetchRepoSnapshot(ctx, owner, repo, params.Opts)
	if err != nil {
		return nil, err
	}
	if snap.IssuesCapped || snap.PRsCapped {
		log.Printf("[%s] WARNING: GitHub read hit the %d-page cap (issues capped=%v read %d of %d; PRs capped=%v read %d of %d); closures are not inferred from truncated lists",
			rc.Repo, ghsync.DefaultMaxPages, snap.IssuesCapped, len(snap.Issues), snap.IssuesTotal,
			snap.PRsCapped, len(snap.PullRequests), snap.PRsTotal)
	}

	confirmed := make(map[int]bool, len(snap.Issues))
	for _, iss := range snap.Issues {
		confirmed[iss.Number] = true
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

	// Issues absent from the read are closed only after a complete read of the open list.
	// Otherwise they stay as stored (and count as open for dependency checks).
	openIssueSet := make(map[int]bool, len(confirmed))
	for n := range confirmed {
		openIssueSet[n] = true
	}
	if openStored, err := st.ListOpenIssues(ctx, rc.Repo); err == nil {
		for _, si := range openStored {
			if confirmed[si.Number] {
				continue
			}
			if snap.IssuesComplete {
				_ = st.MarkIssueClosed(ctx, rc.Repo, si.Number)
			} else {
				openIssueSet[si.Number] = true
			}
		}
	}

	foreignPRSet := make(map[int]bool)
	unknownPRSet := make(map[int]bool) // ownership check failed: leave stored row and decisions alone
	openPRSet := make(map[int]bool, len(snap.PullRequests))
	for _, rpr := range snap.PullRequests {
		if !rc.Governance.AdoptForeignPRs {
			own, ownErr := isOwnPR(ctx, st, rc.Repo, rpr, params.BotLogin)
			if ownErr != nil {
				log.Printf("[%s#%d] ownership check failed, leaving PR untouched this tick: %v", rc.Repo, rpr.Number, ownErr)
				unknownPRSet[rpr.Number] = true
				continue
			}
			if !own {
				// Not swarmd's PR (e.g. from the tmux swarm): no row, no CI lookups, no decision.
				foreignPRSet[rpr.Number] = true
				continue
			}
		}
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
			HeadRef:       rpr.HeadRefName,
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
		if getErr == nil {
			prRow.IssueNumber = existing.IssueNumber
		}
		_ = st.UpsertPullRequest(ctx, prRow)
		if params.Repairer != nil {
			handled, reason := params.Repairer.RepairPR(ctx, rc.Repo, prRow, func() string {
				return failedChecksSummary(ctx, gh, owner, repo, rpr.HeadSHA)
			})
			if reason == "repair_queued" {
				log.Printf("[%s#%d] red CI or conflict: repair run queued (head %s)", rc.Repo, rpr.Number, rpr.HeadSHA)
			}
			if handled {
				// Being repaired: no operator decision until the repair budget is spent.
				continue
			}
		}
		if engine != nil {
			if _, stepErr := engine.StepPR(ctx, rc, prRow, ""); stepErr != nil {
				log.Printf("[%s#%d] FSM step error: %v", rc.Repo, rpr.Number, stepErr)
			}
		}
	}

	// Reconcile stored PRs that are no longer tracked and expire their stale open decisions:
	// merged/closed on GitHub (only after a complete PR read), or foreign PRs that an earlier
	// version of the sync had adopted.
	if openStoredPRs, err := st.ListOpenPullRequests(ctx, rc.Repo); err == nil {
		for _, spr := range openStoredPRs {
			if openPRSet[spr.Number] || unknownPRSet[spr.Number] {
				continue
			}
			reason := ""
			switch {
			case foreignPRSet[spr.Number]:
				reason = "pr_not_swarmd_owned"
			case snap.PRsComplete:
				reason = "pr_closed_on_github"
			default:
				continue
			}
			_ = st.MarkPullRequestClosed(ctx, rc.Repo, spr.Number)
			if n, err := st.ExpireDecisionsForRef(ctx, rc.Repo, "pr", strconv.Itoa(spr.Number), reason); err == nil && n > 0 {
				log.Printf("[%s#%d] PR dropped (%s); expired %d stale decision(s)", rc.Repo, spr.Number, reason, n)
			}
		}
	}

	_ = st.UpdateProjectSync(ctx, rc.Repo, "")
	_ = st.SetSyncStats(ctx, rc.Repo, store.SyncStats{
		IssuesRead:  len(snap.Issues),
		IssuesTotal: snap.IssuesTotal,
		PRsRead:     len(snap.PullRequests),
		PRsTotal:    snap.PRsTotal,
		FullRead:    snap.IssuesComplete,
		Capped:      snap.IssuesCapped || snap.PRsCapped,
	})
	return &syncResult{OpenIssues: openIssueSet, Confirmed: confirmed, FullRead: snap.IssuesComplete, Capped: snap.IssuesCapped}, nil
}
