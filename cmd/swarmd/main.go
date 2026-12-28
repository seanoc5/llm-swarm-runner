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
	once := flag.Bool("once", false, "run one sync + FSM tick then exit")
	flag.Parse()

	hostCfg, err := config.LoadHostConfig(*cfgPath)
	if err != nil {
		log.Fatalf("load host config: %v", err)
	}

	repoCfgs := make([]*config.RepoConfig, 0, len(hostCfg.Projects))
	for _, ref := range hostCfg.Projects {
		rc, err := config.LoadRepoConfig(ref.Path, hostCfg.Drivers.AgyEnabled)
		if err != nil {
			log.Fatalf("load repo config for %s: %v", ref.Path, err)
		}
		repoCfgs = append(repoCfgs, rc)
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
	var ghClient *ghsync.Client
	if hostCfg.GitHubApp.AppID > 0 && hostCfg.GitHubApp.InstallationID > 0 && hostCfg.GitHubApp.PrivateKeyPath != "" {
		minter, err := ghapp.NewMinter(ghapp.Config{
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
	engine := &fsm.Engine{
		Store:      st,
		Bridge:     &fsm.ScriptGateBridge{RunnerRoot: runnerRoot},
		Sanity:     &fsm.ClaudeSanityChecker{Cfg: hostCfg.Drivers.SanityCheck},
		AgyEnabled: hostCfg.Drivers.AgyEnabled,
	}

	ctrl := control.NewServer(hostCfg.HostID, st, nil)
	if _, _, err := ctrl.ListenUnix(ctx, hostCfg.SocketPath); err != nil {
		log.Fatalf("listen unix socket %s: %v", hostCfg.SocketPath, err)
	}
	log.Printf("swarmd listening on unix://%s (%d projects)", hostCfg.SocketPath, len(repoCfgs))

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

	tick := func() {
		for _, rc := range repoCfgs {
			if ghClient != nil {
				parts := strings.SplitN(rc.Repo, "/", 2)
				snap, err := ghClient.FetchRepoSnapshot(ctx, parts[0], parts[1])
				if err != nil {
					log.Printf("[%s] sync error: %v", rc.Repo, err)
					continue
				}
				for _, iss := range snap.Issues {
					_ = st.UpsertIssue(ctx, store.Issue{
						ProjectID: rc.Repo,
						Number:    iss.Number,
						State:     "discovered",
						Title:     iss.Title,
						Labels:    iss.Labels,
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
			}
		}
	}

	tick()
	if *once {
		return
	}

	ticker := time.NewTicker(*pollInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			log.Printf("swarmd shutting down cleanly")
			return
		case <-ticker.C:
			tick()
		}
	}
}
