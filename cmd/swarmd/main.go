// Command swarmd is the single-host Go control plane daemon replacing the
// per-swarm tmux/Bash coordinator-watch.sh loops (ADR 0010).
package main

import (
	"context"
	"flag"
	"fmt"
	"io"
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
	pollInterval := flag.Duration("poll-interval", 60*time.Second, "GitHub sync & FSM tick interval")
	dispatchWorkers := flag.Bool("dispatch", true, "spawn workers for eligible open issues (set false for sync/observe-only dry runs)")
	once := flag.Bool("once", false, "run one sync + FSM tick then exit")
	flag.Parse()

	hostCfg, err := config.LoadHostConfig(*cfgPath)
	if err != nil {
		log.Fatalf("load host config: %v", err)
	}

	repoCfgs := make([]*config.RepoConfig, 0, len(hostCfg.Projects))
	repoByID := make(map[string]*config.RepoConfig, len(hostCfg.Projects))
	slugByID := make(map[string]string, len(hostCfg.Projects))
	for _, ref := range hostCfg.Projects {
		rc, err := config.LoadRepoConfig(ref.Path, hostCfg.Drivers.AgyEnabled)
		if err != nil {
			log.Fatalf("load repo config for %s: %v", ref.Path, err)
		}
		applyHostProjectOverrides(rc, ref, hostCfg.ProtectedPaths())
		repoCfgs = append(repoCfgs, rc)
		repoByID[rc.Repo] = rc
		slugByID[rc.Repo] = config.ResolveSlug(rc.Repo, ref.Slug, rc.Slug, hostCfg.DefaultOwner)
	}

	githubAppConfigured := hostCfg.GitHubApp.AppID > 0 && hostCfg.GitHubApp.InstallationID > 0 && hostCfg.GitHubApp.PrivateKeyPath != ""

	if *checkConfig {
		fmt.Printf("host.yml OK (host_id=%s, projects=%d, agy_enabled=%v)\n",
			hostCfg.HostID, len(repoCfgs), hostCfg.Drivers.AgyEnabled)
		us := BuildUnattendedStatus(hostCfg.Drivers.AuthMode, os.Getenv(hostCfg.Drivers.APIKeyEnv) != "", *dispatchWorkers, githubAppConfigured, repoCfgs)
		fmt.Printf("unattended: %s\n", us.Summary)
		for _, ur := range us.Repos {
			fmt.Printf("  - %s: %s\n", ur.Repo, ur.Route)
		}
		if hostCfg.Drivers.AgyEnabled {
			warnMissingAgyOAuth(os.Stdout, home)
		}
		for _, rc := range repoCfgs {
			fmt.Printf("  - %s: extra_mounts=%d env_allow=%d\n", rc.Repo, len(rc.ExtraMounts), len(rc.EnvAllow))
			warnMissingEnv(os.Stdout, rc)
			fmt.Printf("  - %s: profile=%s driver=%s weight=%.1f max_workers=%d automerge(low=%v,med=%v,high=%v)\n",
				rc.Repo, rc.Sandbox.Profile, rc.Driver, rc.ResourceWeight, rc.MaxWorkers,
				rc.Governance.Automerge.Low, rc.Governance.Automerge.Medium, rc.EffectiveAutomergeHigh(hostCfg.Drivers.AgyEnabled))
		}
		return
	}

	if hostCfg.Drivers.AgyEnabled {
		warnMissingAgyOAuth(os.Stderr, home)
	}
	for _, rc := range repoCfgs {
		warnMissingEnv(os.Stderr, rc)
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
	if githubAppConfigured {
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
	claudeDrv := driver.NewClaudeDriver()
	dispatcher := NewDispatcher(st, sched, claudeDrv, minter, ghOps, hostCfg.WorktreeRoot, logDir, string(promptBytes))
	dispatcher.Drivers = map[config.DriverName]driver.Driver{
		config.DriverClaude: claudeDrv,
		config.DriverAgy:    driver.NewAgyDriver(),
	}
	dispatcher.RunnerRoot = runnerRoot
	dispatcher.BotLogin = hostCfg.GitHubApp.BotLogin
	dispatcher.AuthMode = hostCfg.Drivers.AuthMode
	dispatcher.APIKey = os.Getenv(hostCfg.Drivers.APIKeyEnv)
	dispatcher.MaxOAuthConcurrent = hostCfg.Drivers.MaxOAuthConcurrent

	if ghClient != nil {
		// Incremental syncs cannot see closures, so confirm with GitHub right before any launch.
		dispatcher.ConfirmOpen = func(cctx context.Context, rc *config.RepoConfig, iss store.Issue) (bool, error) {
			parts := strings.SplitN(rc.Repo, "/", 2)
			if len(parts) != 2 {
				return false, fmt.Errorf("invalid repo slug %q", rc.Repo)
			}
			open, err := ghClient.IssueIsOpen(cctx, parts[0], parts[1], iss.Number)
			if err == nil && !open {
				_ = st.MarkIssueClosed(cctx, rc.Repo, iss.Number)
			}
			return open, err
		}
	}

	cmdExec := NewCommandExecutor(st, repoByID, bridge, ghOps)
	ctrl := control.NewServer(hostCfg.HostID, st, cmdExec)
	ctrl.Slugs = slugByID
	ctrl.Unattended = func() *control.UnattendedStatus {
		return BuildUnattendedStatus(dispatcher.AuthMode, dispatcher.APIKey != "", *dispatchWorkers, githubAppConfigured, repoCfgs)
	}
	if us := ctrl.Unattended(); !us.Enabled {
		log.Printf("WARN: %s", us.Summary)
	}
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
	planner := newSyncPlanner()
	syncNow := make(chan string, 16)
	ctrl.SyncTrigger = func(projectID string) bool {
		if _, ok := repoByID[projectID]; !ok {
			return false
		}
		select {
		case syncNow <- projectID:
			return true
		default:
			return false
		}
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
				syncStart := time.Now()
				opts := planner.options(rc.Repo, syncStart)
				res, err := syncProject(ctx, st, ghClient, engine, rc, syncParams{Opts: opts, BotLogin: hostCfg.GitHubApp.BotLogin})
				if err != nil {
					log.Printf("[%s] sync error: %v", rc.Repo, err)
					continue
				}
				planner.record(rc.Repo, syncStart, opts.Full, res)
				openIssueSet := res.OpenIssues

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
		case id := <-syncNow:
			planner.requestFull(id)
			tick()
		}
	}
}

// applyHostProjectOverrides copies the host.yml-only worker settings (#1311) onto
// the repo config loaded from the project's own .swarm file.
func applyHostProjectOverrides(rc *config.RepoConfig, ref config.ProjectRef, protected []string) {
	rc.ExtraMounts = ref.ExtraMounts
	rc.EnvAllow = ref.EnvAllow
	rc.ProtectedPaths = protected
}

func warnMissingAgyOAuth(w io.Writer, homeDir string) {
	tok := driver.DefaultAgyOAuthTokenPath(homeDir)
	if !driver.HasReadableFile(tok) {
		fmt.Fprintf(w, "WARNING: drivers.agy_enabled is true but Antigravity OAuth token %s is missing; run `agy login` on this host before running agy workers\n", tok)
	}
}

// warnMissingEnv names (never prints values of) env_allow variables that are not set
// in swarmd's environment: docker silently drops those. It warns rather than fails
// because --check-config may run in a shell other than the daemon's.
func warnMissingEnv(w io.Writer, rc *config.RepoConfig) {
	for _, n := range config.MissingEnv(rc.EnvAllow) {
		fmt.Fprintf(w, "WARNING: %s: env_allow variable %s is not set in this environment; workers will not receive it\n", rc.Repo, n)
	}
}
