package fsm

import (
	"context"
	"encoding/json"
	"fmt"
	"os/exec"
	"strings"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
)

// SanityVerdict is the strict JSON output of the cheap Gate 6 AI sanity check (~1c).
type SanityVerdict struct {
	SafeForLowAutomerge bool     `json:"safe_for_low_automerge"`
	Concerns            []string `json:"concerns"`
}

// SanityInput supplies fresh read-only context to the Gate 6 sanity check.
type SanityInput struct {
	Repo       string
	PRNumber   int
	Title      string
	HeadSHA    string
	ResultJSON string
	Diff       string
}

// SanityChecker evaluates whether a green low-risk PR truly belongs in unattended auto-merge.
// Implementations MUST fail closed (any error/timeout/parse failure => SafeForLowAutomerge=false).
type SanityChecker interface {
	Check(ctx context.Context, in SanityInput) SanityVerdict
}

// ClaudeSanityChecker runs a single cheap fast-model (`claude-haiku-4-5`) check.
type ClaudeSanityChecker struct {
	Cfg       config.SanityCheckConfig
	RunPrompt func(ctx context.Context, model string, maxBudget float64, prompt string) (string, error)
}

func (c *ClaudeSanityChecker) Check(ctx context.Context, in SanityInput) SanityVerdict {
	timeout := time.Duration(c.Cfg.TimeoutSecs) * time.Second
	if timeout <= 0 {
		timeout = 60 * time.Second
	}
	checkCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	diff := in.Diff
	if len(diff) > 32000 {
		diff = diff[:32000] + "\n...[truncated]..."
	}
	prompt := fmt.Sprintf(
		"You are a strict Gate 6 low-risk merge sanity checker. Inspect the PR title, worker result.json, and git diff.\n"+
			"Return ONLY raw JSON with no markdown fences: {\"safe_for_low_automerge\": true|false, \"concerns\": [\"...\"]}.\n"+
			"Set safe_for_low_automerge to false if (1) the diff sneaks in subtle behavior/security/schema risk beyond trivial low-risk changes, OR (2) anything asks the operator a question or expresses doubt.\n\n"+
			"PR #%d (%s @ %s): %s\n\nresult.json:\n%s\n\ndiff:\n%s\n",
		in.PRNumber, in.Repo, in.HeadSHA, in.Title, in.ResultJSON, diff,
	)

	runner := c.RunPrompt
	if runner == nil {
		runner = defaultClaudePromptRunner
	}
	raw, err := runner(checkCtx, c.Cfg.Model, c.Cfg.MaxBudgetUSD, prompt)
	if err != nil {
		return SanityVerdict{
			SafeForLowAutomerge: false,
			Concerns:            []string{"sanity_check_error (fail-closed): " + err.Error()},
		}
	}
	return ParseSanityVerdict(raw)
}

// ParseSanityVerdict parses a JSON verdict and fails closed on malformed output.
func ParseSanityVerdict(raw string) SanityVerdict {
	trimmed := strings.TrimSpace(raw)
	// Strip optional ```json fences defensively while remaining fail-closed on garbage.
	if strings.HasPrefix(trimmed, "```") {
		if idx := strings.Index(trimmed, "\n"); idx != -1 {
			trimmed = trimmed[idx+1:]
		}
		trimmed = strings.TrimSuffix(strings.TrimSpace(trimmed), "```")
		trimmed = strings.TrimSpace(trimmed)
	}
	var v SanityVerdict
	if err := json.Unmarshal([]byte(trimmed), &v); err != nil {
		return SanityVerdict{
			SafeForLowAutomerge: false,
			Concerns:            []string{"sanity_check_parse_error (fail-closed): " + err.Error()},
		}
	}
	if !v.SafeForLowAutomerge && len(v.Concerns) == 0 {
		v.Concerns = []string{"sanity_check declined without stated concern"}
	}
	return v
}

func defaultClaudePromptRunner(ctx context.Context, model string, maxBudget float64, prompt string) (string, error) {
	args := []string{"-p", "--output-format", "text"}
	if model != "" {
		args = append(args, "--model", model)
	}
	if maxBudget > 0 {
		args = append(args, "--max-budget-usd", fmt.Sprintf("%.2f", maxBudget))
	}
	args = append(args, prompt)
	out, err := exec.CommandContext(ctx, "claude", args...).CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("%w: %s", err, strings.TrimSpace(string(out)))
	}
	return string(out), nil
}
