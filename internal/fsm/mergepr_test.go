package fsm

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// fakeMergeScript installs a stand-in swarm-merge.sh that records its argv and
// refuses (exit 1) when the --expect-head value differs from headNow, as the
// real script does when a push lands after approval.
func fakeMergeScript(t *testing.T, headNow string) (root, argsFile string) {
	t.Helper()
	root = t.TempDir()
	argsFile = filepath.Join(root, "args.txt")
	if err := os.MkdirAll(filepath.Join(root, "scripts"), 0o755); err != nil {
		t.Fatal(err)
	}
	body := "#!/bin/sh\necho \"$@\" > " + argsFile + "\n" +
		"while [ $# -gt 0 ]; do\n" +
		"  if [ \"$1\" = --expect-head ]; then\n" +
		"    case \"" + headNow + "\" in \"$2\"*) exit 0;; esac\n" +
		"    echo 'head moved' >&2; exit 1\n" +
		"  fi\n  shift\ndone\nexit 0\n"
	if err := os.WriteFile(filepath.Join(root, "scripts", "swarm-merge.sh"), []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	return root, argsFile
}

func TestMergePR_PassesExpectHead(t *testing.T) {
	root, argsFile := fakeMergeScript(t, "abc1234def")
	b := &ScriptGateBridge{RunnerRoot: root}
	if err := b.MergePR(context.Background(), t.TempDir(), 42, "abc1234def", "low"); err != nil {
		t.Fatalf("MergePR: %v", err)
	}
	got, _ := os.ReadFile(argsFile)
	if want := "42 --expect-head abc1234def --auto-low"; strings.TrimSpace(string(got)) != want {
		t.Fatalf("argv = %q, want %q", got, want)
	}
}

func TestMergePR_RefusesMovedHead(t *testing.T) {
	root, _ := fakeMergeScript(t, "fffffff000") // PR head moved after approval
	b := &ScriptGateBridge{RunnerRoot: root}
	err := b.MergePR(context.Background(), t.TempDir(), 42, "abc1234def", "medium")
	if err == nil || !strings.Contains(err.Error(), "head moved") {
		t.Fatalf("expected refusal for moved head, got %v", err)
	}
}

func TestMergePR_RefusesEmptyHead(t *testing.T) {
	root, argsFile := fakeMergeScript(t, "abc")
	b := &ScriptGateBridge{RunnerRoot: root}
	if err := b.MergePR(context.Background(), t.TempDir(), 42, "", "low"); err == nil {
		t.Fatal("expected error for empty head SHA")
	}
	if _, err := os.Stat(argsFile); err == nil {
		t.Fatal("script must not run without a head SHA")
	}
}
