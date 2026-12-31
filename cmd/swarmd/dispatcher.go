package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/control"
	"github.com/seanoc5/llm-swarm-runner/internal/driver"
	"github.com/seanoc5/llm-swarm-runner/internal/fsm"
	"github.com/seanoc5/llm-swarm-runner/internal/ghapp"
	"github.com/seanoc5/llm-swarm-runner/internal/result"
	"github.com/seanoc5/llm-swarm-runner/internal/sandbox"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
	"github.com/seanoc5/llm-swarm-runner/internal/ulid"
	"github.com/seanoc5/llm-swarm-runner/internal/verify"
)

// IssueGitHubOps is the narrow GitHub interface needed by Dispatcher and CommandExecutor.
type IssueGitHubOps interface {
	CreateIssue(ctx context.Context, owner, repo, title, body string, labels []string) (int, error)
	AddLabels(ctx context.Context, owner, repo string, number int, labels []string) error
	CreatePullRequest(ctx context.Context, owner, repo, title, head, base, body string) (int, string, error)
	PostIssueComment(ctx context.Context, owner, repo string, number int, body string) error
}

// Dispatcher schedules and runs headless worker goroutines under weighted host caps.
type Dispatcher struct {
	Store              *store.Store
	Scheduler          *fsm.Scheduler
	Driver             driver.Driver
	Tokens             ghapp.TokenProvider
	GitHub             IssueGitHubOps
	WorktreeRoot       string
	LogDir             string
	PromptTemplate     string
	BotLogin           string
	AuthMode           string           // hybrid (default) | api | oauth
	APIKey             string           // ANTHROPIC_API_KEY value (if configured)
	MaxOAuthConcurrent int              // max concurrent manual OAuth runs in hybrid mode (default 2)
	VerifyRunner       verify.CmdRunner // optional override for tests
	SkipPush           bool             // test-only flag to skip remote git push
	// Push overrides how a branch reaches GitHub (tests); nil runs git push. Never force.
	Push func(ctx context.Context, wtPath, repo, branch, tok string) error
	// Fetch overrides how the base branch is refreshed before a run (tests); nil runs git fetch.
	Fetch func(ctx context.Context, wtPath, repo, base, tok string) error
	Now                func() time.Time
	// ConfirmOpen, when set, is asked right before a worker starts whether the issue is
	// still open on GitHub (incremental syncs cannot see closures). An error or false
	// aborts the launch (issue #1310). Manual runs ask it before admission so the caller
	// hears the refusal; background launches ask it once per real launch, in the worker.
	ConfirmOpen func(ctx context.Context, rc *config.RepoConfig, iss store.Issue) (bool, error)

	mu           sync.Mutex
	activeWeight float64
	activeOAuth  int
	// activeUnattendedOAuth counts unattended subscription runs per repo (queue.max_unattended_oauth cap).
	activeUnattendedOAuth map[string]int
	activeByRepo          map[string]int
	runningKeys           map[string]bool
	lastSpawnAt           time.Time
	wg                    sync.WaitGroup

	// confirmSkipUntil holds background launches whose ConfirmOpen errored; they are
	// skipped until the stored time so one bad issue cannot hog the spawn stagger slot.
	confirmSkipUntil map[string]time.Time
}

// confirmErrorSkip is how long a background launch is skipped after ConfirmOpen errors.
const confirmErrorSkip = 15 * time.Minute

func NewDispatcher(
	st *store.Store,
	sched *fsm.Scheduler,
	drv driver.Driver,
	tokens ghapp.TokenProvider,
	gh IssueGitHubOps,
	worktreeRoot, logDir, promptTemplate string,
) *Dispatcher {
	return &Dispatcher{
		Store:                 st,
		Scheduler:             sched,
		Driver:                drv,
		Tokens:                tokens,
		GitHub:                gh,
		WorktreeRoot:          worktreeRoot,
		LogDir:                logDir,
		PromptTemplate:        promptTemplate,
		AuthMode:              "hybrid",
		MaxOAuthConcurrent:    2,
		Now:                   func() time.Time { return time.Now() },
		activeByRepo:          make(map[string]int),
		activeUnattendedOAuth: make(map[string]int),
		runningKeys:           make(map[string]bool),
		confirmSkipUntil:      make(map[string]time.Time),
	}
}

// Wait blocks until all in-flight worker goroutines finish (used in shutdown and tests).
func (d *Dispatcher) Wait() { d.wg.Wait() }

// ActiveWeight returns the current weighted sum of active workers.
func (d *Dispatcher) ActiveWeight() float64 {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.activeWeight
}

// IsIssueEligible checks queue stop_labels, owner_labels, and night-window rules.
func IsIssueEligible(now time.Time, cfg *config.RepoConfig, iss store.Issue) (bool, string) {
	labelSet := make(map[string]bool, len(iss.Labels))
	for _, l := range iss.Labels {
		labelSet[strings.ToLower(l)] = true
	}
	for _, stop := range cfg.Queue.StopLabels {
		if labelSet[strings.ToLower(stop)] {
			return false, "stop_label:" + stop
		}
	}
	if cfg.Queue.NightWindow != "" && inWindow(now, cfg.Queue.NightWindow) {
		if len(cfg.Queue.NightEligibleLabels) > 0 {
			for _, nl := range cfg.Queue.NightEligibleLabels {
				if labelSet[strings.ToLower(nl)] {
					return true, ""
				}
			}
			return false, "not_night_eligible"
		}
	}
	if len(cfg.Queue.OwnerLabels) > 0 {
		for _, ol := range cfg.Queue.OwnerLabels {
			if labelSet[strings.ToLower(ol)] {
				return true, ""
			}
		}
		for _, nl := range cfg.Queue.NightEligibleLabels {
			if labelSet[strings.ToLower(nl)] {
				return true, ""
			}
		}
		return false, "no_owner_or_eligible_label"
	}
	return true, ""
}

// TryDispatch admits and launches one unattended background worker goroutine if eligible and within host caps.
// Returns (true, "") when launched, or (false, reason) when skipped/deferred.
func (d *Dispatcher) TryDispatch(
	ctx context.Context,
	rc *config.RepoConfig,
	iss store.Issue,
	paused bool,
	closedIssues map[int]bool,
) (bool, string) {
	return d.dispatch(ctx, rc, iss, paused, closedIssues, false)
}

// DispatchManual admits and launches a single human-initiated worker (`swarm run` or local UI Run button).
// It bypasses owner_labels / night_window filters and uses OAuth in hybrid mode up to MaxOAuthConcurrent.
func (d *Dispatcher) DispatchManual(
	ctx context.Context,
	rc *config.RepoConfig,
	iss store.Issue,
	paused bool,
	closedIssues map[int]bool,
) (bool, string) {
	return d.dispatch(ctx, rc, iss, paused, closedIssues, true)
}

func (d *Dispatcher) resolveAuthLocked(rc *config.RepoConfig, manual bool) (apiKey string, usesOAuth bool, ok bool, reason string) {
	mode := d.AuthMode
	if mode == "" {
		mode = "hybrid"
	}
	maxOAuth := d.MaxOAuthConcurrent
	if maxOAuth <= 0 {
		maxOAuth = 2
	}
	switch mode {
	case "oauth":
		return "", true, true, ""
	case "api":
		if d.APIKey == "" {
			return "", false, false, "auth_mode_api_missing_key"
		}
		return d.APIKey, false, true, ""
	case "hybrid":
		if manual {
			if d.activeOAuth < maxOAuth {
				return "", true, true, ""
			}
			if d.APIKey != "" {
				return d.APIKey, false, true, ""
			}
			return "", false, false, fmt.Sprintf("oauth_concurrency_cap:%d (set ANTHROPIC_API_KEY for more)", maxOAuth)
		}
		// Unattended background dispatch prefers the PAYG API key in hybrid mode.
		if d.APIKey != "" {
			return d.APIKey, false, true, ""
		}
		// No API key: only repos the operator opted in (queue.unattended_oauth) may use the
		// subscription sign-in, under a per-repo cap that also counts against the host cap.
		if rc == nil || !rc.Queue.UnattendedOAuth {
			return "", false, false, "unattended_off_no_api_key (set ANTHROPIC_API_KEY, or queue.unattended_oauth: true for this repo; `swarm run` still works)"
		}
		if n := rc.Queue.EffectiveMaxUnattendedOAuth(); d.activeUnattendedOAuth[rc.Repo] >= n {
			return "", false, false, fmt.Sprintf("unattended_oauth_repo_cap:%d", n)
		}
		if d.activeOAuth >= maxOAuth {
			return "", false, false, fmt.Sprintf("oauth_concurrency_cap:%d", maxOAuth)
		}
		return "", true, true, ""
	default:
		return "", false, false, "invalid_auth_mode:" + mode
	}
}

func (d *Dispatcher) dispatch(
	ctx context.Context,
	rc *config.RepoConfig,
	iss store.Issue,
	paused bool,
	closedIssues map[int]bool,
	manual bool,
) (bool, string) {
	now := d.Now()
	if !manual {
		if ok, reason := IsIssueEligible(now, rc, iss); !ok {
			return false, reason
		}
	}

	key := fmt.Sprintf("%s#%d", rc.Repo, iss.Number)

	// A manual run must tell the caller when the issue is closed or unconfirmable, so ask
	// before admission (outside d.mu; it is a network call) and not again in the worker.
	confirmed := false
	if manual && d.ConfirmOpen != nil {
		open, err := d.ConfirmOpen(ctx, rc, iss)
		if err != nil {
			return false, fmt.Sprintf("cannot_confirm_issue_open: %v", err)
		}
		if !open {
			return false, "issue_closed_on_github"
		}
		confirmed = true
	}

	d.mu.Lock()
	if d.runningKeys[key] {
		d.mu.Unlock()
		return false, "already_running"
	}
	if !manual {
		if until, found := d.confirmSkipUntil[key]; found {
			if now.Before(until) {
				d.mu.Unlock()
				return false, "confirm_open_failed_recently"
			}
			delete(d.confirmSkipUntil, key)
		}
	}
	apiKey, usesOAuth, authOK, authReason := d.resolveAuthLocked(rc, manual)
	if !authOK {
		d.mu.Unlock()
		return false, authReason
	}
	activeCopy := make(map[string]int, len(d.activeByRepo))
	for k, v := range d.activeByRepo {
		activeCopy[k] = v
	}
	state := fsm.AdmissionState{
		ActiveWeight:     d.activeWeight,
		ActivePerProject: activeCopy,
		LastSpawnAt:      d.lastSpawnAt,
		ClosedIssues:     closedIssues,
	}
	ok, reason := d.Scheduler.CanAdmit(now, fsm.SpawnCandidate{
		ProjectID:      rc.Repo,
		IssueNumber:    iss.Number,
		ResourceWeight: rc.ResourceWeight,
		MaxWorkers:     rc.MaxWorkers,
		DependsOn:      iss.DependsOn,
		Paused:         paused,
		Manual:         manual,
	}, state)
	if !ok {
		d.mu.Unlock()
		return false, reason
	}

	d.runningKeys[key] = true
	d.activeWeight += rc.ResourceWeight
	if usesOAuth {
		d.activeOAuth++
		if !manual {
			d.activeUnattendedOAuth[rc.Repo]++
		}
	}
	d.activeByRepo[rc.Repo]++
	d.lastSpawnAt = now
	d.wg.Add(1)
	d.mu.Unlock()

	go d.runWorker(ctx, rc, iss, key, apiKey, usesOAuth, usesOAuth && !manual, confirmed)
	return true, ""
}

func (d *Dispatcher) release(rc *config.RepoConfig, key string, usesOAuth, unattendedOAuth bool) {
	d.mu.Lock()
	delete(d.runningKeys, key)
	d.activeWeight -= rc.ResourceWeight
	if d.activeWeight < 0 {
		d.activeWeight = 0
	}
	if usesOAuth && d.activeOAuth > 0 {
		d.activeOAuth--
	}
	if unattendedOAuth && d.activeUnattendedOAuth[rc.Repo] > 0 {
		d.activeUnattendedOAuth[rc.Repo]--
	}
	if d.activeByRepo[rc.Repo] > 0 {
		d.activeByRepo[rc.Repo]--
	}
	d.mu.Unlock()
	d.wg.Done()
}

func (d *Dispatcher) runWorker(ctx context.Context, rc *config.RepoConfig, iss store.Issue, key string, apiKey string, usesOAuth, unattendedOAuth, confirmed bool) {
	defer d.release(rc, key, usesOAuth, unattendedOAuth)

	if d.ConfirmOpen != nil && !confirmed {
		open, err := d.ConfirmOpen(ctx, rc, iss)
		if err != nil {
			log.Printf("[%s] worker not started: cannot confirm issue is open (skipping for %s): %v", key, confirmErrorSkip, err)
			d.mu.Lock()
			if d.confirmSkipUntil == nil {
				d.confirmSkipUntil = make(map[string]time.Time)
			}
			d.confirmSkipUntil[key] = d.Now().Add(confirmErrorSkip)
			d.mu.Unlock()
			return
		}
		if !open {
			log.Printf("[%s] worker not started: issue is closed on GitHub", key)
			return
		}
	}

	runID := ulid.New()
	repoShort := rc.Repo
	if parts := strings.Split(rc.Repo, "/"); len(parts) == 2 {
		repoShort = parts[1]
	}
	branch := fmt.Sprintf("fix/issue-%d-%s", iss.Number, strings.ToLower(runID[len(runID)-6:]))
	wtPath := filepath.Join(d.WorktreeRoot, repoShort, fmt.Sprintf("wt-issue-%d", iss.Number))
	logPath := filepath.Join(d.LogDir, runID+".ndjson")
	containerName := fmt.Sprintf("swarm-%s-%d", repoShort, iss.Number)

	// Prepare clean worktree if not already present; if an existing worktree is present, use its branch.
	if _, err := os.Stat(wtPath); os.IsNotExist(err) {
		if err := sandbox.CreateWorktree(ctx, rc.LocalPath, wtPath, branch, rc.DefaultBranch); err != nil {
			log.Printf("[%s] worktree error: %v", key, err)
			return
		}
	} else if cur, err := exec.CommandContext(ctx, "git", "-C", wtPath, "branch", "--show-current").Output(); err == nil {
		if b := strings.TrimSpace(string(cur)); b != "" {
			branch = b
		}
	}
	commonDir, gitDir, _ := sandbox.ResolveGitDirs(ctx, wtPath)

	var tok string
	if d.Tokens != nil {
		var err error
		tok, err = d.Tokens.TokenForRepo(ctx, rc.Repo)
		if err != nil {
			log.Printf("[%s] token mint error: %v", key, err)
			return
		}
	}

	// Refresh origin/<base> so every post-run check compares against the real base, not a
	// local branch swarmd never fetches (issue #1321). A repair run (an open swarmd PR
	// exists) merges origin/<base> into the branch, so a stale base would make upstream
	// changes look like the worker's own: stop it rather than guess.
	repairPR := d.ownOpenPR(ctx, rc.Repo, iss.Number)
	baseRef, baseErr := d.prepareBase(ctx, wtPath, rc.Repo, rc.DefaultBranch, tok)
	if baseErr != nil {
		if repairPR > 0 {
			reason := fmt.Sprintf("cannot fetch origin/%s before repairing PR #%d: %v", rc.DefaultBranch, repairPR, baseErr)
			log.Printf("[%s] repair stopped: %s", key, reason)
			payload, _ := json.Marshal(map[string]any{"issue": iss.Number, "pr": repairPR, "reason": reason})
			_ = d.Store.AppendEvent(ctx, rc.Repo, eventRepairStopped, string(payload))
			iss.State = "blocked"
			_ = d.Store.UpsertIssue(ctx, iss)
			return
		}
		log.Printf("[%s] base fetch failed, comparing against local %s: %v", key, rc.DefaultBranch, baseErr)
	}

	iss.State = "running"
	iss.WorktreePath = wtPath
	iss.BranchName = branch
	iss.ContainerID = containerName
	_ = d.Store.UpsertIssue(ctx, iss)

	runRow := store.Run{
		ID:            runID,
		ProjectID:     rc.Repo,
		IssueNumber:   iss.Number,
		Kind:          "worker",
		Driver:        d.Driver.Name(),
		Model:         rc.Model,
		Status:        "running",
		StreamLogPath: logPath,
	}
	_ = d.Store.InsertRun(ctx, runRow)

	// Prepare host Claude runtime mounts matching llm-swarm-runner:latest (/home/sandbox).
	homeDir, _ := os.UserHomeDir()
	claudeDir := filepath.Join(homeDir, ".claude")
	claudeHooksDir := ""
	if st, err := os.Stat(filepath.Join(claudeDir, "hooks")); err == nil && st.IsDir() {
		claudeHooksDir = filepath.Join(claudeDir, "hooks")
	}
	npmGlobalDir := ""
	if st, err := os.Stat(filepath.Join(homeDir, ".npm-global")); err == nil && st.IsDir() {
		npmGlobalDir = filepath.Join(homeDir, ".npm-global")
	}
	claudeStateFile := seedClaudeStateFile(homeDir, containerName)

	prompt := buildWorkerPrompt(d.PromptTemplate, rc.Repo, iss.Title, iss, retryContext(ctx, d.Store, rc.Repo, iss))
	drvRes := d.Driver.Run(ctx, driver.RunSpec{
		RunID:           runID,
		ContainerName:   containerName,
		WorktreePath:    wtPath,
		GitCommonDir:    commonDir,
		GitWorktreeDir:  gitDir,
		ClaudeDir:       claudeDir,
		ClaudeHooksDir:  claudeHooksDir,
		ClaudeStateFile: claudeStateFile,
		NpmGlobalDir:    npmGlobalDir,
		SandboxProfile:  rc.Sandbox.Profile,
		Image:           rc.Sandbox.Image,
		CPUs:            rc.Sandbox.CPUs,
		Memory:          rc.Sandbox.Memory,
		GitHubToken:     tok,
		BotLogin:        d.BotLogin,
		AnthropicAPIKey: apiKey,
		ExtraMounts:     rc.ExtraMounts,
		ProtectedPaths:  rc.ProtectedPaths,
		PassEnv:         rc.EnvAllow,
		Prompt:          prompt,
		Model:           rc.Model,
		MaxBudgetUSD:    rc.MaxBudgetUSD,
		StreamLogPath:   logPath,
	}, nil)

	// C6: Export any .github/workflows/* edits to operator patch before pushing/verifying.
	if _, err := verify.ExportWorkflowPatches(ctx, d.Store, rc.Repo, rc.LocalPath, wtPath, baseRef, iss.Number); err != nil {
		log.Printf("[%s] workflow patch export error: %v", key, err)
	}

	// Run deterministic verify.cmd with bounded retry.
	vOut, _ := verify.RunVerifyWithRetry(
		ctx, wtPath, rc.Verify.Cmd,
		time.Duration(rc.Verify.TimeoutSecs)*time.Second,
		rc.Verify.RetryOnFail,
		d.VerifyRunner,
		nil,
	)

	// Parse structured worker output (.swarm/result.json).
	resPath := filepath.Join(wtPath, ".swarm", "result.json")
	workerRes, resErr := result.LoadFile(resPath)
	rawResBytes, _ := os.ReadFile(resPath)

	runRow.SessionID = drvRes.SessionID
	runRow.ExitCode = drvRes.ExitCode
	runRow.CostUSD = drvRes.CostUSD
	runRow.TokensIn = drvRes.TokensIn
	runRow.TokensOut = drvRes.TokensOut
	runRow.TokensCacheRd = drvRes.TokensCacheRd
	runRow.DurationSecs = int(drvRes.Duration.Seconds())
	runRow.ResultJSON = string(rawResBytes)

	if vOut.Passed {
		recordVerifyPass(ctx, d.Store, rc.Repo, iss.Number, vOut.Attempts)
	} else {
		recordVerifyFailure(ctx, d.Store, rc.Repo, iss.Number, vOut.Attempts, vOut.Output)
	}
	if drvRes.Err != nil || resErr != nil || !vOut.Passed {
		runRow.Status = "failed"
		if drvRes.TimedOut {
			runRow.Status = "timeout"
		}
		iss.State = "blocked"
		iss.RetryCount++
		_ = d.Store.FinishRun(ctx, runRow)
		_ = d.Store.UpsertIssue(ctx, iss)
		return
	}

	runRow.Status = "ok"
	runRow.PRNumber = workerRes.PRNumber
	runRow.HeadSHA = workerRes.HeadSHA

	// C3: Compute authoritative deterministic risk_effective from the actual git diff.
	riskEval, riskErr := verify.EvaluateRiskFloor(ctx, wtPath, baseRef, workerRes.RiskClaimed, rc.Governance.RiskFloor.MaxLines)
	effectiveRisk := string(workerRes.RiskClaimed)
	var riskReasons []string
	if riskErr == nil && riskEval != nil {
		effectiveRisk = string(riskEval.EffectiveRisk)
		riskReasons = riskEval.Reasons
	}

	// Auto-push committed branch & open GitHub PR + post SWARM_FACTS_V1 comment (ADR 0010 v1.2).
	headSHA := workerRes.HeadSHA
	if shaOut, err := exec.CommandContext(ctx, "git", "-C", wtPath, "rev-parse", "HEAD").Output(); err == nil {
		if s := strings.TrimSpace(string(shaOut)); s != "" {
			headSHA = s
		}
	}
	aheadOut, _ := exec.CommandContext(ctx, "git", "-C", wtPath, "rev-list", "--count", baseRef+"..HEAD").Output()
	commitsAhead, _ := strconv.Atoi(strings.TrimSpace(string(aheadOut)))

	parts := strings.SplitN(rc.Repo, "/", 2)
	prNum, pushRefused := d.publishBranch(ctx, key, rc, iss, wtPath, branch, tok, commitsAhead, workerRes)
	headRef := ""
	if prNum > 0 {
		headRef = branch // the branch swarmd just pushed is the PR's head ref
		workerRes.PRNumber = prNum
		runRow.PRNumber = prNum
		runRow.HeadSHA = headSHA
	}

	_ = d.Store.FinishRun(ctx, runRow)

	// On a repair run (an existing swarmd PR) the worker's own PR number proves nothing:
	// record facts only when publishBranch actually pushed to that PR (prNum > 0).
	if workerRes.PRNumber > 0 && pushRefused == "" && (repairPR == 0 || prNum > 0) {
		_ = d.Store.UpsertPullRequest(ctx, store.PullRequest{
			ProjectID:     rc.Repo,
			Number:        workerRes.PRNumber,
			IssueNumber:   iss.Number,
			HeadSHA:       headSHA,
			BaseBranch:    rc.DefaultBranch,
			HeadRef:       headRef,
			Mergeable:     "UNKNOWN",
			CIState:       "PENDING",
			RiskClaimed:   string(workerRes.RiskClaimed),
			RiskEffective: effectiveRisk,
			RiskReasons:   riskReasons,
			FSMState:      "ci_wait",
		})
		// Post dedicated SWARM_FACTS_V1 JSON comment (GitHub-as-Bus v1.2, separate from PR body per C3).
		if len(parts) == 2 && d.GitHub != nil {
			factsObj := map[string]any{
				"schema_version": 1,
				"run_id":         runID,
				"issue":          iss.Number,
				"pr":             workerRes.PRNumber,
				"head_sha":       headSHA,
				"risk_claimed":   workerRes.RiskClaimed,
				"risk_effective": effectiveRisk,
				"risk_reasons":   riskReasons,
				"verification":   workerRes.Verification,
				"summary":        workerRes.TechnicalSummary,
				"surprises":      workerRes.Surprises,
				"cost_usd":       drvRes.CostUSD,
			}
			factsJSON, _ := json.MarshalIndent(factsObj, "", "  ")
			comment := fmt.Sprintf("<!-- SWARM_FACTS_V1 -->\n```json\n%s\n```", string(factsJSON))
			_ = d.GitHub.PostIssueComment(ctx, parts[0], parts[1], workerRes.PRNumber, comment)
			if effectiveRisk != "low" {
				_ = d.GitHub.AddLabels(ctx, parts[0], parts[1], workerRes.PRNumber, []string{"swarm:needs-decision"})
			}
		}
	}

	if len(parts) == 2 && len(workerRes.Followups) > 0 {
		_, _, _ = verify.ProcessFollowups(ctx, d.Store, d.GitHub, rc.Repo, parts[0], parts[1],
			workerRes.PRNumber, headSHA, workerRes.Followups, rc.Queue.FollowupDailyCap)
	}

	if workerRes.Outcome == result.OutcomePRReady && pushRefused == "" {
		iss.State = "pr_open"
	} else {
		iss.State = "blocked"
	}
	_ = d.Store.UpsertIssue(ctx, iss)
}

// NewCommandExecutor wires `swarm decide` resolutions to real deterministic actions.
func NewCommandExecutor(
	st *store.Store,
	repoByID map[string]*config.RepoConfig,
	bridge fsm.GateBridge,
	gh IssueGitHubOps,
) control.CommandExecutor {
	return func(ctx context.Context, dec *store.Decision, opt store.DecisionOption, req control.ResolveRequest) error {
		rc := repoByID[dec.ProjectID]
		switch opt.CommandType {
		case "merge_pr":
			if rc == nil || bridge == nil {
				return fmt.Errorf("merge_pr: project %s or gate bridge unavailable", dec.ProjectID)
			}
			prNum, err := strconv.Atoi(dec.RefID)
			if err != nil {
				return fmt.Errorf("merge_pr: invalid pr ref %q", dec.RefID)
			}
			pr, err := st.GetPullRequest(ctx, dec.ProjectID, prNum)
			if err != nil {
				return fmt.Errorf("merge_pr: load PR #%d: %w", prNum, err)
			}
			// Pass "" risk to perform an explicit operator-approved merge pinned to head_sha.
			if err := bridge.MergePR(ctx, rc.LocalPath, prNum, dec.PinnedSHA, ""); err != nil {
				return err
			}
			pr.FSMState = "merged"
			pr.HoldReason = ""
			_ = st.UpsertPullRequest(ctx, *pr)
			_ = bridge.ReapWorktree(ctx, rc.LocalPath, pr.IssueNumber)
			if rc.Deploy.App != "" && rc.Deploy.DevAuto {
				_ = bridge.DeployDev(ctx, rc.LocalPath, rc.Deploy.App, dec.PinnedSHA)
			}
			return nil

		case "hold_pr":
			prNum, err := strconv.Atoi(dec.RefID)
			if err != nil {
				return fmt.Errorf("hold_pr: invalid pr ref %q", dec.RefID)
			}
			pr, err := st.GetPullRequest(ctx, dec.ProjectID, prNum)
			if err != nil {
				return err
			}
			pr.HoldReason = "operator"
			if err := st.UpsertPullRequest(ctx, *pr); err != nil {
				return err
			}
			if gh != nil {
				if parts := strings.SplitN(dec.ProjectID, "/", 2); len(parts) == 2 {
					_ = gh.AddLabels(ctx, parts[0], parts[1], prNum, []string{"swarm-hold:operator"})
				}
			}
			return nil

		case "requeue_issue":
			issNum, err := strconv.Atoi(dec.RefID)
			if err != nil {
				// If decision referenced a PR, look up its issue_number.
				if pr, prErr := st.GetPullRequest(ctx, dec.ProjectID, issNum); prErr == nil && pr.IssueNumber > 0 {
					issNum = pr.IssueNumber
				} else {
					return fmt.Errorf("requeue_issue: cannot resolve issue from ref %q", dec.RefID)
				}
			}
			if dec.RefType == "pr" {
				if pr, prErr := st.GetPullRequest(ctx, dec.ProjectID, issNum); prErr == nil && pr.IssueNumber > 0 {
					issNum = pr.IssueNumber
				}
			}
			iss, err := st.GetIssue(ctx, dec.ProjectID, issNum)
			if err != nil {
				return err
			}
			// Write the note's event before making the issue eligible: a dispatch
			// in between would otherwise start the worker without the note.
			payload, _ := json.Marshal(map[string]any{"issue": issNum, "note": req.Note, "actor": req.Actor})
			if err := st.AppendEvent(ctx, dec.ProjectID, eventIssueRequeued, string(payload)); err != nil {
				return fmt.Errorf("requeue_issue: record requeue note: %w", err)
			}
			iss.State = "eligible"
			iss.RetryCount++
			if err := st.UpsertIssue(ctx, *iss); err != nil {
				return err
			}
			return nil

		case "ack_workflow_patch", "dismiss_decision", "resolve_followup":
			return nil

		default:
			return fmt.Errorf("unsupported command_type %q", opt.CommandType)
		}
	}
}

func seedClaudeStateFile(homeDir, containerName string) string {
	if homeDir == "" || containerName == "" {
		return ""
	}
	dir := filepath.Join(homeDir, ".claude-sandbox-configs")
	_ = os.MkdirAll(dir, 0o700)
	dst := filepath.Join(dir, "swarmd-"+containerName+".claude.json")
	if _, err := os.Stat(dst); os.IsNotExist(err) {
		if srcBytes, err := os.ReadFile(filepath.Join(homeDir, ".claude.json")); err == nil && len(srcBytes) > 0 {
			_ = os.WriteFile(dst, srcBytes, 0o600)
		} else {
			_ = os.WriteFile(dst, []byte("{}\n"), 0o600)
		}
	}
	return dst
}

func inWindow(now time.Time, window string) bool {
	parts := strings.Split(window, "-")
	if len(parts) != 2 {
		return false
	}
	parse := func(s string) (int, bool) {
		p := strings.Split(strings.TrimSpace(s), ":")
		if len(p) != 2 {
			return 0, false
		}
		h, e1 := strconv.Atoi(p[0])
		m, e2 := strconv.Atoi(p[1])
		if e1 != nil || e2 != nil {
			return 0, false
		}
		return h*60 + m, true
	}
	sMin, ok1 := parse(parts[0])
	eMin, ok2 := parse(parts[1])
	if !ok1 || !ok2 {
		return false
	}
	cur := now.Hour()*60 + now.Minute()
	if sMin <= eMin {
		return cur >= sMin && cur < eMin
	}
	return cur >= sMin || cur < eMin
}

// ownOpenPR returns the open PR swarmd created for the issue, read from the store (0 if none).
// A PR counts as swarmd's only when a run row names it (never a foreign PR, issue #1310).
func (d *Dispatcher) ownOpenPR(ctx context.Context, project string, issue int) int {
	prs, err := d.Store.ListOpenPullRequests(ctx, project)
	if err != nil {
		return 0
	}
	best := 0
	for _, pr := range prs {
		if pr.IssueNumber != issue || pr.Number <= best {
			continue
		}
		if own, err := d.Store.HasRunForPR(ctx, project, pr.Number); err == nil && own {
			best = pr.Number
		}
	}
	return best
}

// pushBranch pushes HEAD to the branch without force (a repair merges the base in, never rebases).
func (d *Dispatcher) pushBranch(ctx context.Context, key, wtPath, repo, branch, tok string) bool {
	if d.SkipPush && d.Push == nil {
		return true
	}
	if d.Push != nil {
		if err := d.Push(ctx, wtPath, repo, branch, tok); err != nil {
			log.Printf("[%s] git push failed: %v", key, err)
			return false
		}
		return true
	}
	if tok == "" {
		return true
	}
	pushURL := fmt.Sprintf("https://x-access-token:%s@github.com/%s.git", tok, repo)
	cmd := exec.CommandContext(ctx, "git", "-C", wtPath, "push", "-u", pushURL, "HEAD:refs/heads/"+branch)
	if out, err := cmd.CombinedOutput(); err != nil {
		// Never log pushURL/token.
		log.Printf("[%s] git push failed: %v: %s", key, err, strings.TrimSpace(strings.ReplaceAll(string(out), tok, "<redacted>")))
		return false
	}
	return true
}

// publishBranch pushes a finished run's branch and makes sure one PR exists for it. When the
// store already has an open swarmd PR for the issue (a repair run), it pushes to that PR and
// returns its number whatever the worker reported, never creating a second PR. Otherwise it
// creates the PR when the worker reported none. Returns the PR number whose facts should be
// refreshed, or 0 to leave them alone. The second value is non-empty when a push was refused
// (the branch is not the stored PR's head ref) or failed: the code never reached the PR, so
// the caller must neither record facts for the worker's own PR number nor mark the PR open.
func (d *Dispatcher) publishBranch(ctx context.Context, key string, rc *config.RepoConfig, iss store.Issue,
	wtPath, branch, tok string, commitsAhead int, res *result.WorkerResult) (int, string) {
	parts := strings.SplitN(rc.Repo, "/", 2)
	if res.Outcome != result.OutcomePRReady || commitsAhead == 0 || len(parts) != 2 || d.GitHub == nil {
		return 0, ""
	}
	existing := d.ownOpenPR(ctx, rc.Repo, iss.Number)
	if existing == 0 && res.PRNumber != 0 {
		return 0, "" // worker opened its own PR; nothing for swarmd to do
	}
	if existing > 0 {
		if pr, err := d.Store.GetPullRequest(ctx, rc.Repo, existing); err == nil && pr.HeadRef != "" && pr.HeadRef != branch {
			reason := fmt.Sprintf("branch %q is not PR #%d's head ref %q; push refused", branch, existing, pr.HeadRef)
			log.Printf("[%s] %s", key, reason)
			payload, _ := json.Marshal(map[string]any{"issue": iss.Number, "pr": existing, "branch": branch, "head_ref": pr.HeadRef})
			_ = d.Store.AppendEvent(ctx, rc.Repo, eventPushRefused, string(payload))
			return 0, reason
		}
	}
	if !d.pushBranch(ctx, key, wtPath, rc.Repo, branch, tok) {
		return 0, fmt.Sprintf("git push of %q failed", branch)
	}
	if existing > 0 {
		log.Printf("[%s] pushed %s to existing PR #%d", key, branch, existing)
		return existing, ""
	}
	prTitle := fmt.Sprintf("%s (#%d)", iss.Title, iss.Number)
	prBody := fmt.Sprintf("Closes #%d\n\n%s\n\n---\n*Minimal factual PR stub created by `swarmd`; structured facts in `SWARM_FACTS_V1` comment below.*",
		iss.Number, res.TechnicalSummary)
	prNum, _, err := d.GitHub.CreatePullRequest(ctx, parts[0], parts[1], prTitle, branch, rc.DefaultBranch, prBody)
	if err != nil {
		log.Printf("[%s] create PR failed: %v", key, err)
		return 0, ""
	}
	log.Printf("[%s] opened PR #%d (%s)", key, prNum, branch)
	return prNum, ""
}

// prepareBase refreshes origin/<base> and returns the ref post-run checks compare against.
// On a fetch error it returns the local base name plus the error; the caller decides
// whether a stale base is acceptable (never for a repair run).
func (d *Dispatcher) prepareBase(ctx context.Context, wtPath, repo, base, tok string) (string, error) {
	if d.Fetch == nil && d.SkipPush {
		return base, nil // test-only: no remote to fetch from
	}
	var err error
	if d.Fetch != nil {
		err = d.Fetch(ctx, wtPath, repo, base, tok)
	} else {
		err = fetchBase(ctx, wtPath, repo, base, tok)
	}
	if err != nil {
		return base, err
	}
	return "origin/" + base, nil
}

// fetchBase updates refs/remotes/origin/<base> in the worktree's shared repository.
func fetchBase(ctx context.Context, wtPath, repo, base, tok string) error {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	refspec := fmt.Sprintf("+refs/heads/%s:refs/remotes/origin/%s", base, base)
	remote := "origin"
	if tok != "" {
		remote = fmt.Sprintf("https://x-access-token:%s@github.com/%s.git", tok, repo)
	}
	out, err := exec.CommandContext(ctx, "git", "-C", wtPath, "fetch", "--quiet", remote, refspec).CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		if tok != "" {
			msg = strings.ReplaceAll(msg, tok, "<redacted>")
		}
		return fmt.Errorf("git fetch %s: %v: %s", base, err, msg)
	}
	return nil
}
