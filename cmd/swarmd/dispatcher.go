package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"os"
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
}

// Dispatcher schedules and runs headless worker goroutines under weighted host caps.
type Dispatcher struct {
	Store          *store.Store
	Scheduler      *fsm.Scheduler
	Driver         driver.Driver
	Tokens         ghapp.TokenProvider
	GitHub         IssueGitHubOps
	WorktreeRoot   string
	LogDir         string
	PromptTemplate string
	BotLogin       string
	VerifyRunner   verify.CmdRunner // optional override for tests
	Now            func() time.Time

	mu           sync.Mutex
	activeWeight float64
	activeByRepo map[string]int
	runningKeys  map[string]bool
	lastSpawnAt  time.Time
	wg           sync.WaitGroup
}

func NewDispatcher(
	st *store.Store,
	sched *fsm.Scheduler,
	drv driver.Driver,
	tokens ghapp.TokenProvider,
	gh IssueGitHubOps,
	worktreeRoot, logDir, promptTemplate string,
) *Dispatcher {
	return &Dispatcher{
		Store:          st,
		Scheduler:      sched,
		Driver:         drv,
		Tokens:         tokens,
		GitHub:         gh,
		WorktreeRoot:   worktreeRoot,
		LogDir:         logDir,
		PromptTemplate: promptTemplate,
		Now:            func() time.Time { return time.Now().UTC() },
		activeByRepo:   make(map[string]int),
		runningKeys:    make(map[string]bool),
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

// TryDispatch admits and launches one worker goroutine if eligible and within host caps.
// Returns (true, "") when launched, or (false, reason) when skipped/deferred.
func (d *Dispatcher) TryDispatch(
	ctx context.Context,
	rc *config.RepoConfig,
	iss store.Issue,
	paused bool,
	closedIssues map[int]bool,
) (bool, string) {
	now := d.Now()
	if ok, reason := IsIssueEligible(now, rc, iss); !ok {
		return false, reason
	}

	key := fmt.Sprintf("%s#%d", rc.Repo, iss.Number)
	d.mu.Lock()
	if d.runningKeys[key] {
		d.mu.Unlock()
		return false, "already_running"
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
	}, state)
	if !ok {
		d.mu.Unlock()
		return false, reason
	}

	d.runningKeys[key] = true
	d.activeWeight += rc.ResourceWeight
	d.activeByRepo[rc.Repo]++
	d.lastSpawnAt = now
	d.wg.Add(1)
	d.mu.Unlock()

	go d.runWorker(ctx, rc, iss, key)
	return true, ""
}

func (d *Dispatcher) release(rc *config.RepoConfig, key string) {
	d.mu.Lock()
	delete(d.runningKeys, key)
	d.activeWeight -= rc.ResourceWeight
	if d.activeWeight < 0 {
		d.activeWeight = 0
	}
	if d.activeByRepo[rc.Repo] > 0 {
		d.activeByRepo[rc.Repo]--
	}
	d.mu.Unlock()
	d.wg.Done()
}

func (d *Dispatcher) runWorker(ctx context.Context, rc *config.RepoConfig, iss store.Issue, key string) {
	defer d.release(rc, key)

	runID := ulid.New()
	repoShort := rc.Repo
	if parts := strings.Split(rc.Repo, "/"); len(parts) == 2 {
		repoShort = parts[1]
	}
	branch := fmt.Sprintf("fix/issue-%d-%s", iss.Number, strings.ToLower(runID[len(runID)-6:]))
	wtPath := filepath.Join(d.WorktreeRoot, repoShort, fmt.Sprintf("wt-issue-%d", iss.Number))
	logPath := filepath.Join(d.LogDir, runID+".ndjson")
	containerName := fmt.Sprintf("swarm-%s-%d", repoShort, iss.Number)

	// Prepare clean worktree if not already present.
	if _, err := os.Stat(wtPath); os.IsNotExist(err) {
		if err := sandbox.CreateWorktree(ctx, rc.LocalPath, wtPath, branch, rc.DefaultBranch); err != nil {
			log.Printf("[%s] worktree error: %v", key, err)
			return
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

	prompt := fmt.Sprintf("%s\n\n---\nAssigned Issue #%d (%s): %s\n", d.PromptTemplate, iss.Number, rc.Repo, iss.Title)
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
		Prompt:          prompt,
		Model:           rc.Model,
		MaxBudgetUSD:    rc.MaxBudgetUSD,
		StreamLogPath:   logPath,
	}, nil)

	// C6: Export any .github/workflows/* edits to operator patch before pushing/verifying.
	if _, err := verify.ExportWorkflowPatches(ctx, d.Store, rc.Repo, rc.LocalPath, wtPath, rc.DefaultBranch, iss.Number); err != nil {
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
	_ = d.Store.FinishRun(ctx, runRow)

	// C3: Compute authoritative deterministic risk_effective and store in SQLite.
	riskEval, err := verify.EvaluateRiskFloor(ctx, wtPath, rc.DefaultBranch, workerRes.RiskClaimed, rc.Governance.RiskFloor.MaxLines)
	if err == nil && workerRes.PRNumber > 0 {
		_ = d.Store.UpsertPullRequest(ctx, store.PullRequest{
			ProjectID:     rc.Repo,
			Number:        workerRes.PRNumber,
			IssueNumber:   iss.Number,
			HeadSHA:       workerRes.HeadSHA,
			BaseBranch:    rc.DefaultBranch,
			Mergeable:     "UNKNOWN",
			CIState:       "PENDING",
			RiskClaimed:   string(workerRes.RiskClaimed),
			RiskEffective: string(riskEval.EffectiveRisk),
			RiskReasons:   riskEval.Reasons,
			FSMState:      "ci_wait",
		})
	}

	if parts := strings.SplitN(rc.Repo, "/", 2); len(parts) == 2 && len(workerRes.Followups) > 0 {
		_, _, _ = verify.ProcessFollowups(ctx, d.Store, d.GitHub, rc.Repo, parts[0], parts[1],
			workerRes.PRNumber, workerRes.HeadSHA, workerRes.Followups, rc.Queue.FollowupDailyCap)
	}

	if workerRes.Outcome == result.OutcomePRReady {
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
			iss.State = "eligible"
			iss.RetryCount++
			if err := st.UpsertIssue(ctx, *iss); err != nil {
				return err
			}
			payload, _ := json.Marshal(map[string]any{"issue": issNum, "note": req.Note, "actor": req.Actor})
			_ = st.AppendEvent(ctx, dec.ProjectID, "issue.requeued", string(payload))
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
