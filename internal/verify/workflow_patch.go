// Package verify implements deterministic post-run checks for swarmd:
//   - .github/workflows/* patch-export fallback (ADR 0010 / C6)
//   - verify.cmd execution with bounded worker retry
//   - authoritative risk_effective computation persisted to SQLite (C3)
//   - structured followup issue & decision filing from .swarm/result.json
package verify

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"

	"github.com/seanoc5/llm-swarm-runner/internal/safegit"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
	"github.com/seanoc5/llm-swarm-runner/internal/ulid"
)

// WorkflowPatchResult describes exported .github/workflows/* changes removed from the pushed commit.
type WorkflowPatchResult struct {
	Files      []string
	PatchPath  string
	DecisionID string
	// PushSHA is the commit to push: the worker's HEAD with the workflow files put
	// back to their base version. It equals the worker's HEAD when none of its
	// commits touched a workflow file.
	PushSHA string
	// Skipped lists uncommitted workflow paths left out of the patch because the
	// path was a symlink, not a regular file, or too large to read safely.
	Skipped []string
}

// maxWorkflowFileBytes bounds an uncommitted workflow file read from the worker's folder.
const maxWorkflowFileBytes = 1 << 20

// ExportWorkflowPatches detects modified, added, or removed files under
// `.github/workflows/` (committed since the base, or edited and left uncommitted
// in the worktree), writes a patch to `<repoRoot>/.swarm/patches/issue-<issueNumber>.patch`,
// builds a commit that is the worker's HEAD without those changes so the branch can
// be pushed without `workflows: write`, and opens a `workflow_patch` Decision in
// SQLite (ADR 0010 / C6). It returns nil when there is nothing to export.
//
// Host git never reads the worker's working folder (#1332). Committed changes come
// from the scratch repository's objects. Uncommitted edits are read by Go code from
// regular files only (no symlink in any path component, size-limited) and stored as
// blobs without filters; they feed the operator's patch but are never pushed. The
// commit is built with a temporary index file and commit-tree: no checkout, and
// neither the worktree nor its branch moves.
func ExportWorkflowPatches(
	ctx context.Context,
	st *store.Store,
	projectID string,
	repoRoot string,
	tree *safegit.Tree,
	sc *safegit.Scratch,
	issueNumber int,
) (*WorkflowPatchResult, error) {
	headWF, err := workflowTree(ctx, sc, sc.Head)
	if err != nil {
		return nil, err
	}
	committed, err := committedWorkflowPaths(ctx, sc)
	if err != nil {
		return nil, err
	}
	overlay, skipped, err := uncommittedWorkflowEdits(ctx, sc, tree.Path, headWF)
	if err != nil {
		return nil, err
	}

	seen := map[string]struct{}{}
	for _, f := range committed {
		seen[f] = struct{}{}
	}
	for f := range overlay {
		seen[f] = struct{}{}
	}
	if len(seen) == 0 {
		return nil, nil
	}
	files := make([]string, 0, len(seen))
	for f := range seen {
		files = append(files, f)
	}
	sort.Strings(files)

	// The tree the operator's patch describes: HEAD plus the uncommitted edits.
	finalTree, err := treeWith(ctx, sc, "final", sc.Head, func(path string) (wfEntry, bool) {
		e, ok := overlay[path]
		return e, ok
	}, overlayPaths(overlay))
	if err != nil {
		return nil, err
	}
	patchArgs := append([]string{"--literal-pathspecs", "diff-tree", "-r", "-p", "--binary", "--no-renames",
		"--no-ext-diff", "--no-textconv", sc.Base, finalTree, "--"}, files...)
	patchBytes, err := sc.Output(ctx, patchArgs...)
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

	// The commit to push: HEAD with each workflow path put back to its base version.
	baseWF, err := workflowTree(ctx, sc, sc.Base)
	if err != nil {
		return nil, err
	}
	restored := map[string]wfEntry{}
	for _, f := range files {
		if e, ok := baseWF[f]; ok {
			restored[f] = e
		} else {
			restored[f] = wfEntry{} // zero entry: remove the path
		}
	}
	strippedTree, err := treeWith(ctx, sc, "stripped", sc.Head, func(path string) (wfEntry, bool) {
		e, ok := restored[path]
		return e, ok
	}, files)
	if err != nil {
		return nil, err
	}
	pushSHA := sc.Head
	headTree, err := sc.Output(ctx, "rev-parse", "--verify", sc.Head+"^{tree}")
	if err != nil {
		return nil, err
	}
	if strippedTree != strings.TrimSpace(string(headTree)) {
		out, err := sc.Output(ctx, "commit-tree", strippedTree, "-p", sc.Head, "-m",
			fmt.Sprintf("swarmd: defer .github/workflows edits for #%d to operator patch", issueNumber))
		if err != nil {
			return nil, fmt.Errorf("verify: commit without workflow edits: %w", err)
		}
		pushSHA = strings.TrimSpace(string(out))
	}

	res := &WorkflowPatchResult{
		Files:     files,
		PatchPath: patchPath,
		PushSHA:   pushSHA,
		Skipped:   skipped,
	}

	if st != nil {
		decID := ulid.New()
		facts, _ := json.Marshal(map[string]any{
			"issue":          issueNumber,
			"workflow_files": files,
			"patch_path":     patchPath,
			"apply_cmd":      fmt.Sprintf("git -C %s apply %s", repoRoot, patchPath),
			"skipped":        skipped,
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

// wfEntry is one tree record: a file mode and blob id. The zero value means "absent".
type wfEntry struct{ Mode, SHA string }

func isWorkflowPath(f string) bool {
	low := strings.ToLower(f)
	return strings.HasPrefix(low, ".github/workflows/") || strings.Contains(low, "/.github/workflows/")
}

// workflowTree lists the workflow-path records of a commit's tree.
func workflowTree(ctx context.Context, sc *safegit.Scratch, commit string) (map[string]wfEntry, error) {
	out, err := sc.Output(ctx, "ls-tree", "-r", "-z", "--full-tree", commit)
	if err != nil {
		return nil, fmt.Errorf("verify: list tree %s: %w", commit, err)
	}
	m := map[string]wfEntry{}
	for _, rec := range strings.Split(string(out), "\x00") {
		meta, path, ok := strings.Cut(rec, "\t") // "<mode> <type> <sha>\t<path>"
		if !ok || !isWorkflowPath(path) {
			continue
		}
		f := strings.Fields(meta)
		if len(f) == 3 {
			m[path] = wfEntry{Mode: f[0], SHA: f[2]}
		}
	}
	return m, nil
}

// committedWorkflowPaths lists workflow paths the worker's commits changed
// relative to the merge base (what `base...HEAD` compares).
func committedWorkflowPaths(ctx context.Context, sc *safegit.Scratch) ([]string, error) {
	out, err := sc.Output(ctx, "diff-tree", "-r", "-z", "--name-only", "--no-renames", "--no-ext-diff", "--no-textconv",
		sc.MergeBase(ctx, sc.Head), sc.Head)
	if err != nil {
		return nil, fmt.Errorf("verify: list committed changes: %w", err)
	}
	var files []string
	for _, f := range strings.Split(string(out), "\x00") {
		if f != "" && isWorkflowPath(f) {
			files = append(files, f)
		}
	}
	return files, nil
}

// uncommittedWorkflowEdits compares the workflow files in the worker's folder
// with HEAD's, reading them in Go. It returns the paths that differ as tree
// records (a zero entry means deleted). Untracked files are looked for under the
// top-level .github/workflows only, as before. Paths it cannot read safely are
// returned in skipped.
func uncommittedWorkflowEdits(ctx context.Context, sc *safegit.Scratch, root string, headWF map[string]wfEntry) (map[string]wfEntry, []string, error) {
	cands := map[string]struct{}{}
	for p, e := range headWF {
		if e.Mode == "100644" || e.Mode == "100755" {
			cands[p] = struct{}{}
		}
	}
	var skipped []string
	for _, p := range walkRegular(root, ".github/workflows", &skipped) {
		cands[p] = struct{}{}
	}
	overlay := map[string]wfEntry{}
	for p := range cands {
		data, mode, exists, err := readWorkflowFile(root, p)
		if err != nil {
			skipped = append(skipped, p+" ("+err.Error()+")")
			continue
		}
		want, inHead := headWF[p]
		if !exists {
			if inHead {
				overlay[p] = wfEntry{}
			}
			continue
		}
		out, err := sc.Run(ctx, data, nil, "hash-object", "-w", "--no-filters", "--stdin")
		if err != nil {
			return nil, nil, fmt.Errorf("verify: store workflow file %s: %w", p, err)
		}
		e := wfEntry{Mode: mode, SHA: strings.TrimSpace(string(out))}
		if inHead && want == e {
			continue
		}
		overlay[p] = e
	}
	sort.Strings(skipped)
	return overlay, skipped, nil
}

func overlayPaths(m map[string]wfEntry) []string {
	out := make([]string, 0, len(m))
	for p := range m {
		out = append(out, p)
	}
	sort.Strings(out)
	return out
}

// treeWith writes a tree equal to commit's with the given paths replaced by what
// pick returns (a zero entry removes the path). It uses a temporary index file in
// the scratch folder: no working folder, no checkout. name keeps parallel builds apart.
func treeWith(ctx context.Context, sc *safegit.Scratch, name, commit string, pick func(string) (wfEntry, bool), paths []string) (string, error) {
	env := []string{"GIT_INDEX_FILE=" + filepath.Join(sc.Dir, "index-"+name)}
	if _, err := sc.Run(ctx, nil, env, "read-tree", commit); err != nil {
		return "", fmt.Errorf("verify: read tree: %w", err)
	}
	var recs bytes.Buffer
	for _, p := range paths {
		e, ok := pick(p)
		if !ok {
			continue
		}
		if e == (wfEntry{}) {
			e = wfEntry{Mode: "0", SHA: strings.Repeat("0", len(commit))}
		}
		fmt.Fprintf(&recs, "%s %s\t%s\x00", e.Mode, e.SHA, p)
	}
	if recs.Len() > 0 {
		if _, err := sc.Run(ctx, recs.Bytes(), env, "update-index", "-z", "--index-info"); err != nil {
			return "", fmt.Errorf("verify: update index: %w", err)
		}
	}
	out, err := sc.Run(ctx, nil, env, "write-tree")
	if err != nil {
		return "", fmt.Errorf("verify: write tree: %w", err)
	}
	return strings.TrimSpace(string(out)), nil
}

var errNotRegular = errors.New("not a regular file or has a symlink in its path")

// readWorkflowFile reads root/rel when every component is a real directory or the
// final regular file (never following a symlink) and it is small enough.
func readWorkflowFile(root, rel string) (data []byte, mode string, exists bool, err error) {
	cur := root
	parts := strings.Split(rel, "/")
	for i, part := range parts {
		cur = filepath.Join(cur, part)
		fi, lerr := os.Lstat(cur)
		if os.IsNotExist(lerr) {
			return nil, "", false, nil
		}
		if lerr != nil {
			return nil, "", false, lerr
		}
		last := i == len(parts)-1
		if fi.Mode()&os.ModeSymlink != 0 || (last && !fi.Mode().IsRegular()) || (!last && !fi.IsDir()) {
			return nil, "", false, errNotRegular
		}
		if last {
			if fi.Size() > maxWorkflowFileBytes {
				return nil, "", false, fmt.Errorf("larger than %d bytes", maxWorkflowFileBytes)
			}
			mode = "100644"
			if fi.Mode()&0o111 != 0 {
				mode = "100755"
			}
		}
	}
	f, err := os.OpenFile(cur, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, "", false, err
	}
	defer f.Close()
	data, err = io.ReadAll(io.LimitReader(f, maxWorkflowFileBytes+1))
	if err != nil {
		return nil, "", false, err
	}
	if len(data) > maxWorkflowFileBytes {
		return nil, "", false, fmt.Errorf("larger than %d bytes", maxWorkflowFileBytes)
	}
	return data, mode, true, nil
}

// walkRegular lists regular files under root/rel without following symlinks;
// symlinks and special files are added to skipped.
func walkRegular(root, rel string, skipped *[]string) []string {
	dir := filepath.Join(root, filepath.FromSlash(rel))
	// Every component down to dir must be a real directory.
	cur := root
	for _, part := range strings.Split(rel, "/") {
		cur = filepath.Join(cur, part)
		if fi, err := os.Lstat(cur); err != nil || !fi.IsDir() {
			if err == nil {
				*skipped = append(*skipped, rel+" ("+errNotRegular.Error()+")")
			}
			return nil
		}
	}
	ents, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var out []string
	for _, e := range ents {
		child := rel + "/" + e.Name()
		switch {
		case e.IsDir():
			out = append(out, walkRegular(root, child, skipped)...)
		case e.Type().IsRegular():
			out = append(out, child)
		default:
			*skipped = append(*skipped, child+" ("+errNotRegular.Error()+")")
		}
	}
	return out
}
