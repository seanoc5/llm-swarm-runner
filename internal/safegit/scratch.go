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

// Scratch is a temporary bare repository that swarmd creates and owns, for the
// host-side calls that follow a worker run (#1332).
//
// It is not mounted into any container, so its config, refs, attributes and
// hooks are swarmd's own. Its objects/info/alternates names the shared objects
// folder, so it can read every commit the worker made without ever opening the
// worker's working folder, index or config. Objects are plain data: git hashes
// and parses them and runs nothing named in them.
//
// Callers pass commit SHAs only (Head, Base, or SHAs derived from them), never
// branch names, tags or paths into the worker's folder.
type Scratch struct {
	Dir  string // the scratch repository
	Head string // commit the worker's HEAD named when the scratch was created
	Base string // commit the base branch pointed at when Pin ran
}

// NewScratch checks the worktree's pointer files, reads its HEAD as a SHA, and
// creates the scratch repository. The caller must Close it.
func (t *Tree) NewScratch(ctx context.Context) (*Scratch, error) {
	head, err := t.HeadSHA(ctx)
	if err != nil {
		return nil, fmt.Errorf("worktree %s: read HEAD: %w", t.Path, err)
	}
	objects := filepath.Join(t.CommonDir, "objects")
	if strings.ContainsAny(objects, "\n\r") {
		return nil, fmt.Errorf("worktree %s: objects folder path has a line break", t.Path)
	}
	dir, err := os.MkdirTemp("", "swarmd-scratch-")
	if err != nil {
		return nil, fmt.Errorf("safegit: scratch folder: %w", err)
	}
	s := &Scratch{Dir: dir, Head: head, Base: t.BaseSHA}
	// --template= : no template hooks or info files from the host's git install.
	init := exec.CommandContext(ctx, "git", Args("init", "--bare", "-q", "--template=", dir)...)
	init.Dir = dir
	init.Env = cleanEnv(os.Environ())
	if out, err := init.CombinedOutput(); err != nil {
		_ = s.Close()
		return nil, fmt.Errorf("safegit: init scratch repository: %w: %s", err, strings.TrimSpace(string(out)))
	}
	info := filepath.Join(dir, "objects", "info")
	if err := os.MkdirAll(info, 0o755); err != nil {
		_ = s.Close()
		return nil, fmt.Errorf("safegit: scratch alternates folder: %w", err)
	}
	if err := os.WriteFile(filepath.Join(info, "alternates"), []byte(objects+"\n"), 0o644); err != nil {
		_ = s.Close()
		return nil, fmt.Errorf("safegit: write scratch alternates: %w", err)
	}
	return s, nil
}

// Close removes the scratch repository.
func (s *Scratch) Close() error {
	if s == nil || s.Dir == "" {
		return nil
	}
	return os.RemoveAll(s.Dir)
}

// Command builds a git call in the scratch repository with the safety
// overrides, a cleaned environment, and a fixed commit identity.
func (s *Scratch) Command(ctx context.Context, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, "git", Args(append([]string{"-c", "core.attributesFile=/dev/null"}, args...)...)...)
	cmd.Dir = s.Dir
	cmd.Env = append(cleanEnv(os.Environ()),
		"GIT_DIR="+s.Dir,
		"GIT_NO_REPLACE_OBJECTS=1",
		"GIT_TERMINAL_PROMPT=0",
		"GIT_AUTHOR_NAME=swarmd", "GIT_AUTHOR_EMAIL=swarmd@localhost",
		"GIT_COMMITTER_NAME=swarmd", "GIT_COMMITTER_EMAIL=swarmd@localhost",
	)
	return cmd
}

// Output runs a scratch call and returns stdout; a failure carries stderr.
func (s *Scratch) Output(ctx context.Context, args ...string) ([]byte, error) {
	return s.run(ctx, nil, nil, args...)
}

// Run is Output with stdin and extra environment (for example GIT_INDEX_FILE).
func (s *Scratch) Run(ctx context.Context, stdin []byte, env []string, args ...string) ([]byte, error) {
	return s.run(ctx, stdin, env, args...)
}

func (s *Scratch) run(ctx context.Context, stdin []byte, env []string, args ...string) ([]byte, error) {
	cmd := s.Command(ctx, args...)
	cmd.Env = append(cmd.Env, env...)
	if stdin != nil {
		cmd.Stdin = bytes.NewReader(stdin)
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return out, fmt.Errorf("git %s: %w: %s", firstWord(args), err, strings.TrimSpace(stderr.String()))
	}
	return out, nil
}

func firstWord(args []string) string {
	for _, a := range args {
		if !strings.HasPrefix(a, "-") {
			return a
		}
	}
	return ""
}

// MergeBase returns the best common ancestor of Base and sha (the commit that
// `base...sha` compares against), or Base when they share no history.
func (s *Scratch) MergeBase(ctx context.Context, sha string) string {
	out, err := s.Output(ctx, "merge-base", s.Base, sha)
	if err != nil {
		return s.Base
	}
	if mb := strings.TrimSpace(string(out)); isSHA(mb) {
		return mb
	}
	return s.Base
}

// CommitsAhead counts commits reachable from sha but not from Base.
func (s *Scratch) CommitsAhead(ctx context.Context, sha string) (int, error) {
	out, err := s.Output(ctx, "rev-list", "--count", s.Base+".."+sha)
	if err != nil {
		return 0, err
	}
	var n int
	if _, err := fmt.Sscanf(strings.TrimSpace(string(out)), "%d", &n); err != nil {
		return 0, fmt.Errorf("rev-list --count printed %q", clip(out))
	}
	return n, nil
}

// Numstat lists `base...sha` changes as NUL-separated numstat records, with
// rename detection (a rename lists old and new name via an empty path field
// then old and new), no external diff and no textconv.
func (s *Scratch) Numstat(ctx context.Context, sha string) ([]byte, error) {
	return s.Output(ctx, "diff-tree", "-r", "--numstat", "-z", "-M", "--no-ext-diff", "--no-textconv", s.MergeBase(ctx, sha), sha)
}

// Push sends sha to refs/heads/<branch> at url. A gitlink in the commit is data;
// submodules are never pushed.
func (s *Scratch) Push(ctx context.Context, url, sha, branch string) ([]byte, error) {
	if !isSHA(sha) {
		return nil, fmt.Errorf("safegit: push: %q is not a commit id", sha)
	}
	cmd := s.Command(ctx, "push", "--recurse-submodules=no", url, sha+":refs/heads/"+branch)
	return cmd.CombinedOutput()
}
