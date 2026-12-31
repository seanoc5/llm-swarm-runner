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

	res, err := ExportWorkflowPatches(ctx, st, "seanoc5/demo", repo, repo, "main", 42)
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

	// Verify .github/workflows/ci.yml is gone from the branch diff, while app.py remains!
	diffNames, err := exec.Command("git", "-C", repo, "diff", "--name-only", "main...HEAD").Output()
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

	eval, err := EvaluateRiskFloor(context.Background(), repo, "main", result.RiskLow, 300)
	if err != nil {
		t.Fatalf("EvaluateRiskFloor: %v", err)
	}
	if eval.EffectiveRisk != result.RiskHigh {
		t.Fatalf("EffectiveRisk = %q, want high (reasons=%v)", eval.EffectiveRisk, eval.Reasons)
	}
}

// A local base behind origin, with an upstream workflow change the worker merged in, must
// not look like the worker's own workflow edit when compared with origin/<base> (issue #1321).
func TestExportWorkflowPatches_UpstreamWorkflowChangeMergedByWorker(t *testing.T) {
	ctx := context.Background()
	root := t.TempDir()
	run := func(dir string, args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@example.com",
			"GIT_COMMITTER_NAME=t", "GIT_COMMITTER_EMAIL=t@example.com")
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}
	write := func(dir, rel, body string) {
		t.Helper()
		p := filepath.Join(dir, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	origin := filepath.Join(root, "origin.git")
	run(root, "init", "--bare", "-b", "main", origin)
	repo := filepath.Join(root, "repo")
	run(root, "init", "-b", "main", repo)
	run(repo, "remote", "add", "origin", origin)
	write(repo, "app.py", "v1\n")
	write(repo, ".github/workflows/ci.yml", "name: CI\n")
	run(repo, "add", ".")
	run(repo, "commit", "-m", "initial")
	run(repo, "push", "origin", "main")

	// Worker branch with its own non-workflow change.
	run(repo, "checkout", "-b", "fix/issue-7")
	write(repo, "app.py", "v2\n")
	run(repo, "commit", "-am", "worker change")

	// Upstream changes the workflow; the local main is never updated.
	other := filepath.Join(root, "other")
	run(root, "clone", origin, other)
	write(other, ".github/workflows/ci.yml", "name: CI\non: push\n")
	run(other, "commit", "-am", "upstream workflow")
	run(other, "push", "origin", "main")

	// The repair worker fetches and merges origin/main.
	run(repo, "fetch", "origin", "main")
	run(repo, "merge", "--no-edit", "origin/main")
	head := run(repo, "rev-parse", "HEAD")

	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	_ = st.UpsertProject(ctx, store.Project{ID: "seanoc5/demo", LocalPath: repo, ConfigSHA: "sha1"})

	res, err := ExportWorkflowPatches(ctx, st, "seanoc5/demo", repo, repo, "origin/main", 7)
	if err != nil {
		t.Fatalf("ExportWorkflowPatches: %v", err)
	}
	if res != nil {
		t.Fatalf("upstream workflow change was treated as the worker's: %+v", res)
	}
	if got := run(repo, "rev-parse", "HEAD"); got != head {
		t.Errorf("a revert commit was added: HEAD %s -> %s", head, got)
	}
	if body, _ := os.ReadFile(filepath.Join(repo, ".github/workflows/ci.yml")); !strings.Contains(string(body), "on: push") {
		t.Errorf("upstream workflow content was reverted: %q", body)
	}
	if decs, err := st.ListDecisions(ctx, "open"); err != nil || len(decs) != 0 {
		t.Errorf("expected no workflow_patch decision, got %+v (err=%v)", decs, err)
	}
}
