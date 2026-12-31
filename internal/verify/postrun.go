package verify

import (
	"context"
	"encoding/json"
	"fmt"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/result"
	"github.com/seanoc5/llm-swarm-runner/internal/safegit"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
	"github.com/seanoc5/llm-swarm-runner/internal/ulid"
)

// CmdRunner executes a shell verification command in worktreePath and returns (output, error).
type CmdRunner func(ctx context.Context, worktreePath, cmdStr string) (string, error)

// RetryHook is invoked between failed verification attempts with the failure output.
type RetryHook func(ctx context.Context, attempt int, failureOutput string) error

// VerifyOutcome reports the result of running verify.cmd with bounded retries.
type VerifyOutcome struct {
	Passed   bool
	Attempts int
	Output   string
}

// RunVerifyWithRetry runs verifyCmd up to 1+maxRetries times. On failure before
// the final attempt, it calls onRetry (e.g. re-invoking the worker with the log).
func RunVerifyWithRetry(
	ctx context.Context,
	worktreePath string,
	verifyCmd string,
	timeout time.Duration,
	maxRetries int,
	runner CmdRunner,
	onRetry RetryHook,
) (VerifyOutcome, error) {
	if strings.TrimSpace(verifyCmd) == "" {
		return VerifyOutcome{Passed: true, Attempts: 0}, nil
	}
	if runner == nil {
		runner = defaultShellRunner
	}
	if maxRetries < 0 {
		maxRetries = 0
	}

	var lastOut string
	for attempt := 1; attempt <= 1+maxRetries; attempt++ {
		runCtx := ctx
		var cancel context.CancelFunc
		if timeout > 0 {
			runCtx, cancel = context.WithTimeout(ctx, timeout)
		}
		out, err := runner(runCtx, worktreePath, verifyCmd)
		if cancel != nil {
			cancel()
		}
		lastOut = out
		if err == nil {
			return VerifyOutcome{Passed: true, Attempts: attempt, Output: out}, nil
		}
		if attempt <= maxRetries && onRetry != nil {
			if retryErr := onRetry(ctx, attempt, out); retryErr != nil {
				return VerifyOutcome{Passed: false, Attempts: attempt, Output: out}, retryErr
			}
		}
	}
	return VerifyOutcome{Passed: false, Attempts: 1 + maxRetries, Output: lastOut}, nil
}

func defaultShellRunner(ctx context.Context, worktreePath, cmdStr string) (string, error) {
	cmd := exec.CommandContext(ctx, "bash", "-lc", cmdStr)
	cmd.Dir = worktreePath
	out, err := cmd.CombinedOutput()
	return string(out), err
}

// RiskEvaluation holds the authoritative deterministic risk floor result persisted to SQLite (C3).
type RiskEvaluation struct {
	EffectiveRisk result.RiskLevel
	Reasons       []string
	LinesChanged  int
	FilesChanged  []string
}

var (
	migrationPathRe = regexp.MustCompile(`(?i)(^|/)(db/migration|alembic/versions|db/migrate|migrations)/`)
	sensitivePathRe = regexp.MustCompile(`(?i)(^|/)(\.github/workflows/|auth/|security/|.*(auth|oauth|security|secret|credential|password|token)\.)`)
	buildPathRe     = regexp.MustCompile(`(?i)(^|/)(Dockerfile|docker-compose|build\.gradle|pom\.xml|pyproject\.toml|package\.json|go\.mod)$`)
)

// EvaluateRiskFloor deterministically computes authoritative risk_effective from
// the actual git diff of headSHA against the pinned base commit (never trusting
// worker prose alone, ADR 0010 / C3). It reads committed objects only, through the
// scratch repository (#1332).
func EvaluateRiskFloor(
	ctx context.Context,
	sc *safegit.Scratch,
	headSHA string,
	claimed result.RiskLevel,
	maxLowLines int,
	extraProtected []string,
) (*RiskEvaluation, error) {
	if maxLowLines <= 0 {
		maxLowLines = 300
	}
	if claimed == "" {
		claimed = result.RiskLow
	}

	out, err := sc.Numstat(ctx, headSHA)
	if err != nil {
		return nil, fmt.Errorf("verify: git diff-tree --numstat: %w", err)
	}

	eval := &RiskEvaluation{EffectiveRisk: claimed}
	bump := func(target result.RiskLevel, reason string) {
		eval.Reasons = append(eval.Reasons, reason)
		if riskRank(target) > riskRank(eval.EffectiveRisk) {
			eval.EffectiveRisk = target
		}
	}

	for _, c := range parseNumstatZ(string(out)) {
		eval.LinesChanged += c.lines
		eval.FilesChanged = append(eval.FilesChanged, c.path)

		// A rename counts under both names, so moving a file out of a protected
		// path is still flagged.
		for _, p := range c.names() {
			if migrationPathRe.MatchString(p) {
				bump(result.RiskHigh, "migration:"+p)
			}
			if sensitivePathRe.MatchString(p) {
				bump(result.RiskHigh, "sensitive:"+p)
			}
			if buildPathRe.MatchString(p) {
				bump(result.RiskMedium, "build_config:"+p)
			}
			for _, pat := range extraProtected {
				if config.MatchProtectedPath(pat, p) {
					bump(result.RiskHigh, "protected_path:"+p+" (matches "+pat+")")
					break
				}
			}
		}
	}
	if eval.LinesChanged > maxLowLines {
		bump(result.RiskMedium, fmt.Sprintf("lines_changed:%d>%d", eval.LinesChanged, maxLowLines))
	}
	return eval, nil
}

type numstatEntry struct {
	lines   int
	path    string // new path
	oldPath string // set only for renames/copies
}

func (e numstatEntry) names() []string {
	if e.oldPath != "" {
		return []string{e.oldPath, e.path}
	}
	return []string{e.path}
}

// parseNumstatZ parses `git diff --numstat -z -M`: "add\tdel\tpath\0" for plain
// changes and "add\tdel\t\0old\0new\0" for renames. Binary files report "-".
func parseNumstatZ(out string) []numstatEntry {
	var entries []numstatEntry
	fields := strings.Split(out, "\x00")
	for i := 0; i < len(fields); i++ {
		f := strings.TrimLeft(fields[i], "\n")
		if f == "" {
			continue
		}
		parts := strings.SplitN(f, "\t", 3)
		if len(parts) < 3 {
			continue
		}
		add, _ := strconv.Atoi(parts[0])
		del, _ := strconv.Atoi(parts[1])
		e := numstatEntry{lines: add + del, path: parts[2]}
		if parts[2] == "" { // rename: next two fields are old and new
			if i+2 >= len(fields) {
				break
			}
			e.oldPath, e.path = fields[i+1], fields[i+2]
			i += 2
		}
		entries = append(entries, e)
	}
	return entries
}

func riskRank(r result.RiskLevel) int {
	switch r {
	case result.RiskLow:
		return 1
	case result.RiskMedium:
		return 2
	case result.RiskHigh:
		return 3
	default:
		return 3 // fail closed on unknown risk
	}
}

// IssueCreator is the minimal interface needed to file follow-up GitHub issues.
type IssueCreator interface {
	CreateIssue(ctx context.Context, owner, repo, title, body string, labels []string) (int, error)
}

// ProcessFollowups files `kind: "do"` follow-ups as GitHub issues (respecting
// cap) and opens SQLite Decisions for `kind: "decide"` follow-ups.
func ProcessFollowups(
	ctx context.Context,
	st *store.Store,
	gh IssueCreator,
	projectID, owner, repo string,
	prNumber int,
	headSHA string,
	followups []result.Followup,
	capCount int,
) (filedIssues []int, openedDecisions []string, err error) {
	if capCount <= 0 {
		capCount = 10
	}
	for _, f := range followups {
		switch f.Kind {
		case "do":
			if len(filedIssues) >= capCount || gh == nil {
				continue
			}
			body := fmt.Sprintf("Follow-up from PR #%d (`%s`).\n\n- **Target:** %s\n- **Impact:** %s\n\n— filed by swarmd",
				prNumber, headSHA, f.Target, f.Impact)
			labels := []string{"swarm-followup", fmt.Sprintf("from-pr-%d", prNumber)}
			num, createErr := gh.CreateIssue(ctx, owner, repo, f.Title, body, labels)
			if createErr != nil {
				return filedIssues, openedDecisions, createErr
			}
			filedIssues = append(filedIssues, num)
		case "decide":
			if st == nil {
				continue
			}
			id := ulid.New()
			facts, _ := json.Marshal(f)
			opts := make([]store.DecisionOption, 0, len(f.Options))
			for _, o := range f.Options {
				opts = append(opts, store.DecisionOption{Key: o, CommandType: "resolve_followup"})
			}
			dec := store.Decision{
				ID:        id,
				ProjectID: projectID,
				Kind:      "review_caveat",
				RefType:   "pr",
				RefID:     strconv.Itoa(prNumber),
				PinnedSHA: headSHA,
				FactsJSON: string(facts),
				Options:   opts,
			}
			if openErr := st.OpenDecision(ctx, dec); openErr != nil {
				return filedIssues, openedDecisions, openErr
			}
			openedDecisions = append(openedDecisions, id)
		}
	}
	return filedIssues, openedDecisions, nil
}
