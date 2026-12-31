package safegit

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	pathpkg "path"
	"path/filepath"
	"strings"
)

// CheckNested refuses a worktree that carries a nested repository the host
// would otherwise add, check out, commit or push (#1332).
//
// A nested repository has its own .git/config and attributes, so git starts a
// child process inside it (diff, status) or records it (add). Args already stops
// diff/status from entering one; this check stops the result from being used at
// all. It returns an error naming the path when:
//   - the index or HEAD holds a gitlink (mode 160000) the base ref does not hold
//     with the same commit (the worker added or moved one);
//   - a gitlink the base does hold has a `.git` on disk that is not a pointer
//     file into this repository's own modules folder (a swapped-in repository);
//   - an untracked, non-ignored directory holds a `.git` (host `add -A` would
//     record it).
//
// Every lookup uses ls-tree / ls-files, which read objects and the index and
// never enter a nested repository. A repository whose base already has submodules
// passes while they are unchanged.
func (t *Tree) CheckNested(ctx context.Context) error {
	if err := t.Check(); err != nil {
		return err
	}
	if t.Base == "" {
		return fmt.Errorf("worktree %s: no base ref pinned, cannot compare nested repositories", t.Path)
	}
	baseOut, err := t.output(ctx, "ls-tree", "-r", "-z", t.Base)
	if err != nil {
		return fmt.Errorf("worktree %s: list base %s: %w", t.Path, t.Base, err)
	}
	headOut, err := t.output(ctx, "ls-tree", "-r", "-z", "HEAD")
	if err != nil {
		return fmt.Errorf("worktree %s: list HEAD: %w", t.Path, err)
	}
	idxOut, err := t.output(ctx, "ls-files", "-s", "-z")
	if err != nil {
		return fmt.Errorf("worktree %s: list index: %w", t.Path, err)
	}
	base := parseGitlinks(baseOut, 2) // "<mode> <type> <sha>\t<path>"
	for where, set := range map[string]map[string]string{
		"HEAD":  parseGitlinks(headOut, 2),
		"index": parseGitlinks(idxOut, 1), // "<mode> <sha> <stage>\t<path>"
	} {
		for path, sha := range set {
			if want, ok := base[path]; !ok || want != sha {
				return fmt.Errorf("worktree %s: the worker added or changed a nested repository (gitlink) at %s in %s; refusing its result",
					t.Path, path, where)
			}
			if err := t.checkSubmoduleGit(path); err != nil {
				return err
			}
		}
	}

	out, err := t.output(ctx, "ls-files", "--others", "--exclude-standard", "-z")
	if err != nil {
		return fmt.Errorf("worktree %s: list untracked files: %w", t.Path, err)
	}
	// Git lists a nested repository as "dir/"; walking each entry and its parent
	// directories also catches a git that lists the files inside instead.
	seen := map[string]bool{}
	for _, rec := range bytes.Split(out, []byte{0}) {
		for d := strings.TrimSuffix(string(rec), "/"); d != "" && d != "." && d != "/"; d = pathpkg.Dir(d) {
			if seen[d] {
				break
			}
			seen[d] = true
			if _, err := os.Lstat(filepath.Join(t.Path, filepath.FromSlash(d), ".git")); err == nil {
				return fmt.Errorf("worktree %s: untracked nested repository at %s (has its own .git); refusing its result", t.Path, d)
			}
		}
	}
	return nil
}

// checkSubmoduleGit verifies a base-tracked submodule's on-disk .git still
// points into this repository's modules folder, not at a folder the worker made.
func (t *Tree) checkSubmoduleGit(path string) error {
	dot := filepath.Join(t.Path, filepath.FromSlash(path), ".git")
	st, err := os.Lstat(dot)
	if os.IsNotExist(err) {
		return nil // submodule not checked out
	}
	if err != nil {
		return fmt.Errorf("worktree %s: stat %s: %w", t.Path, dot, err)
	}
	bad := func(why string) error {
		return fmt.Errorf("worktree %s: submodule %s: .git %s; refusing its result", t.Path, path, why)
	}
	if !st.Mode().IsRegular() {
		return bad("is not a gitdir pointer file")
	}
	data, err := os.ReadFile(dot)
	if err != nil {
		return fmt.Errorf("worktree %s: read %s: %w", t.Path, dot, err)
	}
	target, ok := strings.CutPrefix(strings.TrimSpace(string(data)), "gitdir:")
	if !ok {
		return bad("is not a gitdir pointer")
	}
	dir := realOrClean(absFrom(filepath.Dir(dot), strings.TrimSpace(target)))
	for _, root := range []string{
		filepath.Join(realOrClean(t.CommonDir), "modules"),
		filepath.Join(realOrClean(t.GitDir), "modules"),
	} {
		if strings.HasPrefix(dir, root+string(filepath.Separator)) {
			return nil
		}
	}
	return bad("points at " + dir + ", outside this repository's modules folder")
}

func realOrClean(p string) string {
	if r, err := filepath.EvalSymlinks(p); err == nil {
		return r
	}
	return filepath.Clean(p)
}

// output runs git on the pinned folders without the refusal check.
func (t *Tree) output(ctx context.Context, args ...string) ([]byte, error) {
	out, err := t.build(ctx, args...).Output()
	if ee, ok := err.(*exec.ExitError); ok && len(ee.Stderr) > 0 {
		err = fmt.Errorf("%w: %s", err, strings.TrimSpace(string(ee.Stderr)))
	}
	return out, err
}

// parseGitlinks returns path -> commit for every mode-160000 record in
// NUL-separated ls-tree / ls-files -s output; shaField is the sha's index among
// the whitespace fields before the tab.
func parseGitlinks(out []byte, shaField int) map[string]string {
	m := map[string]string{}
	for _, rec := range bytes.Split(out, []byte{0}) {
		meta, path, ok := bytes.Cut(rec, []byte{'\t'})
		if !ok {
			continue
		}
		f := strings.Fields(string(meta))
		if len(f) > shaField && f[0] == "160000" {
			m[string(path)] = f[shaField]
		}
	}
	return m
}
