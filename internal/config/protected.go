package config

import (
	"fmt"
	"path"
	"strings"
)

// NormalizeRepoPath turns a repo-relative path into the form patterns are
// matched against: forward slashes, no leading "./".
func NormalizeRepoPath(p string) string {
	p = strings.ReplaceAll(p, "\\", "/")
	for strings.HasPrefix(p, "./") {
		p = p[2:]
	}
	return p
}

// ValidateProtectedPattern reports why a governance.risk_floor.extra_protected_paths
// entry is unusable, or nil. Syntax: "/"-separated segments; "*", "?" and "[...]"
// match within one segment (path.Match rules); a "**" segment matches zero or more
// whole segments; a trailing "/" means everything under that directory.
func ValidateProtectedPattern(pat string) error {
	if strings.TrimSpace(pat) == "" {
		return fmt.Errorf("empty pattern")
	}
	if strings.Contains(pat, "\\") {
		return fmt.Errorf("pattern %q: use / as the separator, not \\", pat)
	}
	if strings.HasPrefix(pat, "/") {
		return fmt.Errorf("pattern %q: must be relative to the repo root (no leading /)", pat)
	}
	for _, seg := range strings.Split(NormalizeRepoPath(pat), "/") {
		if seg == ".." {
			return fmt.Errorf("pattern %q: \"..\" is not allowed", pat)
		}
		if seg == "**" {
			continue
		}
		if strings.Contains(seg, "**") {
			return fmt.Errorf("pattern %q: ** must be a whole path segment", pat)
		}
		if _, err := path.Match(seg, ""); err != nil {
			return fmt.Errorf("pattern %q: %v", pat, err)
		}
	}
	return nil
}

// MatchProtectedPath reports whether the repo-relative file path is protected by pat.
// A pattern also protects everything below what it matches: "infra" covers "infra"
// and "infra/**", "ops/*" covers "ops/a" and "ops/a/b" (over-protecting is the safe
// side, and a folder written without a trailing "/" must not silently do nothing).
// The pattern must be valid (see ValidateProtectedPattern); an invalid one never matches.
func MatchProtectedPath(pat, file string) bool {
	if ValidateProtectedPattern(pat) != nil {
		return false
	}
	pat = NormalizeRepoPath(pat)
	if strings.HasSuffix(pat, "/") {
		pat += "**"
	} else if !strings.HasSuffix(pat, "/**") && pat != "**" {
		pat += "/**"
	}
	return matchSegments(strings.Split(pat, "/"), strings.Split(NormalizeRepoPath(file), "/"))
}

func matchSegments(pat, file []string) bool {
	for len(pat) > 0 {
		if pat[0] == "**" {
			rest := pat[1:]
			for i := 0; i <= len(file); i++ {
				if matchSegments(rest, file[i:]) {
					return true
				}
			}
			return false
		}
		if len(file) == 0 {
			return false
		}
		if ok, err := path.Match(pat[0], file[0]); err != nil || !ok {
			return false
		}
		pat, file = pat[1:], file[1:]
	}
	return len(file) == 0
}

// UnsupportedSettings lists settings that are set in this repo's config but that
// swarmd does not act on yet, as "<yaml key>: <what the operator should know>".
// Each entry in unsupportedChecks is a config field with no effect; the
// config-field coverage test requires every field to be used or listed here.
func (r *RepoConfig) UnsupportedSettings() []string {
	var out []string
	for _, u := range unsupportedChecks {
		if u.set(r) {
			out = append(out, u.key+": set but not supported yet (ignored)")
		}
	}
	return out
}

type unsupportedCheck struct {
	key   string // yaml path
	field string // Go field name, used by the coverage test
	set   func(*RepoConfig) bool
}

var unsupportedChecks = []unsupportedCheck{
	{"sandbox.gradle_limits", "GradleLimits", func(r *RepoConfig) bool { return r.Sandbox.GradleLimits }},
	{"sandbox.reap_hook", "ReapHook", func(r *RepoConfig) bool { return strings.TrimSpace(r.Sandbox.ReapHook) != "" }},
	{"governance.rebased_green_shortcut", "RebasedGreenShortcut", func(r *RepoConfig) bool { return r.Governance.RebasedGreenShortcut }},
	// 10 is the default applied when unset, so only a changed value warns.
	{"queue.night_issue_cap", "NightIssueCap", func(r *RepoConfig) bool { return r.Queue.NightIssueCap != 10 }},
	{"deploy.prod_requires_approval", "ProdRequiresApproval", func(r *RepoConfig) bool { return r.Deploy.ProdRequiresApproval }},
	{"deploy.deploy_script", "DeployScript", func(r *RepoConfig) bool { return strings.TrimSpace(r.Deploy.DeployScript) != "" }},
}
