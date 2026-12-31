package verify

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/result"
	"github.com/seanoc5/llm-swarm-runner/internal/safegit"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

func initTempGitRepo(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	runGit := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_AUTHOR_NAME=test", "GIT_AUTHOR_EMAIL=test@example.com",
			"GIT_COMMITTER_NAME=test", "GIT_COMMITTER_EMAIL=test@example.com",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v failed: %v: %s", args, err, out)
		}
	}
	runGit("init", "-b", "main")
	if err := os.WriteFile(filepath.Join(dir, "app.py"), []byte("print('v1')\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit("add", ".")
	runGit("commit", "-m", "initial")
	return dir
}

func TestExportWorkflowPatches_ExportsAndStripsWorkflowFiles(t *testing.T) {
	ctx := context.Background()
	repo := initTempGitRepo(t)

	// Create branch with both normal file edit and .github/workflows/ci.yml addition.
	gitRun := func(args ...string) {
		cmd := exec.Command("git", append([]string{"-C", repo}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_AUTHOR_NAME=test", "GIT_AUTHOR_EMAIL=test@example.com",
			"GIT_COMMITTER_NAME=test", "GIT_COMMITTER_EMAIL=test@example.com",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
	}
	gitRun("checkout", "-b", "fix/issue-42")
	if err := os.WriteFile(filepath.Join(repo, "app.py"), []byte("print('v2')\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	wfDir := filepath.Join(repo, ".github", "workflows")
	if err := os.MkdirAll(wfDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(wfDir, "ci.yml"), []byte("name: CI\non: push\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	gitRun("add", ".")
	gitRun("commit", "-m", "update app and ci")

	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	_ = st.UpsertProject(ctx, store.Project{ID: "seanoc5/demo", LocalPath: repo, ConfigSHA: "sha1"})

	tree, err := safegit.Pin(repo, repo, "main")
	if err != nil {
		t.Fatal(err)
	}
	sc, err := tree.NewScratch(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer sc.Close()
	res, err := ExportWorkflowPatches(ctx, st, "seanoc5/demo", repo, tree, sc, 42)
	if err != nil {
		t.Fatalf("ExportWorkflowPatches: %v", err)
	}
	if res == nil || len(res.Files) != 1 || res.Files[0] != ".github/workflows/ci.yml" {
		t.Fatalf("unexpected patch result: %+v", res)
	}
	patchBytes, err := os.ReadFile(res.PatchPath)
	if err != nil || !strings.Contains(string(patchBytes), "name: CI") {
		t.Fatalf("expected valid patch at %s, err=%v", res.PatchPath, err)
	}

	// The commit to push has no workflow change against main, while app.py remains.
	diffNames, err := sc.Output(ctx, "diff-tree", "-r", "--name-only", sc.Base, res.PushSHA)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(diffNames), ".github/workflows") {
		t.Fatalf("workflow file still present in branch diff: %s", diffNames)
	}
	if !strings.Contains(string(diffNames), "app.py") {
		t.Fatalf("normal app.py change was lost: %s", diffNames)
	}

	// Verify Decision opened in SQLite.
	decs, err := st.ListDecisions(ctx, "open")
	if err != nil || len(decs) != 1 || decs[0].Kind != "workflow_patch" {
		t.Fatalf("expected 1 open workflow_patch decision, got %+v (err=%v)", decs, err)
	}
}

func TestRunVerifyWithRetry_RetriesOnceThenPasses(t *testing.T) {
	calls := 0
	retries := 0
	out, err := RunVerifyWithRetry(
		context.Background(),
		t.TempDir(),
		"pytest",
		5*time.Second,
		1,
		func(_ context.Context, _, _ string) (string, error) {
			calls++
			if calls == 1 {
				return "1 failed", errors.New("exit 1")
			}
			return "all passed", nil
		},
		func(_ context.Context, attempt int, log string) error {
			retries++
			if attempt != 1 || log != "1 failed" {
				t.Errorf("unexpected retry args: attempt=%d log=%q", attempt, log)
			}
			return nil
		},
	)
	if err != nil || !out.Passed || out.Attempts != 2 || retries != 1 {
		t.Fatalf("unexpected verify outcome: %+v retries=%d err=%v", out, retries, err)
	}
}

func TestEvaluateRiskFloor_BumpsMigrationAndLargeDiff(t *testing.T) {
	repo := initTempGitRepo(t)
	gitRun := func(args ...string) {
		cmd := exec.Command("git", append([]string{"-C", repo}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_AUTHOR_NAME=test", "GIT_AUTHOR_EMAIL=test@example.com",
			"GIT_COMMITTER_NAME=test", "GIT_COMMITTER_EMAIL=test@example.com",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
	}
	gitRun("checkout", "-b", "feat/mig")
	migDir := filepath.Join(repo, "db", "migration")
	_ = os.MkdirAll(migDir, 0o755)
	_ = os.WriteFile(filepath.Join(migDir, "V1__init.sql"), []byte("CREATE TABLE t(id int);\n"), 0o644)
	gitRun("add", ".")
	gitRun("commit", "-m", "add migration")

	tree, err := safegit.Pin(repo, repo, "main")
	if err != nil {
		t.Fatal(err)
	}
	sc, err := tree.NewScratch(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer sc.Close()
	eval, err := EvaluateRiskFloor(context.Background(), sc, sc.Head, result.RiskLow, 300)
	if err != nil {
		t.Fatalf("EvaluateRiskFloor: %v", err)
	}
	if eval.EffectiveRisk != result.RiskHigh {
		t.Fatalf("EffectiveRisk = %q, want high (reasons=%v)", eval.EffectiveRisk, eval.Reasons)
	}
}
