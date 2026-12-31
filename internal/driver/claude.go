// Package driver defines the uniform headless LLM worker driver interface
// (Claude Code in Phase 1, Antigravity `agy` in Phase 3) and NDJSON stream parser.
package driver

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/sandbox"
)

// RunSpec configures a headless driver invocation.
type RunSpec struct {
	RunID           string
	ContainerName   string
	WorktreePath    string
	GitCommonDir    string
	GitWorktreeDir  string
	ClaudeDir       string
	ClaudeHooksDir  string
	ClaudeStateFile string
	NpmGlobalDir    string
	SandboxProfile  config.SandboxProfile
	Image           string
	CPUs            int
	Memory          string
	GitHubToken     string
	BotLogin        string
	AnthropicAPIKey string
	ExtraMounts     []config.ExtraMount
	ProtectedPaths  []string
	PassEnv         []string
	Prompt          string
	Model           string
	Timeout         time.Duration
	MaxBudgetUSD    float64
	StreamLogPath   string
	ResumeSession   string
}

// StreamEvent is a condensed, human-readable progress milestone extracted from
// the worker's raw NDJSON stream (used by `swarm tail` and Open Desk live stream).
type StreamEvent struct {
	TS        string `json:"ts"`
	Type      string `json:"type"`
	Summary   string `json:"summary"`
	SessionID string `json:"session_id,omitempty"`
}

// RunResult summarizes a completed headless driver run.
type RunResult struct {
	ExitCode      int
	SessionID     string
	CostUSD       float64
	TokensIn      int
	TokensOut     int
	TokensCacheRd int
	Duration      time.Duration
	FinalText     string
	TimedOut      bool
	Err           error
	// LastTS is the last event time seen (RFC3339 UTC), even from events that
	// print no summary; empty when no event carried a time.
	LastTS string
}

// Driver launches a headless coding/review agent without tmux.
type Driver interface {
	Name() string
	Run(ctx context.Context, spec RunSpec, onEvent func(StreamEvent)) RunResult
}

// CommandFactory builds the *exec.Cmd to execute (defaults to `docker run ...`;
// tests can substitute a local script or stub binary).
type CommandFactory func(ctx context.Context, spec RunSpec, innerArgs []string) (*exec.Cmd, error)

// ClaudeDriver runs Claude Code in headless streaming JSON mode inside Docker.
type ClaudeDriver struct {
	CmdFactory CommandFactory
}

func NewClaudeDriver() *ClaudeDriver {
	return &ClaudeDriver{CmdFactory: defaultDockerCommand}
}

func (d *ClaudeDriver) Name() string { return "claude" }

// BuildClaudeArgs constructs the headless stream-json invocation for Claude Code.
func BuildClaudeArgs(spec RunSpec) []string {
	args := []string{
		"claude", "-p",
		"--dangerously-skip-permissions",
		"--output-format", "stream-json",
		"--verbose",
	}
	if spec.Model != "" {
		args = append(args, "--model", spec.Model)
	}
	if spec.MaxBudgetUSD > 0 {
		args = append(args, "--max-budget-usd", fmt.Sprintf("%.2f", spec.MaxBudgetUSD))
	}
	if spec.ResumeSession != "" {
		args = append(args, "--resume", spec.ResumeSession)
	}
	args = append(args, spec.Prompt)
	return args
}

func defaultDockerCommand(ctx context.Context, spec RunSpec, innerArgs []string) (*exec.Cmd, error) {
	dockerArgs, err := sandbox.BuildDockerRunArgs(sandbox.ContainerSpec{
		Name:            spec.ContainerName,
		Profile:         spec.SandboxProfile,
		Image:           spec.Image,
		WorktreePath:    spec.WorktreePath,
		GitCommonDir:    spec.GitCommonDir,
		GitWorktreeDir:  spec.GitWorktreeDir,
		ClaudeDir:       spec.ClaudeDir,
		ClaudeHooksDir:  spec.ClaudeHooksDir,
		ClaudeStateFile: spec.ClaudeStateFile,
		NpmGlobalDir:    spec.NpmGlobalDir,
		CPUs:            spec.CPUs,
		Memory:          spec.Memory,
		GitHubToken:     spec.GitHubToken,
		BotLogin:        spec.BotLogin,
		AnthropicAPIKey: spec.AnthropicAPIKey,
		ExtraMounts:     spec.ExtraMounts,
		ProtectedPaths:  spec.ProtectedPaths,
		PassEnv:         spec.PassEnv,
		Command:         innerArgs,
	})
	if err != nil {
		return nil, err
	}
	return exec.CommandContext(ctx, "docker", dockerArgs...), nil
}

// Run executes Claude Code headlessly, teeing every raw NDJSON line to
// spec.StreamLogPath while parsing session_id, token counts, cost, and progress events.
func (d *ClaudeDriver) Run(ctx context.Context, spec RunSpec, onEvent func(StreamEvent)) RunResult {
	start := time.Now()
	runCtx := ctx
	var cancel context.CancelFunc
	if spec.Timeout > 0 {
		runCtx, cancel = context.WithTimeout(ctx, spec.Timeout)
		defer cancel()
	}

	factory := d.CmdFactory
	if factory == nil {
		factory = defaultDockerCommand
	}
	cmd, err := factory(runCtx, spec, BuildClaudeArgs(spec))
	if err != nil {
		return RunResult{ExitCode: -1, Duration: time.Since(start), Err: err}
	}

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return RunResult{ExitCode: -1, Duration: time.Since(start), Err: err}
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return RunResult{ExitCode: -1, Duration: time.Since(start), Err: err}
	}

	var logFile *os.File
	if spec.StreamLogPath != "" {
		if err := os.MkdirAll(filepath.Dir(spec.StreamLogPath), 0o755); err != nil {
			return RunResult{ExitCode: -1, Duration: time.Since(start), Err: err}
		}
		logFile, err = os.Create(spec.StreamLogPath)
		if err != nil {
			return RunResult{ExitCode: -1, Duration: time.Since(start), Err: err}
		}
		defer logFile.Close()
	}

	if err := cmd.Start(); err != nil {
		return RunResult{ExitCode: -1, Duration: time.Since(start), Err: err}
	}

	// Drain stderr concurrently so the subprocess never blocks on a full pipe.
	errCh := make(chan string, 1)
	go func() {
		b, _ := io.ReadAll(io.LimitReader(stderr, 256<<10))
		errCh <- strings.TrimSpace(string(b))
	}()

	res := ParseStreamJSON(stdout, logFile, onEvent)
	waitErr := cmd.Wait()
	stderrText := <-errCh

	res.Duration = time.Since(start)
	if runCtx.Err() == context.DeadlineExceeded {
		res.TimedOut = true
		res.ExitCode = 124
		res.Err = fmt.Errorf("claude run timed out after %s", spec.Timeout)
		return res
	}
	if waitErr != nil {
		if ee, ok := waitErr.(*exec.ExitError); ok {
			res.ExitCode = ee.ExitCode()
		} else {
			res.ExitCode = -1
		}
		if stderrText != "" {
			res.Err = fmt.Errorf("%w: %s", waitErr, stderrText)
		} else {
			res.Err = waitErr
		}
	}
	return res
}

// ParseStreamJSON reads Claude Code `--output-format stream-json` NDJSON lines,
// writes raw lines to logWriter (when non-nil), emits condensed progress events,
// and aggregates session_id, token usage, cost, and final result text.
func ParseStreamJSON(r io.Reader, logWriter io.Writer, onEvent func(StreamEvent)) RunResult {
	var res RunResult
	var lastTS string
	sc := bufio.NewScanner(r)
	// Allow up to 4 MiB per JSON line (large tool outputs / diffs).
	sc.Buffer(make([]byte, 64*1024), 4*1024*1024)

	for sc.Scan() {
		line := sc.Bytes()
		if logWriter != nil {
			_, _ = logWriter.Write(line)
			_, _ = logWriter.Write([]byte{'\n'})
		}

		var env struct {
			Type         string  `json:"type"`
			Subtype      string  `json:"subtype"`
			Timestamp    string  `json:"timestamp"`
			SessionID    string  `json:"session_id"`
			Result       string  `json:"result"`
			TotalCostUSD float64 `json:"total_cost_usd"`
			CostUSD      float64 `json:"cost_usd"`
			Usage        *struct {
				InputTokens         int `json:"input_tokens"`
				OutputTokens        int `json:"output_tokens"`
				CacheReadInputToken int `json:"cache_read_input_tokens"`
			} `json:"usage"`
			Message *struct {
				Content []struct {
					Type string `json:"type"`
					Name string `json:"name"`
					Text string `json:"text"`
				} `json:"content"`
			} `json:"message"`
		}
		if err := json.Unmarshal(line, &env); err != nil {
			continue
		}
		if env.SessionID != "" {
			res.SessionID = env.SessionID
		}
		if env.TotalCostUSD > 0 {
			res.CostUSD = env.TotalCostUSD
		} else if env.CostUSD > 0 {
			res.CostUSD = env.CostUSD
		}
		if env.Usage != nil {
			if env.Usage.InputTokens > res.TokensIn {
				res.TokensIn = env.Usage.InputTokens
			}
			if env.Usage.OutputTokens > res.TokensOut {
				res.TokensOut = env.Usage.OutputTokens
			}
			if env.Usage.CacheReadInputToken > res.TokensCacheRd {
				res.TokensCacheRd = env.Usage.CacheReadInputToken
			}
		}
		if env.Type == "result" && env.Result != "" {
			res.FinalText = env.Result
		}

		// Stamp with the event's own time, never the parse (replay) time. Events
		// without a usable timestamp reuse the last known one; before any
		// timestamp has been seen the TS stays empty.
		if t, err := time.Parse(time.RFC3339Nano, env.Timestamp); err == nil {
			lastTS = t.UTC().Format(time.RFC3339)
		}

		if onEvent != nil {
			summary := summarizeLine(env.Type, env.Subtype, env.Result, env.Message)
			if summary != "" {
				onEvent(StreamEvent{
					TS:        lastTS,
					Type:      env.Type,
					Summary:   summary,
					SessionID: res.SessionID,
				})
			}
		}
	}
	res.LastTS = lastTS
	return res
}

func summarizeLine(typ, subtype, result string, msg *struct {
	Content []struct {
		Type string `json:"type"`
		Name string `json:"name"`
		Text string `json:"text"`
	} `json:"content"`
}) string {
	switch typ {
	case "system":
		if subtype != "" {
			return "system:" + subtype
		}
		return "system"
	case "assistant":
		if msg == nil {
			return ""
		}
		var parts []string
		for _, c := range msg.Content {
			switch c.Type {
			case "tool_use":
				parts = append(parts, "tool:"+c.Name)
			case "text":
				t := strings.TrimSpace(c.Text)
				if len(t) > 120 {
					t = t[:120] + "..."
				}
				if t != "" {
					parts = append(parts, t)
				}
			}
		}
		return strings.Join(parts, " | ")
	case "result":
		t := strings.TrimSpace(result)
		if len(t) > 140 {
			t = t[:140] + "..."
		}
		if t == "" {
			return "result:done"
		}
		return "result: " + t
	default:
		return ""
	}
}
