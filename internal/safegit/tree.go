package safegit

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Tree is a worker worktree whose git locations were resolved once, before the
// worker started (#1332).
//
// A worktree's `.git` file, and the `commondir` / `gitdir` files in its admin
// folder, say where git finds the repository. A worker that can rewrite them can
// point host-side git at a folder it built itself, whose config may define
// filter.<x>.clean (or diff textconv) programs that `-c` overrides cannot name.
// So after the worker runs, the host never asks the worktree where its git
// folder is: Command passes the pinned GIT_DIR / GIT_COMMON_DIR / GIT_WORK_TREE,
// and Check refuses a worktree whose pointer files no longer match what Pin saw.
type Tree struct {
	Path      string // absolute worktree path
	GitDir    string // this worktree's admin folder (GIT_DIR)
	CommonDir string // shared git folder (GIT_COMMON_DIR)

	// snapshots of the pointer files at Pin time; has* is false when the file did not exist
	gitFile   []byte // Path/.git when it is a file (linked worktree)
	linked    bool
	commondir []byte // GitDir/commondir
	hasCommon bool
	gitdir    []byte // GitDir/gitdir
	hasGitdir bool
}

// Pin resolves worktree's git folders by reading the pointer files directly (no
// git process, so no repository config is consulted) and snapshots them. Call it
// before the worker starts. A worktree whose `.git` is a directory (a plain
// checkout) pins that directory.
func Pin(worktree string) (*Tree, error) {
	abs, err := filepath.Abs(worktree)
	if err != nil {
		return nil, fmt.Errorf("safegit: pin %s: %w", worktree, err)
	}
	t := &Tree{Path: abs}
	dotGit := filepath.Join(abs, ".git")
	st, err := os.Lstat(dotGit)
	if err != nil {
		return nil, fmt.Errorf("safegit: pin %s: %w", abs, err)
	}
	switch {
	case st.IsDir():
		t.GitDir, t.CommonDir = dotGit, dotGit
		return t, nil
	case !st.Mode().IsRegular():
		return nil, fmt.Errorf("safegit: pin %s: .git is neither a file nor a directory", abs)
	}
	t.linked = true
	if t.gitFile, err = os.ReadFile(dotGit); err != nil {
		return nil, fmt.Errorf("safegit: pin %s: %w", abs, err)
	}
	line := strings.TrimSpace(string(t.gitFile))
	target, ok := strings.CutPrefix(line, "gitdir:")
	if !ok || strings.TrimSpace(target) == "" {
		return nil, fmt.Errorf("safegit: pin %s: .git file is not a gitdir pointer", abs)
	}
	t.GitDir = absFrom(abs, strings.TrimSpace(target))
	t.CommonDir = t.GitDir
	if t.commondir, t.hasCommon, err = readOptional(filepath.Join(t.GitDir, "commondir")); err != nil {
		return nil, fmt.Errorf("safegit: pin %s: %w", abs, err)
	}
	if t.hasCommon {
		t.CommonDir = absFrom(t.GitDir, strings.TrimSpace(string(t.commondir)))
	}
	if t.gitdir, t.hasGitdir, err = readOptional(filepath.Join(t.GitDir, "gitdir")); err != nil {
		return nil, fmt.Errorf("safegit: pin %s: %w", abs, err)
	}
	return t, nil
}

// Check returns an error naming what changed when the worktree's `.git` file,
// or its admin folder's `commondir` / `gitdir` file, no longer matches the
// snapshot taken by Pin. Run it once the worker has stopped; Command also runs
// it, so a missed call still fails closed.
func (t *Tree) Check() error {
	dotGit := filepath.Join(t.Path, ".git")
	st, err := os.Lstat(dotGit)
	if err != nil {
		return fmt.Errorf("worktree %s: .git is gone: %w", t.Path, err)
	}
	if !t.linked {
		if !st.IsDir() {
			return fmt.Errorf("worktree %s: .git was a directory and is now not", t.Path)
		}
		return nil
	}
	if !st.Mode().IsRegular() {
		return fmt.Errorf("worktree %s: .git is no longer a regular file", t.Path)
	}
	now, err := os.ReadFile(dotGit)
	if err != nil {
		return fmt.Errorf("worktree %s: read .git: %w", t.Path, err)
	}
	if !bytes.Equal(now, t.gitFile) {
		return changed(t.Path, ".git file", t.gitFile, now)
	}
	for _, f := range []struct {
		name string
		was  []byte
		had  bool
	}{
		{"commondir", t.commondir, t.hasCommon},
		{"gitdir", t.gitdir, t.hasGitdir},
	} {
		now, has, err := readOptional(filepath.Join(t.GitDir, f.name))
		if err != nil {
			return fmt.Errorf("worktree %s: read %s: %w", t.Path, f.name, err)
		}
		if has != f.had || !bytes.Equal(now, f.was) {
			return changed(t.Path, f.name+" file in "+t.GitDir, f.was, now)
		}
	}
	return nil
}

// Command is the pinned equivalent of the package-level Command: it runs git in
// the worktree against the pinned folders, with Args' overrides, and with any
// repository-locating variables inherited from swarmd's environment removed. If
// Check fails the returned command refuses to start, with that error.
func (t *Tree) Command(ctx context.Context, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, "git", Args(args...)...)
	cmd.Dir = t.Path
	cmd.Env = append(cleanEnv(os.Environ()),
		"GIT_DIR="+t.GitDir,
		"GIT_COMMON_DIR="+t.CommonDir,
		"GIT_WORK_TREE="+t.Path,
	)
	if err := t.Check(); err != nil {
		cmd.Err = err
	}
	return cmd
}

func absFrom(base, p string) string {
	if !filepath.IsAbs(p) {
		p = filepath.Join(base, p)
	}
	return filepath.Clean(p)
}

func readOptional(path string) (data []byte, exists bool, err error) {
	data, err = os.ReadFile(path)
	if os.IsNotExist(err) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	return data, true, nil
}

func changed(path, what string, was, now []byte) error {
	return fmt.Errorf("worktree %s: %s changed while the worker ran (was %q, now %q); refusing its result",
		path, what, clip(was), clip(now))
}

func clip(b []byte) string {
	s := strings.TrimSpace(string(b))
	if len(s) > 200 {
		return s[:200] + "..."
	}
	return s
}
