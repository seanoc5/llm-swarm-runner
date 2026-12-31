package driver

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestClaudeDriver_StreamsNDJSONAndExtractsUsage(t *testing.T) {
	tmp := t.TempDir()
	logPath := filepath.Join(tmp, "run.ndjson")

	// Emit a realistic multi-line Claude stream-json transcript from a stub shell process.
	stub := `printf '%s\n' \
'{"type":"system","subtype":"init","session_id":"sess-xyz-99"}' \
'{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash"},{"type":"text","text":"Running pytest"}]}}' \
'{"type":"result","subtype":"success","session_id":"sess-xyz-99","total_cost_usd":0.18,"usage":{"input_tokens":4200,"output_tokens":310,"cache_read_input_tokens":12000},"result":"PR ready"}'
`
	drv := &ClaudeDriver{
		CmdFactory: func(ctx context.Context, _ RunSpec, _ []string) (*exec.Cmd, error) {
			return exec.CommandContext(ctx, "bash", "-c", stub), nil
		},
	}

	var events []StreamEvent
	res := drv.Run(context.Background(), RunSpec{
		RunID:         "run-1",
		Model:         "claude-sonnet-5-5",
		MaxBudgetUSD:  2.0,
		Prompt:        "fix issue",
		Timeout:       10 * time.Second,
		StreamLogPath: logPath,
	}, func(e StreamEvent) {
		events = append(events, e)
	})

	if res.Err != nil || res.ExitCode != 0 {
		t.Fatalf("Run failed: exit=%d err=%v", res.ExitCode, res.Err)
	}
	if res.SessionID != "sess-xyz-99" {
		t.Errorf("SessionID = %q, want sess-xyz-99", res.SessionID)
	}
	if res.CostUSD != 0.18 || res.TokensIn != 4200 || res.TokensOut != 310 || res.TokensCacheRd != 12000 {
		t.Errorf("unexpected usage: %+v", res)
	}
	if res.FinalText != "PR ready" {
		t.Errorf("FinalText = %q, want PR ready", res.FinalText)
	}
	if len(events) < 3 {
		t.Fatalf("expected >=3 stream events, got %d: %+v", len(events), events)
	}

	raw, err := os.ReadFile(logPath)
	if err != nil || !strings.Contains(string(raw), "sess-xyz-99") {
		t.Fatalf("expected NDJSON written to %s, err=%v", logPath, err)
	}
}

func TestParseStreamJSON_UsesEventTimestamps(t *testing.T) {
	in := strings.Join([]string{
		`{"type":"system","subtype":"init","session_id":"s"}`,
		`{"type":"assistant","timestamp":"2026-12-30T10:00:00.123Z","message":{"content":[{"type":"text","text":"one"}]}}`,
		`{"type":"assistant","timestamp":"2026-12-30T10:07:30Z","message":{"content":[{"type":"text","text":"two"}]}}`,
		`{"type":"result","subtype":"success","result":"done"}`,
	}, "\n") + "\n"
	var got []StreamEvent
	ParseStreamJSON(strings.NewReader(in), nil, func(e StreamEvent) { got = append(got, e) })
	want := []string{"", "2026-12-30T10:00:00Z", "2026-12-30T10:07:30Z", "2026-12-30T10:07:30Z"}
	if len(got) != len(want) {
		t.Fatalf("got %d events, want %d: %+v", len(got), len(want), got)
	}
	for i, w := range want {
		if got[i].TS != w {
			t.Errorf("event %d TS = %q, want %q", i, got[i].TS, w)
		}
	}
}
