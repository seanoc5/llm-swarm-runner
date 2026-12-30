package main

import (
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
)

func repoWith(name string, optIn bool, cap int) *config.RepoConfig {
	return &config.RepoConfig{Repo: name, Queue: config.QueueConfig{UnattendedOAuth: optIn, MaxUnattendedOAuth: cap}}
}

func TestResolveAuth_UnattendedNoKey(t *testing.T) {
	d := NewDispatcher(nil, nil, nil, nil, nil, "", "", "")
	off := repoWith("o/off", false, 0)
	on := repoWith("o/on", true, 1)

	if _, _, ok, reason := d.resolveAuthLocked(off, false); ok || !strings.HasPrefix(reason, "unattended_off_no_api_key") {
		t.Fatalf("opted-out repo: ok=%v reason=%q", ok, reason)
	}
	_, oauth, ok, reason := d.resolveAuthLocked(on, false)
	if !ok || !oauth {
		t.Fatalf("opted-in repo should use subscription: ok=%v reason=%q", ok, reason)
	}
	// Per-repo cap of 1 reached.
	d.activeUnattendedOAuth["o/on"] = 1
	d.activeOAuth = 1
	if _, _, ok, reason := d.resolveAuthLocked(on, false); ok || !strings.HasPrefix(reason, "unattended_oauth_repo_cap:1") {
		t.Fatalf("repo cap: ok=%v reason=%q", ok, reason)
	}
	// Host cap reached by other runs.
	d.activeUnattendedOAuth["o/on"] = 0
	d.activeOAuth = 2
	if _, _, ok, reason := d.resolveAuthLocked(on, false); ok || !strings.HasPrefix(reason, "oauth_concurrency_cap:2") {
		t.Fatalf("host cap: ok=%v reason=%q", ok, reason)
	}
	// API key wins over subscription.
	d.APIKey = "k"
	if key, oauth, ok, _ := d.resolveAuthLocked(on, false); !ok || oauth || key != "k" {
		t.Fatalf("api key should win: key=%q oauth=%v ok=%v", key, oauth, ok)
	}
}

func TestResolveAuth_ManualUnchanged(t *testing.T) {
	d := NewDispatcher(nil, nil, nil, nil, nil, "", "", "")
	if _, oauth, ok, _ := d.resolveAuthLocked(repoWith("o/off", false, 0), true); !ok || !oauth {
		t.Fatalf("manual run should use subscription in hybrid")
	}
}

func TestBuildUnattendedStatus(t *testing.T) {
	repos := []*config.RepoConfig{repoWith("o/off", false, 0), repoWith("o/on", true, 2)}

	s := BuildUnattendedStatus("hybrid", false, true, repos[:1])
	if s.Enabled || !strings.Contains(s.Summary, "off: no API key") {
		t.Fatalf("no key, no opt-in: %+v", s)
	}
	s = BuildUnattendedStatus("", false, true, repos)
	if !s.Enabled || s.Repos[0].Route != "off" || s.Repos[1].Route != "subscription (cap 2)" {
		t.Fatalf("opt-in: %+v", s)
	}
	s = BuildUnattendedStatus("hybrid", true, true, repos)
	if !s.Enabled || s.Repos[0].Route != "api_key" {
		t.Fatalf("api key: %+v", s)
	}
	s = BuildUnattendedStatus("hybrid", true, false, repos)
	if s.Enabled || !strings.Contains(s.Summary, "--dispatch=false") {
		t.Fatalf("dispatch off: %+v", s)
	}
}
