// Package verify implements deterministic post-run checks for swarmd:
//   - .github/workflows/* patch-export fallback (ADR 0010 / C6)
//   - verify.cmd execution with bounded worker retry
//   - authoritative risk_effective computation persisted to SQLite (C3)
//   - structured followup issue & decision filing from .swarm/result.json
package verify

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/seanoc5/llm-swarm-runner/internal/safegit"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
	"github.com/seanoc5/llm-swarm-runner/internal/ulid"
)

// WorkflowPatchResult describes exported .github/workflows/* changes removed from the worker branch.
type WorkflowPatchResult struct {
	Files      []string
	PatchPath  string
	DecisionID string
}

// ExportWorkflowPatches detects any modified, added, or untracked files under
// `.github/workflows/` (relative to baseRef or in the working tree), writes a
// unified patch to `<repoRoot>/.swarm/patches/issue-<issueNumber>.patch`, strips
// those workflow paths from the worktree so the branch can be pushed without
// `workflows: write`, and opens a `workflow_patch` Decision in SQLite (ADR 0010 / C6).
func ExportWorkflowPatches(
	ctx context.Context,
	st *store.Store,
	projectID string,
	repoRoot string,
	tree *safegit.Tree,
	baseRef string,
	issueNumber int,
) (*WorkflowPatchResult, error) {
	files, err := detectWorkflowFiles(ctx, tree, baseRef)
	if err != nil {
		return nil, err
	}
	if len(files) == 0 {
		return nil, nil
	}

	// Stage any untracked workflow files temporarily with intent-to-add so `git diff` captures them.
	for _, f := range files {
		_ = tree.Command(ctx, "add", "-N", "--", f).Run()
	}

	diffArgs := []string{"diff", "--no-ext-diff", baseRef, "--"}
	diffArgs = append(diffArgs, files...)
	patchBytes, err := tree.Command(ctx, diffArgs...).Output()
	if err != nil {
		return nil, fmt.Errorf("verify: export workflow diff: %w", err)
	}
	if len(patchBytes) == 0 {
		return nil, nil
	}

	patchDir := filepath.Join(repoRoot, ".swarm", "patches")
	if err := os.MkdirAll(patchDir, 0o755); err != nil {
		return nil, fmt.Errorf("verify: mkdir patches dir: %w", err)
	}
	patchPath := filepath.Join(patchDir, fmt.Sprintf("issue-%d.patch", issueNumber))
	if err := os.WriteFile(patchPath, patchBytes, 0o644); err != nil {
		return nil, fmt.Errorf("verify: write patch %s: %w", patchPath, err)
	}

	// Restore workflow paths in the worktree to baseRef so pushes never touch .github/workflows/.
	for _, f := range files {
		// Check if file existed in baseRef.
		if err := tree.Command(ctx, "cat-file", "-e", baseRef+":"+f).Run(); err == nil {
			_ = tree.Command(ctx, "checkout", baseRef, "--", f).Run()
		} else {
			_ = tree.Command(ctx, "rm", "-f", "--ignore-unmatch", "--", f).Run()
			_ = os.Remove(filepath.Join(tree.Path, f))
		}
	}

	// If workflow edits were already committed on the branch relative to baseRef, commit the revert
	// cleanly so the branch HEAD contains zero diff against baseRef under .github/workflows/.
	statusOut, _ := tree.Command(ctx, "status", "--porcelain", "--", ".github/workflows").Output()
	if strings.TrimSpace(string(statusOut)) != "" {
		_ = tree.Command(ctx, "add", "-A", "--", ".github/workflows").Run()
		_ = tree.Command(ctx, "commit", "-m",
			fmt.Sprintf("swarmd: defer .github/workflows edits for #%d to operator patch", issueNumber)).Run()
	}

	res := &WorkflowPatchResult{
		Files:     files,
		PatchPath: patchPath,
	}

	if st != nil {
		decID := ulid.New()
		facts, _ := json.Marshal(map[string]any{
			"issue":          issueNumber,
			"workflow_files": files,
			"patch_path":     patchPath,
			"apply_cmd":      fmt.Sprintf("git -C %s apply %s", repoRoot, patchPath),
			"reason":         "GitHub App permanently omits workflows: write (ADR 0010 / C6); operator must apply under human credentials.",
		})
		dec := store.Decision{
			ID:        decID,
			ProjectID: projectID,
			Kind:      "workflow_patch",
			RefType:   "issue",
			RefID:     fmt.Sprintf("%d", issueNumber),
			FactsJSON: string(facts),
			Options: []store.DecisionOption{
				{Key: "applied", CommandType: "ack_workflow_patch"},
				{Key: "dismiss", CommandType: "dismiss_decision"},
			},
		}
		if err := st.OpenDecision(ctx, dec); err != nil {
			return nil, fmt.Errorf("verify: open workflow_patch decision: %w", err)
		}
		res.DecisionID = decID
	}

	return res, nil
}

func detectWorkflowFiles(ctx context.Context, tree *safegit.Tree, baseRef string) ([]string, error) {
	seen := make(map[string]struct{})
	addLines := func(raw []byte) {
		for _, line := range strings.Split(string(raw), "\n") {
			f := strings.TrimSpace(line)
			if f == "" {
				continue
			}
			low := strings.ToLower(f)
			if strings.HasPrefix(low, ".github/workflows/") || strings.Contains(low, "/.github/workflows/") {
				seen[f] = struct{}{}
			}
		}
	}

	// 1. Committed changes relative to baseRef.
	if out, err := tree.Command(ctx, "diff", "--name-only", baseRef+"...HEAD").Output(); err == nil {
		addLines(out)
	}
	// 2. Staged + unstaged tracked changes.
	if out, err := tree.Command(ctx, "diff", "--name-only", "HEAD").Output(); err == nil {
		addLines(out)
	}
	// 3. Untracked files under .github/workflows/.
	if out, err := tree.Command(ctx, "ls-files", "--others", "--exclude-standard", ".github/workflows").Output(); err == nil {
		addLines(out)
	}

	out := make([]string, 0, len(seen))
	for f := range seen {
		out = append(out, f)
	}
	return out, nil
}
