package main

import (
	"bytes"
	"context"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/driver"
	"github.com/seanoc5/llm-swarm-runner/internal/fsm"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

func TestApplyHostProjectOverrides(t *testing.T) {
	rc := &config.RepoConfig{Repo: "o/r"}
	ref := config.ProjectRef{
		ExtraMounts: []config.ExtraMount{{Path: "/data", Mode: "ro"}},
		EnvAllow:    []string{"FAND_DB_URL"},
	}
	applyHostProjectOverrides(rc, ref, []string{"/var/lib/swarmd/swarm.db"})
	if len(rc.ExtraMounts) != 1 || rc.ExtraMounts[0].Path != "/data" || !slices.Equal(rc.EnvAllow, ref.EnvAllow) {
		t.Fatalf("host.yml settings not copied: %+v %v", rc.ExtraMounts, rc.EnvAllow)
	}
	if !slices.Equal(rc.ProtectedPaths, []string{"/var/lib/swarmd/swarm.db"}) {
		t.Fatalf("protected paths not carried to the repo config: %v", rc.ProtectedPaths)
	}
}

func TestWarnMissingEnvNamesVariableNotValue(t *testing.T) {
	t.Setenv("SWARM_1311_SET", "hunter2-secret")
	rc := &config.RepoConfig{Repo: "o/r", EnvAllow: []string{"SWARM_1311_SET", "SWARM_1311_UNSET_XYZ"}}
	var buf bytes.Buffer
	warnMissingEnv(&buf, rc)
	out := buf.String()
	if !strings.Contains(out, "SWARM_1311_UNSET_XYZ") {
		t.Errorf("warning must name the missing variable: %q", out)
	}
	if strings.Contains(out, "SWARM_1311_SET ") || strings.Contains(out, "hunter2") {
		t.Errorf("must not mention set variables or values: %q", out)
	}
}

// A launched worker's RunSpec (what the driver turns into docker run args) carries the
// repo config's extra_mounts and env_allow.
func TestDispatcher_PassesExtraMountsAndEnvToDriver(t *testing.T) {
	ctx := context.Background()
	repo := initGitRepo(t)
	tmp := t.TempDir()
	st, err := store.Open(filepath.Join(tmp, "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	mountDir := t.TempDir()
	rc := &config.RepoConfig{
		Repo:           "seanoc5/publicdocs-harvest-py",
		LocalPath:      repo,
		DefaultBranch:  "main",
		Driver:         config.DriverClaude,
		ResourceWeight: 0.5,
		MaxWorkers:     2,
		Sandbox:        config.SandboxConfig{Profile: config.SandboxNoDooD, Image: "img", CPUs: 2, Memory: "4g"},
		Verify:         config.VerifyConfig{Cmd: "true", TimeoutSecs: 10},
		Queue:          config.QueueConfig{OwnerLabels: []string{"sean"}, FollowupDailyCap: 5},
		Governance:     config.GovernanceConfig{RiskFloor: config.RiskFloorConfig{MaxLines: 300}},
	}
	applyHostProjectOverrides(rc, config.ProjectRef{
		ExtraMounts: []config.ExtraMount{{Path: mountDir, Mode: "ro"}},
		EnvAllow:    []string{"FAND_DB_URL"},
	}, nil)
	_ = st.UpsertProject(ctx, store.Project{ID: rc.Repo, LocalPath: repo, ConfigSHA: "c1"})
	iss := store.Issue{ProjectID: rc.Repo, Number: 9, State: "eligible", Title: "t", Labels: []string{"sean"}}
	_ = st.UpsertIssue(ctx, iss)

	var got driver.RunSpec
	drv := &stubDriver{fn: func(_ context.Context, spec driver.RunSpec) driver.RunResult {
		got = spec
		return driver.RunResult{ExitCode: 1}
	}}
	sched := &fsm.Scheduler{
		Cfg:   config.AdmissionConfig{MaxWeight: 4.0},
		Probe: func() (fsm.HostMetrics, error) { return fsm.HostMetrics{Load1: 1, MemAvailMB: 32000, NumCPU: 16}, nil },
	}
	disp := NewDispatcher(st, sched, drv, stubToken{}, &stubGHOps{}, filepath.Join(tmp, "wt"), filepath.Join(tmp, "logs"), "prompt")
	disp.VerifyRunner = func(_ context.Context, _, _ string) (string, error) { return "ok", nil }
	disp.SkipPush = true

	if launched, reason := disp.DispatchManual(ctx, rc, iss, false, map[int]bool{}); !launched {
		t.Fatalf("worker not launched: %q", reason)
	}
	disp.Wait()
	if len(got.ExtraMounts) != 1 || got.ExtraMounts[0].Path != mountDir {
		t.Errorf("RunSpec.ExtraMounts = %+v", got.ExtraMounts)
	}
	if !slices.Equal(got.PassEnv, []string{"FAND_DB_URL"}) {
		t.Errorf("RunSpec.PassEnv = %v", got.PassEnv)
	}
}
