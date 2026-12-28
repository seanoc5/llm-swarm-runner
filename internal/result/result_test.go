package result

import "testing"

func TestParse_ValidAndInvalid(t *testing.T) {
	valid := `{
		"schema_version": 1,
		"outcome": "pr_ready",
		"pr_number": 42,
		"head_sha": "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2",
		"risk_claimed": "low",
		"risk_justification": "Isolated parser fix with unit tests.",
		"technical_summary": "Fixed leap-day boundary check.",
		"surprises": [],
		"verification": {"commands_run": ["uv run pytest"], "passed": true, "limitations": ""},
		"workflow_files_modified": [],
		"decisions_needed": [],
		"followups": [
			{"kind": "do", "title": "Rename skipped fixture", "target": "tests/leap.py"},
			{"kind": "decide", "question": "Reject dates < 1900?", "options": ["Reject", "Clamp"]}
		]
	}`
	r, err := Parse([]byte(valid))
	if err != nil {
		t.Fatalf("expected valid result.json, got err: %v", err)
	}
	if r.PRNumber != 42 || r.RiskClaimed != RiskLow || len(r.Followups) != 2 {
		t.Fatalf("unexpected parsed result: %+v", r)
	}

	invalidCases := []struct {
		name string
		raw  string
	}{
		{"wrong_schema", `{"schema_version":2,"outcome":"blocked","technical_summary":"x"}`},
		{"bad_outcome", `{"schema_version":1,"outcome":"yolo","technical_summary":"x"}`},
		{"missing_risk_on_pr_ready", `{"schema_version":1,"outcome":"pr_ready","head_sha":"abc","technical_summary":"x"}`},
		{"bad_followup_kind", `{"schema_version":1,"outcome":"blocked","technical_summary":"x","followups":[{"kind":"other"}]}`},
		{"decide_missing_question", `{"schema_version":1,"outcome":"blocked","technical_summary":"x","followups":[{"kind":"decide"}]}`},
	}
	for _, tc := range invalidCases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := Parse([]byte(tc.raw)); err == nil {
				t.Fatalf("expected validation error for %s", tc.name)
			}
		})
	}
}
