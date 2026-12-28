// Command swarmd is the single-host Go control plane daemon replacing the
// per-swarm tmux/Bash coordinator-watch.sh loops (ADR 0010).
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/control"
	"github.com/seanoc5/llm-swarm-runner/internal/driver"
	"github.com/seanoc5/llm-swarm-runner/internal/fsm"
	"github.com/seanoc5/llm-swarm-runner/internal/ghapp"
	"github.com/seanoc5/llm-swarm-runner/internal/ghsync"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
	"github.com/seanoc5/llm-swarm-runner/internal/webui"
)

func main() {
	home, _ := os.UserHomeDir()
	defaultCfg := filepath.Join(home, ".config", "swarm", "host.yml")

	cfgPath := flag.String("config", defaultCfg, "path to host.yml")
	checkConfig := flag.Bool("check-config", false, "validate host.yml and all repo .swarm/config.yml files then exit")
	uiAddr := flag.String("ui-addr", "", "optional loopback address for built-in reference web UI (e.g. 127.0.0.1:7777)")
	pollInterval := flag.Duration("poll-interval", 30*time.Second, "GitHub sync & FSM tick interval")
	dispatchWorkers := flag.Bool("dispatch", true, "spawn workers for eligible open issues (set false for sync/observe-only dry runs)")
	once := flag.Bool("once", false, "run one sync + FSM tick then exit")
	flag.Parse()

	hostCfg, err := config.LoadHostConfig(*cfgPath)
	if err != nil {
		log.Fatalf("load host config: %v", err)
	}

	repoCfgs := make([]*config.RepoConfig, 0, len(hostCfg.Projects))
	repoByID := make(map[string]*config.RepoConfig, len(hostCfg.Projects))
	for _, ref := range hostCfg.Projects {
		rc, err := config.LoadRepoConfig(ref.Path, hostCfg.Drivers.AgyEnabled)
		if err != nil {
			log.Fatalf("load repo config for %s: %v", ref.Path, err)
		}
		repoCfgs = append(repoCfgs, rc)
		repoByID[rc.Repo] = rc
	}

	if *checkConfig {
		fmt.Printf("host.yml OK (host_id=%s, projects=%d, agy_enabled=%v)\n",
			hostCfg.HostID, len(repoCfgs), hostCfg.Drivers.AgyEnabled)
		for _, rc := range repoCfgs {
			fmt.Printf("  - %s: profile=%s driver=%s weight=%.1f max_workers=%d automerge(low=%v,med=%v,high=%v)\n",
				rc.Repo, rc.Sandbox.Profile, rc.Driver, rc.ResourceWeight, rc.MaxWorkers,
				rc.Governance.Automerge.Low, rc.Governance.Automerge.Medium, rc.EffectiveAutomergeHigh(hostCfg.Drivers.AgyEnabled))
		}
		return
	}

	st, err := store.Open(hostCfg.StateDB)
	if err != nil {
		log.Fatalf("open sqlite store %s: %v", hostCfg.StateDB, err)
	}
	defer st.Close()

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	// Register configured projects in SQLite.
	for _, rc := range repoCfgs {
		if err := st.UpsertProject(ctx, store.Project{
			ID:        rc.Repo,
			LocalPath: rc.LocalPath,
			ConfigSHA: rc.ConfigSHA,
		}); err != nil {
			log.Fatalf("register project %s: %v", rc.Repo, err)
		}
	}

	// Build GitHub App minter + sync client if configured.
	var (
		minter   *ghapp.Minter
		ghClient *ghsync.Client
	)
	if hostCfg.GitHubApp.AppID > 0 && hostCfg.GitHubApp.InstallationID > 0 && hostCfg.GitHubApp.PrivateKeyPath != "" {
		minter, err = ghapp.NewMinter(ghapp.Config{
			AppID:          hostCfg.GitHubApp.AppID,
			InstallationID: hostCfg.GitHubApp.InstallationID,
			PrivateKeyPath: hostCfg.GitHubApp.PrivateKeyPath,
			APIBaseURL:     hostCfg.GitHubApp.APIBaseURL,
		})
		if err != nil {
			log.Fatalf("init GitHub App minter: %v", err)
		}
		ghClient = ghsync.NewClient(minter, hostCfg.GitHubApp.APIBaseURL, nil)
	} else {
		log.Printf("WARN: github_app not fully configured; running in local-control-only mode (no remote GitHub sync)")
	}

	runnerRoot := hostCfg.RunnerRoot
	if runnerRoot == "" {
		if wd, err := os.Getwd(); err == nil {
			runnerRoot = wd
		}
	}
	promptBytes, _ := os.ReadFile(filepath.Join(runnerRoot, "prompts", "swarmd-worker.md"))
	logDir := filepath.Join(filepath.Dir(hostCfg.StateDB), "logs")

	bridge := &fsm.ScriptGateBridge{RunnerRoot: runnerRoot}
	engine := &fsm.Engine{
		Store:      st,
		Bridge:     bridge,
		Sanity:     &fsm.ClaudeSanityChecker{Cfg: hostCfg.Drivers.SanityCheck},
		AgyEnabled: hostCfg.Drivers.AgyEnabled,
	}
	sched := &fsm.Scheduler{Cfg: hostCfg.Admission}
	var ghOps IssueGitHubOps
	if ghClient != nil {
		ghOps = ghClient
	}
	dispatcher := NewDispatcher(st, sched, driver.NewClaudeDriver(), minter, ghOps, hostCfg.WorktreeRoot, logDir, string(promptBytes))
	dispatcher.BotLogin = hostCfg.GitHubApp.BotLogin
	dispatcher.AuthMode = hostCfg.Drivers.AuthMode
	dispatcher.APIKey = os.Getenv(hostCfg.Drivers.APIKeyEnv)
	dispatcher.MaxOAuthConcurrent = hostCfg.Drivers.MaxOAuthConcurrent

	cmdExec := NewCommandExecutor(st, repoByID, bridge, ghOps)
	ctrl := control.NewServer(hostCfg.HostID, st, cmdExec)
	ctrl.RunTrigger = func(rctx context.Context, projectID string, issueNumber int, actor string) (bool, string, error) {
		rc, ok := repoByID[projectID]
		if !ok {
			return false, "", fmt.Errorf("unknown project %q", projectID)
		}
		iss, err := st.GetIssue(rctx, projectID, issueNumber)
		if err != nil {
			return false, "", fmt.Errorf("issue %s#%d not found in local store", projectID, issueNumber)
		}
		closedIssues := make(map[int]bool)
		if all, err := st.ListIssues(rctx, projectID); err == nil {
			for _, si := range all {
				if si.State == "closed" {
					closedIssues[si.Number] = true
				}
			}
		}
		// Detach worker lifetime from the short HTTP request context.
		launched, reason := dispatcher.DispatchManual(ctx, rc, *iss, false, closedIssues)
		if launched {
			log.Printf("[%s#%d] manual worker dispatched by %s (profile=%s, auth_mode=%s)",
				rc.Repo, iss.Number, actor, rc.Sandbox.Profile, dispatcher.AuthMode)
		}
		return launched, reason, nil
	}
	if _, _, err := ctrl.ListenUnix(ctx, hostCfg.SocketPath); err != nil {
		log.Fatalf("listen unix socket %s: %v", hostCfg.SocketPath, err)
	}
	log.Printf("swarmd listening on unix://%s (%d projects, dispatch=%v, auth_mode=%s, api_key_set=%v)",
		hostCfg.SocketPath, len(repoCfgs), *dispatchWorkers, dispatcher.AuthMode, dispatcher.APIKey != "")

	if *uiAddr != "" {
		uiSrv := &http.Server{
			Addr:              *uiAddr,
			Handler:           webui.NewHandler(ctrl),
			ReadHeaderTimeout: 10 * time.Second,
		}
		go func() {
			<-ctx.Done()
			shutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			_ = uiSrv.Shutdown(shutCtx)
		}()
		go func() {
			log.Printf("swarmd reference web UI listening on http://%s", *uiAddr)
			if err := uiSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
				log.Printf("reference web UI error: %v", err)
			}
		}()
	}

	lastDeferReason := make(map[string]string)

	tick := func() {
		projects, _ := st.ListProjects(ctx)
		pausedMap := make(map[string]bool, len(projects))
		for _, p := range projects {
			pausedMap[p.ID] = p.Paused
		}

		for _, rc := range repoCfgs {
			if ghClient != nil {
				parts := strings.SplitN(rc.Repo, "/", 2)
				snap, err := ghClient.FetchRepoSnapshot(ctx, parts[0], parts[1])
				if err != nil {
					log.Printf("[%s] sync error: %v", rc.Repo, err)
					continue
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

				for _, rpr := range snap.PullRequests {
					ciState := "PENDING"
					if chk, err := ghClient.FetchCheckRuns(ctx, parts[0], parts[1], rpr.HeadSHA, ""); err == nil && !chk.NotModified {
						ciState = chk.CIState
					}
					existing, err := st.GetPullRequest(ctx, rc.Repo, rpr.Number)
					fsmState := "ci_wait"
					holdReason := ""
					riskClaimed := ""
					riskEffective := ""
					var riskReasons []string
					if err == nil {
						fsmState = existing.FSMState
						holdReason = existing.HoldReason
						riskClaimed = existing.RiskClaimed
						riskEffective = existing.RiskEffective
						riskReasons = existing.RiskReasons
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
						RiskClaimed:   riskClaimed,
						RiskEffective: riskEffective,
						RiskReasons:   riskReasons,
						HoldReason:    holdReason,
						FSMState:      fsmState,
					}
					_ = st.UpsertPullRequest(ctx, prRow)
					if _, stepErr := engine.StepPR(ctx, rc, prRow, ""); stepErr != nil {
						log.Printf("[%s#%d] FSM step error: %v", rc.Repo, rpr.Number, stepErr)
					}
				}
				_ = st.UpdateProjectSync(ctx, rc.Repo, "")

				// Dispatch eligible issues under weighted host caps.
				if *dispatchWorkers {
					eligible, _ := st.ListIssues(ctx, rc.Repo, "eligible")
					closedIssues := make(map[int]bool)
					allStored, _ := st.ListIssues(ctx, rc.Repo)
					for _, si := range allStored {
						if !openIssueSet[si.Number] || si.State == "closed" {
							closedIssues[si.Number] = true
						}
					}
					for _, iss := range eligible {
						dKey := fmt.Sprintf("%s#%d", rc.Repo, iss.Number)
						if launched, reason := dispatcher.TryDispatch(ctx, rc, iss, pausedMap[rc.Repo], closedIssues); launched {
							delete(lastDeferReason, dKey)
							log.Printf("[%s] worker dispatched (profile=%s)", dKey, rc.Sandbox.Profile)
						} else if reason != "" && reason != "already_running" {
							if lastDeferReason[dKey] != reason {
								lastDeferReason[dKey] = reason
								log.Printf("[%s] deferred: %s", dKey, reason)
							}
						}
					}
				}
			}
		}
	}

	tick()
	if *once {
		dispatcher.Wait()
		return
	}

	ticker := time.NewTicker(*pollInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			log.Printf("swarmd shutting down cleanly; waiting for active workers")
			dispatcher.Wait()
			return
		case <-ticker.C:
			tick()
		}
	}
}
