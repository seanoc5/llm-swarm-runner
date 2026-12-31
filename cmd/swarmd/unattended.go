package main

import (
	"fmt"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/control"
)

// BuildUnattendedStatus reports whether swarmd starts work by itself, mirroring the
// unattended branch of Dispatcher.resolveAuthLocked. Used by `swarm status`, the web
// page and --check-config so a missing API key is not hidden behind label filtering.
func BuildUnattendedStatus(authMode string, apiKeySet, dispatch, githubApp bool, repos []*config.RepoConfig) *control.UnattendedStatus {
	if authMode == "" {
		authMode = "hybrid"
	}
	validMode := authMode == "hybrid" || authMode == "api" || authMode == "oauth"
	st := &control.UnattendedStatus{}
	any := false
	for _, rc := range repos {
		route := "off"
		isAgy := rc.Driver == config.DriverAgy
		switch {
		case !validMode:
		case authMode == "oauth":
			route = "subscription (host-wide, no per-repo cap)"
		case isAgy:
			if authMode == "hybrid" && rc.Queue.UnattendedOAuth {
				route = fmt.Sprintf("subscription (cap %d)", rc.Queue.EffectiveMaxUnattendedOAuth())
			}
		case apiKeySet:
			route = "api_key"
		case authMode == "hybrid" && rc.Queue.UnattendedOAuth:
			route = fmt.Sprintf("subscription (cap %d)", rc.Queue.EffectiveMaxUnattendedOAuth())
		}
		if route != "off" {
			any = true
		}
		st.Repos = append(st.Repos, control.UnattendedRepo{Repo: rc.Repo, Route: route})
	}
	switch {
	case !dispatch:
		st.Summary = "unattended work is off: swarmd started with --dispatch=false"
	case !githubApp:
		// tick() only dispatches when a GitHub client exists, so nothing would ever start.
		st.Summary = "unattended work is off: GitHub App not configured (local-control-only mode)"
	case !validMode:
		st.Summary = fmt.Sprintf("unattended work is off: invalid auth_mode %q (use hybrid, api or oauth)", authMode)
	case any:
		st.Enabled = true
		st.Summary = "unattended work is on"
		if !apiKeySet && authMode != "oauth" {
			st.Summary += " (subscription sign-in, opted-in repos only; no API key)"
		}
	case authMode == "api":
		st.Summary = "unattended work is off: auth_mode api but no API key"
	default:
		st.Summary = "unattended work is off: no API key (set ANTHROPIC_API_KEY, or queue.unattended_oauth: true per repo); `swarm run` still works"
	}
	return st
}
