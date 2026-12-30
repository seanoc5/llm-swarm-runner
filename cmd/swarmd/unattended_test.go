package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/fsm"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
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

	s := BuildUnattendedStatus("hybrid", false, true, true, repos[:1])
	if s.Enabled || !strings.Contains(s.Summary, "off: no API key") {
		t.Fatalf("no key, no opt-in: %+v", s)
	}
	s = BuildUnattendedStatus("", false, true, true, repos)
	if !s.Enabled || s.Repos[0].Route != "off" || s.Repos[1].Route != "subscription (cap 2)" {
		t.Fatalf("opt-in: %+v", s)
	}
	s = BuildUnattendedStatus("hybrid", true, true, true, repos)
	if !s.Enabled || s.Repos[0].Route != "api_key" {
		t.Fatalf("api key: %+v", s)
	}
	s = BuildUnattendedStatus("hybrid", true, false, true, repos)
	if s.Enabled || !strings.Contains(s.Summary, "--dispatch=false") {
		t.Fatalf("dispatch off: %+v", s)
	}
	s = BuildUnattendedStatus("hybrid", true, true, false, repos)
	if s.Enabled || !strings.Contains(s.Summary, "GitHub App not configured") {
		t.Fatalf("no github app: %+v", s)
	}
	s = BuildUnattendedStatus("bogus", true, true, true, repos)
	if s.Enabled || !strings.Contains(s.Summary, `invalid auth_mode "bogus"`) || s.Repos[0].Route != "off" {
		t.Fatalf("invalid mode: %+v", s)
	}
}

type blockingTokens struct{ release chan struct{} }

func (b blockingTokens) TokenForRepo(ctx context.Context, repo string) (string, error) {
	<-b.release
	return "", errors.New("stop early")
}

// An unattended subscription run holds its repo's slot while the worker runs and gives it
// back when the worker ends early (here: token mint fails before any work starts).
func TestUnattendedOAuthSlotTakenAndReleased(t *testing.T) {
	rc := repoWith("o/on", true, 1)
	rc.MaxWorkers = 2
	rc.ResourceWeight = 1
	rc.LocalPath = t.TempDir()
	wt := t.TempDir()
	if err := os.MkdirAll(filepath.Join(wt, "on", "wt-issue-1"), 0o755); err != nil {
		t.Fatal(err)
	}
	tok := blockingTokens{release: make(chan struct{})}
	sched := &fsm.Scheduler{Cfg: config.AdmissionConfig{MaxWeight: 10}}
	sched.Probe = func() (fsm.HostMetrics, error) { return fsm.HostMetrics{}, errors.New("skip") }
	d := NewDispatcher(nil, sched, nil, tok, nil, wt, t.TempDir(), "")

	if ok, reason := d.TryDispatch(context.Background(), rc, store.Issue{Number: 1}, false, nil); !ok {
		t.Fatalf("dispatch: %s", reason)
	}
	d.mu.Lock()
	held, oauth := d.activeUnattendedOAuth[rc.Repo], d.activeOAuth
	d.mu.Unlock()
	if held != 1 || oauth != 1 {
		t.Fatalf("slot not taken: repo=%d host=%d", held, oauth)
	}
	if ok, reason := d.TryDispatch(context.Background(), rc, store.Issue{Number: 2}, false, nil); ok || !strings.HasPrefix(reason, "unattended_oauth_repo_cap:1") {
		t.Fatalf("second run should hit repo cap: ok=%v reason=%q", ok, reason)
	}
	close(tok.release)
	d.Wait()
	d.mu.Lock()
	held, oauth = d.activeUnattendedOAuth[rc.Repo], d.activeOAuth
	d.mu.Unlock()
	if held != 0 || oauth != 0 {
		t.Fatalf("slot not released: repo=%d host=%d", held, oauth)
	}
}
