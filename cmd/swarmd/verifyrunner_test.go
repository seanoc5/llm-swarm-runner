package main

import (
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
)

// The production verify runner must reuse the project's own sandbox settings and carry
// no worker credentials (#1331).
func TestNewVerifyRunner_UsesProjectSandbox(t *testing.T) {
	rc := &config.RepoConfig{
		Sandbox:     config.SandboxConfig{Profile: config.SandboxNoNet, Image: "proj:2", CPUs: 3, Memory: "6g"},
		EnvAllow:    []string{"FOO"},
		ExtraMounts: nil,
	}
	r := newVerifyRunner(rc, "/repo/.git", "/repo/.git/worktrees/w")
	if r.Profile != config.SandboxNoNet || r.Image != "proj:2" || r.CPUs != 3 || r.Memory != "6g" {
		t.Fatalf("runner does not mirror project sandbox: %+v", r)
	}
	if r.GitCommonDir != "/repo/.git" || r.GitWorktreeDir != "/repo/.git/worktrees/w" {
		t.Fatalf("git dirs not passed: %+v", r)
	}
}
