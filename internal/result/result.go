// Package result defines and strictly validates the `.swarm/result.json`
// structured output contract written by headless swarmd workers (ADR 0010).
package result

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
)

const CurrentSchemaVersion = 1

type Outcome string

const (
	OutcomePRReady       Outcome = "pr_ready"
	OutcomeBlocked       Outcome = "blocked"
	OutcomeNoChanges     Outcome = "no_changes"
	OutcomeNeedsDecision Outcome = "needs_decision"
)

type RiskLevel string

const (
	RiskLow    RiskLevel = "low"
	RiskMedium RiskLevel = "medium"
	RiskHigh   RiskLevel = "high"
)

type Verification struct {
	CommandsRun []string `json:"commands_run"`
	Passed      bool     `json:"passed"`
	Limitations string   `json:"limitations"`
}

type Followup struct {
	Kind            string   `json:"kind"` // "do" | "decide"
	Title           string   `json:"title"`
	Target          string   `json:"target,omitempty"`
	Impact          string   `json:"impact,omitempty"`
	Question        string   `json:"question,omitempty"`
	Options         []string `json:"options,omitempty"`
	Recommendation  string   `json:"recommendation,omitempty"`
	DefaultIfSilent string   `json:"default_if_silent,omitempty"`
}

type WorkerResult struct {
	SchemaVersion         int          `json:"schema_version"`
	Outcome               Outcome      `json:"outcome"`
	PRNumber              int          `json:"pr_number"`
	HeadSHA               string       `json:"head_sha"`
	RiskClaimed           RiskLevel    `json:"risk_claimed"`
	RiskJustification     string       `json:"risk_justification"`
	TechnicalSummary      string       `json:"technical_summary"`
	Surprises             []string     `json:"surprises"`
	Verification          Verification `json:"verification"`
	WorkflowFilesModified []string     `json:"workflow_files_modified"`
	DecisionsNeeded       []string     `json:"decisions_needed"`
	Followups             []Followup   `json:"followups"`
}

// LoadFile reads and validates a `.swarm/result.json` file from disk.
func LoadFile(path string) (*WorkerResult, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read result.json %s: %w", path, err)
	}
	return Parse(data)
}

// Parse unmarshals and validates raw JSON bytes against schema v1.
func Parse(data []byte) (*WorkerResult, error) {
	var r WorkerResult
	if err := json.Unmarshal(data, &r); err != nil {
		return nil, fmt.Errorf("parse result.json: %w", err)
	}
	if err := r.Validate(); err != nil {
		return nil, err
	}
	return &r, nil
}

// Validate enforces required fields and allowed enum values.
func (r *WorkerResult) Validate() error {
	var errs []string
	if r.SchemaVersion != CurrentSchemaVersion {
		errs = append(errs, fmt.Sprintf("schema_version must be %d (got %d)", CurrentSchemaVersion, r.SchemaVersion))
	}
	switch r.Outcome {
	case OutcomePRReady, OutcomeBlocked, OutcomeNoChanges, OutcomeNeedsDecision:
	default:
		errs = append(errs, fmt.Sprintf("invalid outcome %q", r.Outcome))
	}
	if strings.TrimSpace(r.TechnicalSummary) == "" {
		errs = append(errs, "technical_summary is required")
	}
	if r.Outcome == OutcomePRReady {
		switch r.RiskClaimed {
		case RiskLow, RiskMedium, RiskHigh:
		default:
			errs = append(errs, fmt.Sprintf("risk_claimed %q must be low, medium, or high for pr_ready", r.RiskClaimed))
		}
		if strings.TrimSpace(r.RiskJustification) == "" {
			errs = append(errs, "risk_justification is required for pr_ready")
		}
		if strings.TrimSpace(r.HeadSHA) == "" {
			errs = append(errs, "head_sha is required for pr_ready")
		}
	}
	for i, f := range r.Followups {
		switch f.Kind {
		case "do":
			if strings.TrimSpace(f.Title) == "" {
				errs = append(errs, fmt.Sprintf("followups[%d].title is required for kind=do", i))
			}
		case "decide":
			if strings.TrimSpace(f.Question) == "" {
				errs = append(errs, fmt.Sprintf("followups[%d].question is required for kind=decide", i))
			}
		default:
			errs = append(errs, fmt.Sprintf("followups[%d].kind %q must be do or decide", i, f.Kind))
		}
	}
	if len(errs) > 0 {
		return errors.New("invalid result.json: " + strings.Join(errs, "; "))
	}
	return nil
}
