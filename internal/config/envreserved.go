package config

import (
	"fmt"
	"os"
	"strings"
)

// reservedEnvNames are variables a worker's env_allow may never forward (#1311).
// Docker lets the LAST `-e NAME` win, so a forwarded name would replace the
// scoped value swarmd sets itself. This is the single list: config validation
// and sandbox.BuildDockerRunArgs both call ReservedEnvReason, and a sandbox test
// checks every name BuildDockerRunArgs sets is refused here.
var reservedEnvNames = []string{
	"GH_TOKEN", "GITHUB_TOKEN", "PATH", "HOME",
	// Names BuildDockerRunArgs sets itself (also covered by the prefixes below;
	// listed so the intent survives a prefix edit).
	"GIT_SSH_COMMAND", "GIT_TERMINAL_PROMPT", "GIT_CONFIG_COUNT", "ANTHROPIC_API_KEY",
	"SANDBOX_PROJECT_DIR",
}

// reservedEnvPrefixes refuse whole families (credentials, git behaviour, docker
// client, ssh agent, dynamic-linker injection).
var reservedEnvPrefixes = []string{
	"ANTHROPIC_", "CLAUDE_", "GEMINI_", "AGY_", "GIT_", "DOCKER_", "SSH_", "LD_",
}

// ReservedEnvReason returns why name may not be forwarded, or "". Matching is
// case-insensitive so `path` or `Git_Dir` cannot slip past.
func ReservedEnvReason(name string) string {
	u := strings.ToUpper(name)
	for _, n := range reservedEnvNames {
		if u == n {
			return "reserved: swarmd sets or protects this variable itself"
		}
	}
	for _, p := range reservedEnvPrefixes {
		if strings.HasPrefix(u, p) {
			return "reserved prefix " + p + "*"
		}
	}
	return ""
}

// ValidateEnvAllow checks env_allow names: well-formed and not reserved.
func ValidateEnvAllow(names []string) []string {
	var errs []string
	for _, n := range names {
		if !envNameRe.MatchString(n) {
			errs = append(errs, fmt.Sprintf("env_allow %q must be a variable name (letters, digits, underscore)", n))
			continue
		}
		if r := ReservedEnvReason(n); r != "" {
			errs = append(errs, fmt.Sprintf("env_allow %q refused: %s", n, r))
		}
	}
	return errs
}

// MissingEnv returns the names in names that are not set in swarmd's environment.
// Docker silently drops an unset `-e NAME`, so callers warn (names only, never values).
func MissingEnv(names []string) []string {
	var out []string
	for _, n := range names {
		if _, ok := os.LookupEnv(n); !ok {
			out = append(out, n)
		}
	}
	return out
}
