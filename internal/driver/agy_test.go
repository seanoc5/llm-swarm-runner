package driver

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestBuildAgyArgs_PlacesPrintPromptLast(t *testing.T) {
	args := BuildAgyArgs(RunSpec{
		Model:         "gemini-4-neon-high",
		ResumeSession: "conv-42",
		Prompt:        "fix issue #7",
	})
	want := []string{
		"agy",
		"--no-server",
		"--dangerously-skip-permissions",
		"--output-format", "stream-json",
		"--model", "gemini-4-neon-high",
		"--conversation", "conv-42",
		"--print", "fix issue #7",
	}
	if !slices.Equal(args, want) {
		t.Fatalf("BuildAgyArgs = %v, want %v", args, want)
	}
}

func TestAgyDriver_StreamsNDJSONAndExtractsUsage(t *testing.T) {
	tmp := t.TempDir()
	logPath := filepath.Join(tmp, "agy-run.ndjson")

	// Realistic multi-line `agy --output-format stream-json` transcript captured from container run.
	stub := `printf '%s\n' \
'{"event":"init","conversation_id":"5c1e955a-5ad4-43bf-8341-899c9bc2d9d6","init":{"cwd":"/workspace","permission_mode":"always-proceed"}}' \
'{"event":"step_update","step_update":{"conversation_id":"5c1e955a-5ad4-43bf-8341-899c9bc2d9d6","step_index":0,"state":"DONE","step_type":"user_input"}}' \
'{"event":"step_update","step_update":{"conversation_id":"5c1e955a-5ad4-43bf-8341-899c9bc2d9d6","step_index":1,"state":"DONE","step_type":"agent_response","usage":{"input_tokens":11599,"output_tokens":76,"cache_read_tokens":0}}}' \
'{"event":"step_update","step_update":{"conversation_id":"5c1e955a-5ad4-43bf-8341-899c9bc2d9d6","step_index":2,"state":"ACTIVE","step_type":"tool","tool_name":"run_command"}}' \
'{"event":"step_update","step_update":{"conversation_id":"5c1e955a-5ad4-43bf-8341-899c9bc2d9d6","step_index":3,"state":"ACTIVE","step_type":"agent_response","text_delta":"DONE"}}' \
'{"event":"result","result":{"conversation_id":"5c1e955a-5ad4-43bf-8341-899c9bc2d9d6","status":"SUCCESS","response":"DONE\n","usage":{"input_tokens":13903,"output_tokens":82,"cache_read_tokens":9405}}}'
`
	var capturedSpec RunSpec
	var capturedArgs []string
	drv := &AgyDriver{
		CmdFactory: func(ctx context.Context, spec RunSpec, innerArgs []string) (*exec.Cmd, error) {
			capturedSpec = spec
			capturedArgs = innerArgs
			return exec.CommandContext(ctx, "bash", "-c", stub), nil
		},
	}

	var events []StreamEvent
	res := drv.Run(context.Background(), RunSpec{
		RunID:             "run-agy-1",
		Model:             "gemini-4-neon-high",
		Prompt:            "fix issue",
		Timeout:           10 * time.Second,
		StreamLogPath:     logPath,
		AgyOAuthTokenPath: "/home/sean/.gemini/antigravity-cli/antigravity-oauth-token",
		// Verify defense-in-depth stripping of Claude creds/API key.
		AnthropicAPIKey: "sk-must-be-stripped",
		ClaudeDir:       "/home/sean/.claude",
		ClaudeStateFile: "/home/sean/.claude.json",
	}, func(e StreamEvent) {
		events = append(events, e)
	})

	if res.Err != nil || res.ExitCode != 0 {
		t.Fatalf("Run failed: exit=%d err=%v", res.ExitCode, res.Err)
	}
	if capturedSpec.AnthropicAPIKey != "" || capturedSpec.ClaudeDir != "" || capturedSpec.ClaudeStateFile != "" {
		t.Errorf("Claude credentials/key leaked to agy CmdFactory: %+v", capturedSpec)
	}
	if len(capturedArgs) < 2 || capturedArgs[0] != "agy" || capturedArgs[len(capturedArgs)-2] != "--print" {
		t.Errorf("unexpected agy args: %v", capturedArgs)
	}
	if res.SessionID != "5c1e955a-5ad4-43bf-8341-899c9bc2d9d6" {
		t.Errorf("SessionID = %q, want 5c1e955a-5ad4-43bf-8341-899c9bc2d9d6", res.SessionID)
	}
	if res.TokensIn != 13903 || res.TokensOut != 82 || res.TokensCacheRd != 9405 {
		t.Errorf("unexpected usage: in=%d out=%d cache=%d", res.TokensIn, res.TokensOut, res.TokensCacheRd)
	}
	if res.FinalText != "DONE\n" {
		t.Errorf("FinalText = %q, want %q", res.FinalText, "DONE\n")
	}

	var summaries []string
	for _, ev := range events {
		summaries = append(summaries, ev.Summary)
	}
	joined := strings.Join(summaries, " | ")
	for _, want := range []string{"system:init", "tool:run_command", "DONE", "result: DONE"} {
		if !strings.Contains(joined, want) {
			t.Errorf("missing expected stream summary %q in %q", want, joined)
		}
	}

	raw, err := os.ReadFile(logPath)
	if err != nil || !strings.Contains(string(raw), "5c1e955a-5ad4-43bf-8341-899c9bc2d9d6") {
		t.Fatalf("expected NDJSON written to %s, err=%v", logPath, err)
	}
}

func TestAgyDriver_NonSuccessResultReturnsError(t *testing.T) {
	stub := `printf '%s\n' '{"event":"result","result":{"conversation_id":"c1","status":"ERROR","error":"quota exceeded"}}'`
	drv := &AgyDriver{
		CmdFactory: func(ctx context.Context, _ RunSpec, _ []string) (*exec.Cmd, error) {
			return exec.CommandContext(ctx, "bash", "-c", stub), nil
		},
	}
	res := drv.Run(context.Background(), RunSpec{Prompt: "hi"}, nil)
	if res.Err == nil || !strings.Contains(res.Err.Error(), "quota exceeded") {
		t.Fatalf("expected error from non-SUCCESS result status, got %+v", res)
	}
}

func TestAgyDriver_RefusesMissingOAuthToken(t *testing.T) {
	drv := NewAgyDriver()
	res := drv.Run(context.Background(), RunSpec{
		Image:        "llm-swarm-runner:latest",
		WorktreePath: "/tmp/wt",
		Prompt:       "hi",
	}, nil)
	if res.Err == nil || !strings.Contains(res.Err.Error(), "antigravity-oauth-token") {
		t.Fatalf("expected missing OAuth token refusal, got %+v", res)
	}
}

func TestAgyDriver_LiveDockerOAuth(t *testing.T) {
	if os.Getenv("SWARMD_LIVE_AGY_DOCKER") != "1" {
		t.Skip("set SWARMD_LIVE_AGY_DOCKER=1 to run live Docker agy OAuth smoke test")
	}
	home, err := os.UserHomeDir()
	if err != nil {
		t.Fatal(err)
	}
	tok := DefaultAgyOAuthTokenPath(home)
	if !HasReadableFile(tok) {
		t.Fatalf("missing host OAuth token %s", tok)
	}
	jetski := DefaultAgyJetskiStatePath(home)
	if !HasReadableFile(jetski) {
		jetski = ""
	}
	binPath, _ := exec.LookPath("agy")
	if binPath != "" {
		if r, err := filepath.EvalSymlinks(binPath); err == nil {
			binPath = r
		}
	}
	epPath, _ := filepath.Abs(filepath.Join("..", "..", "entrypoint.sh"))
	wt := t.TempDir()
	logPath := filepath.Join(t.TempDir(), "live-agy.ndjson")

	var events []StreamEvent
	drv := NewAgyDriver()
	res := drv.Run(context.Background(), RunSpec{
		RunID:              "live-smoke",
		ContainerName:      "swarm-agy-smoke-test",
		WorktreePath:       wt,
		AgyBinaryPath:      binPath,
		AgyOAuthTokenPath:  tok,
		AgyJetskiStatePath: jetski,
		AgyEntrypointPath:  epPath,
		SandboxProfile:     "no-dood",
		Image:              "llm-swarm-runner:latest",
		CPUs:               2,
		Memory:             "4g",
		Prompt:             "Verify GEMINI_API_KEY is unset and reply with exactly AGY_OAUTH_OK.",
		Timeout:            60 * time.Second,
		StreamLogPath:      logPath,
	}, func(e StreamEvent) {
		events = append(events, e)
	})
	if res.Err != nil || res.ExitCode != 0 {
		t.Fatalf("live agy Docker run failed: exit=%d err=%v final=%q", res.ExitCode, res.Err, res.FinalText)
	}
	if res.SessionID == "" {
		t.Errorf("expected non-empty SessionID")
	}
	if res.TokensIn == 0 {
		t.Errorf("expected non-zero TokensIn, got %+v", res)
	}
	if !strings.Contains(res.FinalText, "AGY_OAUTH_OK") {
		t.Errorf("unexpected FinalText: %q", res.FinalText)
	}
	t.Logf("live agy OAuth OK: session=%s tokens_in=%d tokens_out=%d events=%d duration=%s final=%q",
		res.SessionID, res.TokensIn, res.TokensOut, len(events), res.Duration.Round(time.Millisecond), strings.TrimSpace(res.FinalText))
}
