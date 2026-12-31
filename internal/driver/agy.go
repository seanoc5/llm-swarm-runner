package driver

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// AgyDriver runs Antigravity CLI (`agy`) in headless streaming JSON mode inside Docker,
// authenticated strictly via staged host Antigravity OAuth credentials (never API keys).
type AgyDriver struct {
	// CmdFactory overrides Docker execution in tests. When nil, defaultDockerCommand is used
	// and Run refuses to start without a staged AgyOAuthTokenPath.
	CmdFactory CommandFactory
}

func NewAgyDriver() *AgyDriver {
	return &AgyDriver{}
}

func (d *AgyDriver) Name() string { return "agy" }

// BuildAgyArgs constructs the headless stream-json invocation for Antigravity CLI.
// Note: `agy`'s `--print` / `-p` consumes the immediately following argument as the
// prompt, so `--print <prompt>` is always placed last after all other flags.
func BuildAgyArgs(spec RunSpec) []string {
	args := []string{
		"agy",
		"--no-server",
		"--dangerously-skip-permissions",
		"--output-format", "stream-json",
	}
	if spec.Model != "" {
		args = append(args, "--model", spec.Model)
	}
	if spec.ResumeSession != "" {
		args = append(args, "--conversation", spec.ResumeSession)
	}
	args = append(args, "--print", spec.Prompt)
	return args
}

// DefaultAgyOAuthTokenPath returns the standard host path for Antigravity OAuth credentials.
func DefaultAgyOAuthTokenPath(homeDir string) string {
	if homeDir == "" {
		return ""
	}
	return filepath.Join(homeDir, ".gemini", "antigravity-cli", "antigravity-oauth-token")
}

// DefaultAgyJetskiStatePath returns the optional host path for Antigravity jetski state.
func DefaultAgyJetskiStatePath(homeDir string) string {
	if homeDir == "" {
		return ""
	}
	return filepath.Join(homeDir, ".gemini", "antigravity-cli", "jetski_state.pbtxt")
}

// HasReadableFile reports whether path exists as a readable regular file.
func HasReadableFile(path string) bool {
	if strings.TrimSpace(path) == "" {
		return false
	}
	st, err := os.Stat(path)
	if err != nil || st.IsDir() {
		return false
	}
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	_ = f.Close()
	return true
}

// Run executes `agy` headlessly inside Docker using staged host OAuth credentials.
func (d *AgyDriver) Run(ctx context.Context, spec RunSpec, onEvent func(StreamEvent)) RunResult {
	// Defense in depth: never pass Anthropic API keys or Claude credential mounts to agy.
	spec.AnthropicAPIKey = ""
	spec.ClaudeDir = ""
	spec.ClaudeHooksDir = ""
	spec.ClaudeStateFile = ""
	spec.NpmGlobalDir = ""

	if d.CmdFactory == nil && strings.TrimSpace(spec.AgyOAuthTokenPath) == "" {
		return RunResult{
			ExitCode: -1,
			Err:      fmt.Errorf("agy OAuth token not found (~/.gemini/antigravity-cli/antigravity-oauth-token); run `agy login` on the host"),
		}
	}
	return runStreamingCommand(ctx, spec, BuildAgyArgs(spec), d.CmdFactory, d.Name(), onEvent)
}
