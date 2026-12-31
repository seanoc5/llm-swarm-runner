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

// Tree is a worker worktree whose git locations and base commit were resolved
// once, before the worker started (#1332).
//
// A worktree's `.git` file, and the `commondir` / `gitdir` files in its admin
// folder, say where git finds the repository. A worker that can rewrite them can
// point host-side git at a folder it built itself. So after the worker runs, the
// host never asks the worktree where its git folder is: the pinned GitDir and
// CommonDir are used, and Check refuses a worktree whose pointer files no longer
// match what Pin saw. A Tree never runs git in the working folder; the only
// calls it makes read refs (CurrentBranch, HeadSHA) or create the scratch
// repository (NewScratch).
type Tree struct {
	Path      string // absolute worktree path
	GitDir    string // this worktree's admin folder (GIT_DIR)
	CommonDir string // shared git folder (GIT_COMMON_DIR)
	BaseSHA   string // commit the base branch pointed at when Pin ran; every later call uses this, never the branch name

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
//
// repo is the project's own checkout and base the ref workers branch from; Pin
// resolves it to BaseSHA now, because the worker can move a branch name later
// (the shared .git is writable). Pin
// refuses a worktree whose pointers do not lead to repo's own .git folder
// (`<repo>/.git/worktrees/<name>` for a linked worktree): a worktree reused after
// a refused run may carry a tampered pointer, and pinning it would bless it.
func Pin(worktree, repo, base string) (*Tree, error) {
	abs, err := filepath.Abs(worktree)
	if err != nil {
		return nil, fmt.Errorf("safegit: pin %s: %w", worktree, err)
	}
	if repo == "" {
		return nil, fmt.Errorf("safegit: pin %s: project repo path is empty", abs)
	}
	wantCommon, err := realDir(filepath.Join(repo, ".git"))
	if err != nil {
		return nil, fmt.Errorf("safegit: pin %s: project repo %s has no .git folder: %w", abs, repo, err)
	}
	t, err := pinPointers(abs)
	if err != nil {
		return nil, err
	}
	gotCommon, err := realDir(t.CommonDir)
	if err != nil {
		return nil, fmt.Errorf("safegit: pin %s: common git folder %s: %w", abs, t.CommonDir, err)
	}
	if gotCommon != wantCommon {
		return nil, fmt.Errorf("safegit: pin %s: common git folder is %s, want the project repo's %s; refusing a tampered pointer",
			abs, gotCommon, wantCommon)
	}
	gotGit, err := realDir(t.GitDir)
	if err != nil {
		return nil, fmt.Errorf("safegit: pin %s: git folder %s: %w", abs, t.GitDir, err)
	}
	if t.linked && filepath.Dir(gotGit) != filepath.Join(wantCommon, "worktrees") {
		return nil, fmt.Errorf("safegit: pin %s: git folder is %s, want %s/worktrees/<name>; refusing a tampered pointer",
			abs, gotGit, wantCommon)
	}
	if !t.linked && gotGit != wantCommon {
		return nil, fmt.Errorf("safegit: pin %s: .git folder is %s, want the project repo's %s", abs, gotGit, wantCommon)
	}
	if t.BaseSHA, err = t.refCommit(context.Background(), "--end-of-options", base+"^{commit}"); err != nil {
		return nil, fmt.Errorf("safegit: pin %s: resolve base %q: %w", abs, base, err)
	}
	return t, nil
}

// pinPointers reads the pointer files without validating where they lead.
func pinPointers(abs string) (*Tree, error) {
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

// refCommand builds a git call that reads refs only: GIT_DIR and GIT_COMMON_DIR
// are the pinned folders, there is no work tree, and it runs in the common git
// folder rather than in the working folder. It performs no Check; callers do.
func (t *Tree) refCommand(ctx context.Context, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, "git", Args(args...)...)
	cmd.Dir = t.CommonDir
	cmd.Env = append(cleanEnv(os.Environ()),
		"GIT_DIR="+t.GitDir,
		"GIT_COMMON_DIR="+t.CommonDir,
		"GIT_NO_REPLACE_OBJECTS=1",
	)
	return cmd
}

// refCommit runs `rev-parse --verify <args>` on the pinned folders and returns
// the full commit SHA.
func (t *Tree) refCommit(ctx context.Context, args ...string) (string, error) {
	out, err := t.refCommand(ctx, append([]string{"rev-parse", "--verify"}, args...)...).Output()
	if err != nil {
		if ee, ok := err.(*exec.ExitError); ok && len(ee.Stderr) > 0 {
			err = fmt.Errorf("%w: %s", err, strings.TrimSpace(string(ee.Stderr)))
		}
		return "", err
	}
	sha := strings.TrimSpace(string(out))
	if !isSHA(sha) {
		return "", fmt.Errorf("rev-parse printed %q, not a commit id", clip([]byte(sha)))
	}
	return sha, nil
}

// HeadSHA returns the commit the worktree's HEAD names, read from the pinned
// folders (refs only; the index and working folder are not consulted).
func (t *Tree) HeadSHA(ctx context.Context) (string, error) {
	if err := t.Check(); err != nil {
		return "", err
	}
	return t.refCommit(ctx, "HEAD^{commit}")
}

// CurrentBranch returns the branch HEAD names, or "" when HEAD is detached or
// unreadable. Refs only.
func (t *Tree) CurrentBranch(ctx context.Context) string {
	if t.Check() != nil {
		return ""
	}
	out, err := t.refCommand(ctx, "symbolic-ref", "--quiet", "--short", "HEAD").Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func isSHA(s string) bool {
	if len(s) != 40 && len(s) != 64 {
		return false
	}
	for _, c := range s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

func realDir(p string) (string, error) {
	abs, err := filepath.Abs(p)
	if err != nil {
		return "", err
	}
	st, err := os.Stat(abs)
	if err != nil {
		return "", err
	}
	if !st.IsDir() {
		return "", fmt.Errorf("%s is not a directory", abs)
	}
	return filepath.EvalSymlinks(abs)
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
