package fsm

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

type fakeBridge struct {
	migErr      error
	reviewOut   ReviewOutcome
	reviewErr   error
	diff        string
	mergeCalls  int
	reapCalls   int
	deployCalls int
}

func (f *fakeBridge) CheckMigration(_ context.Context, _ string, _ int) error { return f.migErr }
func (f *fakeBridge) RunReview(_ context.Context, _ string, _ int) (ReviewOutcome, error) {
	return f.reviewOut, f.reviewErr
}
func (f *fakeBridge) FetchPRDiff(_ context.Context, _ string, _ int) (string, error) {
	return f.diff, nil
}
func (f *fakeBridge) MergePR(_ context.Context, _ string, _ int, _ string, _ string) error {
	f.mergeCalls++
	return nil
}
func (f *fakeBridge) ReapWorktree(_ context.Context, _ string, _ int) error {
	f.reapCalls++
	return nil
}
func (f *fakeBridge) DeployDev(_ context.Context, _, _, _ string) error {
	f.deployCalls++
	return nil
}

type staticSanity struct{ v SanityVerdict }

func (s staticSanity) Check(_ context.Context, _ SanityInput) SanityVerdict { return s.v }

func newTestStore(t *testing.T) *store.Store {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	_ = st.UpsertProject(context.Background(), store.Project{
		ID:        "seanoc5/publicdocs-harvest-py",
		LocalPath: "/tmp/publicdocs",
		ConfigSHA: "sha1",
	})
	return st
}

func TestFSM_LowRiskHappyPathWithGate6SanityCheck(t *testing.T) {
	ctx := context.Background()
	st := newTestStore(t)
	br := &fakeBridge{diff: "+fix typo\n"}
	eng := &Engine{
		Store:      st,
		Bridge:     br,
		Sanity:     staticSanity{v: SanityVerdict{SafeForLowAutomerge: true}},
		AgyEnabled: false,
	}
	cfg := &config.RepoConfig{
		Repo:       "seanoc5/publicdocs-harvest-py",
		LocalPath:  "/tmp/publicdocs",
		Governance: config.GovernanceConfig{Automerge: config.AutomergeConfig{Low: true}, MigrationGate: true},
	}

	pr := store.PullRequest{
		ProjectID:     cfg.Repo,
		Number:        10,
		IssueNumber:   5,
		HeadSHA:       "sha10",
		BaseBranch:    "main",
		Mergeable:     "MERGEABLE",
		CIState:       "GREEN",
		RiskClaimed:   "low",
		RiskEffective: "low",
		FSMState:      "ci_wait",
	}
	_ = st.UpsertPullRequest(ctx, pr)

	var err error
	pr, err = eng.StepPR(ctx, cfg, pr, `{}`)
	if err != nil || pr.FSMState != "sanity_check" {
		t.Fatalf("step 1 got (%s, %v), want sanity_check", pr.FSMState, err)
	}
	pr, err = eng.StepPR(ctx, cfg, pr, `{}`)
	if err != nil || pr.FSMState != "merge_gate" {
		t.Fatalf("step 2 got (%s, %v), want merge_gate", pr.FSMState, err)
	}
	pr, err = eng.StepPR(ctx, cfg, pr, `{}`)
	if err != nil || pr.FSMState != "merged" {
		t.Fatalf("step 3 got (%s, %v), want merged", pr.FSMState, err)
	}
	if br.mergeCalls != 1 || br.reapCalls != 1 {
		t.Fatalf("expected 1 merge + 1 reap, got merge=%d reap=%d", br.mergeCalls, br.reapCalls)
	}
}

func TestFSM_Gate6SanityCheckFailsClosedToHumanDecision(t *testing.T) {
	ctx := context.Background()
	st := newTestStore(t)
	br := &fakeBridge{diff: "+DROP TABLE users;\n"}

	// Test real ClaudeSanityChecker failing closed on runner error.
	checker := &ClaudeSanityChecker{
		Cfg: config.SanityCheckConfig{Model: "claude-haiku-4-5", TimeoutSecs: 5},
		RunPrompt: func(_ context.Context, _ string, _ float64, _ string) (string, error) {
			return "", errors.New("API timeout")
		},
	}
	eng := &Engine{Store: st, Bridge: br, Sanity: checker, AgyEnabled: false}
	cfg := &config.RepoConfig{
		Repo:       "seanoc5/publicdocs-harvest-py",
		LocalPath:  "/tmp/publicdocs",
		Governance: config.GovernanceConfig{Automerge: config.AutomergeConfig{Low: true}},
	}
	pr := store.PullRequest{
		ProjectID:     cfg.Repo,
		Number:        11,
		HeadSHA:       "sha11",
		BaseBranch:    "main",
		Mergeable:     "MERGEABLE",
		CIState:       "GREEN",
		RiskEffective: "low",
		FSMState:      "sanity_check",
	}
	_ = st.UpsertPullRequest(ctx, pr)

	pr, err := eng.StepPR(ctx, cfg, pr, `{}`)
	if err != nil || pr.FSMState != "needs_human" {
		t.Fatalf("expected needs_human on sanity error, got (%s, %v)", pr.FSMState, err)
	}
	if br.mergeCalls != 0 {
		t.Fatalf("must NEVER merge when Gate 6 fails closed")
	}
	decs, _ := st.ListDecisions(ctx, "open")
	if len(decs) != 1 || decs[0].PinnedSHA != "sha11" {
		t.Fatalf("expected 1 pinned decision, got %+v", decs)
	}
}

func TestFSM_C4ForcesHighRiskToHumanInPhases1And2(t *testing.T) {
	ctx := context.Background()
	st := newTestStore(t)
	br := &fakeBridge{}
	eng := &Engine{Store: st, Bridge: br, AgyEnabled: false}
	cfg := &config.RepoConfig{
		Repo: "seanoc5/publicdocs-harvest-py",
		// Even if someone forces High=true in memory, EffectiveAutomergeHigh(false) blocks it.
		Governance: config.GovernanceConfig{Automerge: config.AutomergeConfig{High: true}},
	}
	pr := store.PullRequest{
		ProjectID:     cfg.Repo,
		Number:        12,
		HeadSHA:       "sha12",
		BaseBranch:    "main",
		Mergeable:     "MERGEABLE",
		CIState:       "GREEN",
		RiskEffective: "high",
		FSMState:      "ci_wait",
	}
	_ = st.UpsertPullRequest(ctx, pr)

	pr, err := eng.StepPR(ctx, cfg, pr, `{}`)
	if err != nil || pr.FSMState != "needs_human" {
		t.Fatalf("C4 violation: red PR in Phase 1-2 must route to needs_human, got (%s, %v)", pr.FSMState, err)
	}
}

func TestScheduler_WeightedAdmissionAndDAGDependencies(t *testing.T) {
	sched := &Scheduler{
		Cfg: config.AdmissionConfig{
			MaxWeight:        4.0,
			MaxLoad1:         "20",
			MinMemAvailMB:    8192,
			SpawnStaggerSecs: 30,
		},
		Probe: func() (HostMetrics, error) {
			return HostMetrics{Load1: 2.0, MemAvailMB: 32000, NumCPU: 16}, nil
		},
	}
	now := time.Date(2026, 12, 28, 12, 0, 0, 0, time.UTC)
	baseState := AdmissionState{
		ActiveWeight:     2.0,
		ActivePerProject: map[string]int{"repo-a": 1},
		LastSpawnAt:      now.Add(-time.Minute),
		ClosedIssues:     map[int]bool{1: true},
	}

	ok, reason := sched.CanAdmit(now, SpawnCandidate{ProjectID: "repo-a", IssueNumber: 2, ResourceWeight: 2.0, MaxWorkers: 2, DependsOn: []int{1}}, baseState)
	if !ok {
		t.Fatalf("expected admission allowed, got rejected: %s", reason)
	}

	// Exceeds host max_weight (2.0 + 2.5 > 4.0)
	ok, reason = sched.CanAdmit(now, SpawnCandidate{ProjectID: "repo-b", IssueNumber: 3, ResourceWeight: 2.5, MaxWorkers: 2}, baseState)
	if ok || reason == "" {
		t.Fatalf("expected weight rejection")
	}

	// Unmet DAG dependency (#99 not closed)
	ok, reason = sched.CanAdmit(now, SpawnCandidate{ProjectID: "repo-a", IssueNumber: 4, ResourceWeight: 1.0, MaxWorkers: 2, DependsOn: []int{99}}, baseState)
	if ok || reason != "waiting_dependency:#99" {
		t.Fatalf("expected waiting_dependency:#99, got (%v, %q)", ok, reason)
	}
}

func TestScheduler_ManualBypassesNightlyWindowAndStagger(t *testing.T) {
	sched := &Scheduler{
		Cfg: config.AdmissionConfig{
			MaxWeight:         4.0,
			MaxLoad1:          "20",
			MinMemAvailMB:     8192,
			SpawnStaggerSecs:  60,
			NightlyTestWindow: "02:05-06:00",
		},
		Probe: func() (HostMetrics, error) {
			return HostMetrics{Load1: 1.0, MemAvailMB: 32000, NumCPU: 16}, nil
		},
	}
	now := time.Date(2026, 12, 29, 3, 15, 0, 0, time.Local)
	state := AdmissionState{
		ActiveWeight:     0,
		ActivePerProject: map[string]int{},
		LastSpawnAt:      now.Add(-5 * time.Second), // within 60s stagger
	}

	// Automated dispatch blocked by stagger/nightly window
	if ok, reason := sched.CanAdmit(now, SpawnCandidate{ProjectID: "repo-a", IssueNumber: 73, ResourceWeight: 0.5, MaxWorkers: 2}, state); ok || reason == "" {
		t.Fatalf("expected automated dispatch to be blocked, got (%v, %q)", ok, reason)
	}

	// Manual human-initiated run (`swarm run` / UI Run) bypasses both stagger and nightly_test_window
	if ok, reason := sched.CanAdmit(now, SpawnCandidate{ProjectID: "repo-a", IssueNumber: 73, ResourceWeight: 0.5, MaxWorkers: 2, Manual: true}, state); !ok {
		t.Fatalf("expected manual run admitted during nightly window/stagger, got rejected: %s", reason)
	}
}
