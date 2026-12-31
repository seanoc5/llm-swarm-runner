// Package store implements the local SQLite (WAL mode) state store for swarmd.
// All state transitions execute in ACID transactions (BEGIN IMMEDIATE),
// replacing the legacy .swarm/ marker files, lock files, and JSONL stores.
package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	_ "modernc.org/sqlite"
)

const schemaSQL = `
CREATE TABLE IF NOT EXISTS projects (
    id              TEXT PRIMARY KEY,
    local_path      TEXT NOT NULL UNIQUE,
    config_sha      TEXT NOT NULL,
    paused          INTEGER NOT NULL DEFAULT 0,
    last_rest_etag  TEXT NOT NULL DEFAULT '',
    last_synced_at  TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS project_sync (
    project_id      TEXT PRIMARY KEY REFERENCES projects(id),
    issues_read     INTEGER NOT NULL DEFAULT 0,
    issues_total    INTEGER NOT NULL DEFAULT 0,
    prs_read        INTEGER NOT NULL DEFAULT 0,
    prs_total       INTEGER NOT NULL DEFAULT 0,
    full_read       INTEGER NOT NULL DEFAULT 0,
    capped          INTEGER NOT NULL DEFAULT 0,
    last_full_at    TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS issues (
    project_id      TEXT NOT NULL REFERENCES projects(id),
    number          INTEGER NOT NULL,
    state           TEXT NOT NULL,
    title           TEXT NOT NULL,
    labels_json     TEXT NOT NULL DEFAULT '[]',
    depends_on_json TEXT NOT NULL DEFAULT '[]',
    worktree_path   TEXT NOT NULL DEFAULT '',
    branch_name     TEXT NOT NULL DEFAULT '',
    container_id    TEXT NOT NULL DEFAULT '',
    retry_count     INTEGER NOT NULL DEFAULT 0,
    updated_at      TEXT NOT NULL,
    PRIMARY KEY (project_id, number)
);

CREATE TABLE IF NOT EXISTS runs (
    id              TEXT PRIMARY KEY,
    project_id      TEXT NOT NULL REFERENCES projects(id),
    issue_number    INTEGER NOT NULL DEFAULT 0,
    pr_number       INTEGER NOT NULL DEFAULT 0,
    kind            TEXT NOT NULL,
    driver          TEXT NOT NULL,
    model           TEXT NOT NULL DEFAULT '',
    session_id      TEXT NOT NULL DEFAULT '',
    head_sha        TEXT NOT NULL DEFAULT '',
    status          TEXT NOT NULL,
    exit_code       INTEGER NOT NULL DEFAULT 0,
    cost_usd        REAL NOT NULL DEFAULT 0,
    tokens_in       INTEGER NOT NULL DEFAULT 0,
    tokens_out      INTEGER NOT NULL DEFAULT 0,
    tokens_cache_rd INTEGER NOT NULL DEFAULT 0,
    duration_secs   INTEGER NOT NULL DEFAULT 0,
    stream_log_path TEXT NOT NULL DEFAULT '',
    result_json     TEXT NOT NULL DEFAULT '',
    started_at      TEXT NOT NULL,
    finished_at     TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS pull_requests (
    project_id      TEXT NOT NULL REFERENCES projects(id),
    number          INTEGER NOT NULL,
    issue_number    INTEGER NOT NULL DEFAULT 0,
    head_sha        TEXT NOT NULL,
    base_branch     TEXT NOT NULL,
    is_draft        INTEGER NOT NULL DEFAULT 0,
    mergeable       TEXT NOT NULL DEFAULT 'UNKNOWN',
    ci_state        TEXT NOT NULL DEFAULT 'PENDING',
    check_runs_etag TEXT NOT NULL DEFAULT '',
    rollup_state    TEXT NOT NULL DEFAULT '',
    risk_claimed    TEXT NOT NULL DEFAULT '',
    risk_effective  TEXT NOT NULL DEFAULT '',
    risk_reasons    TEXT NOT NULL DEFAULT '[]',
    hold_reason     TEXT NOT NULL DEFAULT '',
    fsm_state       TEXT NOT NULL,
    desk_worded_sha TEXT NOT NULL DEFAULT '',
    updated_at      TEXT NOT NULL,
    head_ref        TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (project_id, number)
);

CREATE TABLE IF NOT EXISTS decisions (
    id              TEXT PRIMARY KEY,
    project_id      TEXT NOT NULL REFERENCES projects(id),
    kind            TEXT NOT NULL,
    ref_type        TEXT NOT NULL DEFAULT '',
    ref_id          TEXT NOT NULL DEFAULT '',
    pinned_sha      TEXT NOT NULL DEFAULT '',
    status          TEXT NOT NULL,
    check_cmd       TEXT NOT NULL DEFAULT '',
    facts_json      TEXT NOT NULL,
    options_json    TEXT NOT NULL,
    resolution_json TEXT NOT NULL DEFAULT '',
    created_at      TEXT NOT NULL,
    updated_at      TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS desk_outbox (
    seq             INTEGER PRIMARY KEY AUTOINCREMENT,
    event_id        TEXT NOT NULL UNIQUE,
    event_type      TEXT NOT NULL,
    payload_json    TEXT NOT NULL,
    created_at      TEXT NOT NULL,
    delivered_at    TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS commands_applied (
    command_id      TEXT PRIMARY KEY,
    decision_id     TEXT NOT NULL DEFAULT '',
    command_type    TEXT NOT NULL,
    actor           TEXT NOT NULL,
    pinned_sha      TEXT NOT NULL DEFAULT '',
    payload_json    TEXT NOT NULL DEFAULT '{}',
    status          TEXT NOT NULL,
    result_json     TEXT NOT NULL DEFAULT '{}',
    applied_at      TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS events (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    ts              TEXT NOT NULL,
    project_id      TEXT NOT NULL DEFAULT '',
    category        TEXT NOT NULL,
    payload_json    TEXT NOT NULL DEFAULT '{}'
);

CREATE INDEX IF NOT EXISTS idx_issues_state ON issues(project_id, state);
CREATE INDEX IF NOT EXISTS idx_runs_project_issue ON runs(project_id, issue_number, started_at);
CREATE INDEX IF NOT EXISTS idx_prs_fsm_state ON pull_requests(project_id, fsm_state);
CREATE INDEX IF NOT EXISTS idx_decisions_status ON decisions(status, created_at);
CREATE INDEX IF NOT EXISTS idx_outbox_undelivered ON desk_outbox(delivered_at, seq);
CREATE INDEX IF NOT EXISTS idx_events_ts ON events(ts);
`

// ErrAlreadyApplied is returned when a command_id was already recorded in commands_applied.
var ErrAlreadyApplied = errors.New("command already applied")

// Store wraps the SQLite database connection pool.
type Store struct {
	db *sql.DB
}

// Open opens (or creates) the SQLite database in WAL mode with foreign keys enabled
// and runs idempotent schema migrations.
func Open(path string) (*Store, error) {
	if path != ":memory:" {
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			return nil, fmt.Errorf("create db dir: %w", err)
		}
	}
	dsn := path
	if path == ":memory:" {
		dsn = "file:memdb?mode=memory&cache=shared&_pragma=foreign_keys(ON)&_pragma=busy_timeout(5000)"
	} else {
		dsn = fmt.Sprintf("file:%s?_pragma=journal_mode(WAL)&_pragma=synchronous(NORMAL)&_pragma=busy_timeout(5000)&_pragma=foreign_keys(ON)", path)
	}
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open sqlite %s: %w", path, err)
	}
	// SQLite handles concurrent readers best with a single writer connection in Go.
	db.SetMaxOpenConns(1)

	if _, err := db.Exec(schemaSQL); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("migrate sqlite schema: %w", err)
	}
	if err := migratePullRequestColumns(db); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("migrate pull_requests columns: %w", err)
	}
	return &Store{db: db}, nil
}

func migratePullRequestColumns(db *sql.DB) error {
	rows, err := db.Query(`PRAGMA table_info(pull_requests)`)
	if err != nil {
		return err
	}
	cols := make(map[string]bool)
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull int
		var dflt sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err != nil {
			_ = rows.Close()
			return err
		}
		cols[name] = true
	}
	if err := rows.Close(); err != nil {
		return err
	}
	if !cols["check_runs_etag"] {
		if _, err := db.Exec(`ALTER TABLE pull_requests ADD COLUMN check_runs_etag TEXT NOT NULL DEFAULT ''`); err != nil {
			return err
		}
	}
	if !cols["rollup_state"] {
		if _, err := db.Exec(`ALTER TABLE pull_requests ADD COLUMN rollup_state TEXT NOT NULL DEFAULT ''`); err != nil {
			return err
		}
	}
	if !cols["head_ref"] {
		if _, err := db.Exec(`ALTER TABLE pull_requests ADD COLUMN head_ref TEXT NOT NULL DEFAULT ''`); err != nil {
			return err
		}
	}
	return nil
}

// Close closes the underlying database.
func (s *Store) Close() error {
	return s.db.Close()
}

// DB exposes the underlying *sql.DB for advanced queries/tests.
func (s *Store) DB() *sql.DB {
	return s.db
}

// WithTx executes fn inside a serialized SQLite transaction (MaxOpenConns=1).
func (s *Store) WithTx(ctx context.Context, fn func(tx *sql.Tx) error) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin tx: %w", err)
	}
	if err := fn(tx); err != nil {
		_ = tx.Rollback()
		return err
	}
	return tx.Commit()
}

// BeginTx starts a standard sql.Tx (serialized via MaxOpenConns=1).
func (s *Store) BeginTx(ctx context.Context) (*sql.Tx, error) {
	return s.db.BeginTx(ctx, nil)
}

func nowRFC3339() string {
	return time.Now().UTC().Format(time.RFC3339Nano)
}

// --- Domain rows -------------------------------------------------------------

type Project struct {
	ID           string `json:"id"`
	LocalPath    string `json:"local_path"`
	ConfigSHA    string `json:"config_sha"`
	Paused       bool   `json:"paused"`
	LastRestETag string `json:"last_rest_etag"`
	LastSyncedAt string `json:"last_synced_at"`
	// Slug is the resolved display slug; filled by the control server, not persisted.
	Slug string `json:"slug,omitempty"`
	// Sync is the latest GitHub read coverage; filled by the control server from project_sync.
	Sync *SyncStats `json:"sync,omitempty"`
}

// SyncStats is how much of a repo's open issues/PRs the last sync read ("read N of M").
type SyncStats struct {
	IssuesRead  int `json:"issues_read"`
	IssuesTotal int `json:"issues_total"`
	PRsRead     int `json:"prs_read"`
	PRsTotal    int `json:"prs_total"`
	// FullRead is true when the last read covered every open issue (not an incremental one).
	FullRead bool `json:"full_read"`
	// Capped is true when the page safety cap truncated the last read.
	Capped     bool   `json:"capped"`
	LastFullAt string `json:"last_full_at,omitempty"`
}

type Issue struct {
	ProjectID    string   `json:"project_id"`
	Number       int      `json:"number"`
	State        string   `json:"state"`
	Title        string   `json:"title"`
	Labels       []string `json:"labels"`
	DependsOn    []int    `json:"depends_on"`
	WorktreePath string   `json:"worktree_path"`
	BranchName   string   `json:"branch_name"`
	ContainerID  string   `json:"container_id"`
	RetryCount   int      `json:"retry_count"`
	UpdatedAt    string   `json:"updated_at"`
}

type Run struct {
	ID            string  `json:"id"`
	ProjectID     string  `json:"project_id"`
	IssueNumber   int     `json:"issue_number"`
	PRNumber      int     `json:"pr_number"`
	Kind          string  `json:"kind"`
	Driver        string  `json:"driver"`
	Model         string  `json:"model"`
	SessionID     string  `json:"session_id"`
	HeadSHA       string  `json:"head_sha"`
	Status        string  `json:"status"`
	ExitCode      int     `json:"exit_code"`
	CostUSD       float64 `json:"cost_usd"`
	TokensIn      int     `json:"tokens_in"`
	TokensOut     int     `json:"tokens_out"`
	TokensCacheRd int     `json:"tokens_cache_rd"`
	DurationSecs  int     `json:"duration_secs"`
	StreamLogPath string  `json:"stream_log_path"`
	ResultJSON    string  `json:"result_json"`
	StartedAt     string  `json:"started_at"`
	FinishedAt    string  `json:"finished_at"`
}

type PullRequest struct {
	ProjectID     string   `json:"project_id"`
	Number        int      `json:"number"`
	IssueNumber   int      `json:"issue_number"`
	HeadSHA       string   `json:"head_sha"`
	BaseBranch    string   `json:"base_branch"`
	IsDraft       bool     `json:"is_draft"`
	Mergeable     string   `json:"mergeable"`
	CIState       string   `json:"ci_state"`
	CheckRunsETag string   `json:"check_runs_etag,omitempty"`
	RollupState   string   `json:"rollup_state,omitempty"`
	RiskClaimed   string   `json:"risk_claimed"`
	RiskEffective string   `json:"risk_effective"`
	RiskReasons   []string `json:"risk_reasons"`
	HoldReason    string   `json:"hold_reason"`
	FSMState      string   `json:"fsm_state"`
	DeskWordedSHA string   `json:"desk_worded_sha"`
	UpdatedAt     string   `json:"updated_at"`
	HeadRef       string   `json:"head_ref,omitempty"` // GitHub head branch; empty until a sync records it
}

type DecisionOption struct {
	Key          string `json:"key"`
	CommandType  string `json:"command_type"`
	PinnedSHA    string `json:"pinned_sha,omitempty"`
	RequiresNote bool   `json:"requires_note,omitempty"`
}

type Decision struct {
	ID             string           `json:"id"`
	ProjectID      string           `json:"project_id"`
	Kind           string           `json:"kind"`
	RefType        string           `json:"ref_type"`
	RefID          string           `json:"ref_id"`
	PinnedSHA      string           `json:"pinned_sha"`
	Status         string           `json:"status"`
	CheckCmd       string           `json:"check_cmd"`
	FactsJSON      string           `json:"facts_json"`
	Options        []DecisionOption `json:"options"`
	ResolutionJSON string           `json:"resolution_json"`
	CreatedAt      string           `json:"created_at"`
	UpdatedAt      string           `json:"updated_at"`
}

type OutboxEvent struct {
	Seq         int64  `json:"seq"`
	EventID     string `json:"event_id"`
	EventType   string `json:"event_type"`
	PayloadJSON string `json:"payload_json"`
	CreatedAt   string `json:"created_at"`
	DeliveredAt string `json:"delivered_at"`
}

type CommandApplied struct {
	CommandID   string `json:"command_id"`
	DecisionID  string `json:"decision_id"`
	CommandType string `json:"command_type"`
	Actor       string `json:"actor"`
	PinnedSHA   string `json:"pinned_sha"`
	PayloadJSON string `json:"payload_json"`
	Status      string `json:"status"`
	ResultJSON  string `json:"result_json"`
	AppliedAt   string `json:"applied_at"`
}

type Event struct {
	ID          int64  `json:"id"`
	TS          string `json:"ts"`
	ProjectID   string `json:"project_id"`
	Category    string `json:"category"`
	PayloadJSON string `json:"payload_json"`
}

// --- Projects ----------------------------------------------------------------

func (s *Store) UpsertProject(ctx context.Context, p Project) error {
	paused := 0
	if p.Paused {
		paused = 1
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO projects(id, local_path, config_sha, paused, last_rest_etag, last_synced_at)
		VALUES(?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			local_path = excluded.local_path,
			config_sha = excluded.config_sha,
			paused = excluded.paused,
			last_rest_etag = CASE WHEN excluded.last_rest_etag != '' THEN excluded.last_rest_etag ELSE projects.last_rest_etag END,
			last_synced_at = CASE WHEN excluded.last_synced_at != '' THEN excluded.last_synced_at ELSE projects.last_synced_at END
	`, p.ID, p.LocalPath, p.ConfigSHA, paused, p.LastRestETag, p.LastSyncedAt)
	return err
}

func (s *Store) UpdateProjectSync(ctx context.Context, projectID, restETag string) error {
	_, err := s.db.ExecContext(ctx,
		`UPDATE projects SET last_rest_etag = ?, last_synced_at = ? WHERE id = ?`,
		restETag, nowRFC3339(), projectID)
	return err
}

// SetSyncStats records the read coverage of a project's latest sync. last_full_at only
// advances when st.FullRead is true.
func (s *Store) SetSyncStats(ctx context.Context, projectID string, st SyncStats) error {
	lastFull := ""
	if st.FullRead {
		lastFull = nowRFC3339()
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO project_sync(project_id, issues_read, issues_total, prs_read, prs_total, full_read, capped, last_full_at)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(project_id) DO UPDATE SET
			issues_read = excluded.issues_read, issues_total = excluded.issues_total,
			prs_read = excluded.prs_read, prs_total = excluded.prs_total,
			full_read = excluded.full_read, capped = excluded.capped,
			last_full_at = CASE WHEN excluded.last_full_at != '' THEN excluded.last_full_at ELSE project_sync.last_full_at END
	`, projectID, st.IssuesRead, st.IssuesTotal, st.PRsRead, st.PRsTotal, boolInt(st.FullRead), boolInt(st.Capped), lastFull)
	return err
}

// GetSyncStats returns the recorded read coverage per project id.
func (s *Store) GetSyncStats(ctx context.Context) (map[string]SyncStats, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT project_id, issues_read, issues_total, prs_read, prs_total, full_read, capped, last_full_at FROM project_sync`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make(map[string]SyncStats)
	for rows.Next() {
		var id string
		var st SyncStats
		var full, capped int
		if err := rows.Scan(&id, &st.IssuesRead, &st.IssuesTotal, &st.PRsRead, &st.PRsTotal, &full, &capped, &st.LastFullAt); err != nil {
			return nil, err
		}
		st.FullRead, st.Capped = full != 0, capped != 0
		out[id] = st
	}
	return out, rows.Err()
}

// HasRunForPR reports whether swarmd itself recorded a worker run that produced this PR.
func (s *Store) HasRunForPR(ctx context.Context, projectID string, prNumber int) (bool, error) {
	var n int
	err := s.db.QueryRowContext(ctx,
		`SELECT COUNT(1) FROM runs WHERE project_id = ? AND pr_number = ?`, projectID, prNumber).Scan(&n)
	return n > 0, err
}

func boolInt(b bool) int {
	if b {
		return 1
	}
	return 0
}

func (s *Store) ListProjects(ctx context.Context) ([]Project, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT id, local_path, config_sha, paused, last_rest_etag, last_synced_at FROM projects ORDER BY id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Project
	for rows.Next() {
		var p Project
		var paused int
		if err := rows.Scan(&p.ID, &p.LocalPath, &p.ConfigSHA, &paused, &p.LastRestETag, &p.LastSyncedAt); err != nil {
			return nil, err
		}
		p.Paused = paused != 0
		out = append(out, p)
	}
	return out, rows.Err()
}

// --- Issues ------------------------------------------------------------------

func (s *Store) UpsertIssue(ctx context.Context, iss Issue) error {
	if iss.UpdatedAt == "" {
		iss.UpdatedAt = nowRFC3339()
	}
	labelsJSON, _ := json.Marshal(nonNilStrings(iss.Labels))
	depsJSON, _ := json.Marshal(nonNilInts(iss.DependsOn))
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO issues(project_id, number, state, title, labels_json, depends_on_json, worktree_path, branch_name, container_id, retry_count, updated_at)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(project_id, number) DO UPDATE SET
			state = excluded.state,
			title = excluded.title,
			labels_json = excluded.labels_json,
			depends_on_json = excluded.depends_on_json,
			worktree_path = excluded.worktree_path,
			branch_name = excluded.branch_name,
			container_id = excluded.container_id,
			retry_count = excluded.retry_count,
			updated_at = excluded.updated_at
	`, iss.ProjectID, iss.Number, iss.State, iss.Title, string(labelsJSON), string(depsJSON),
		iss.WorktreePath, iss.BranchName, iss.ContainerID, iss.RetryCount, iss.UpdatedAt)
	return err
}

func (s *Store) GetIssue(ctx context.Context, projectID string, number int) (*Issue, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT project_id, number, state, title, labels_json, depends_on_json, worktree_path, branch_name, container_id, retry_count, updated_at
		FROM issues WHERE project_id = ? AND number = ?`, projectID, number)
	return scanIssue(row)
}

func (s *Store) ListIssues(ctx context.Context, projectID string, states ...string) ([]Issue, error) {
	query := `SELECT project_id, number, state, title, labels_json, depends_on_json, worktree_path, branch_name, container_id, retry_count, updated_at FROM issues`
	var args []any
	where := ""
	if projectID != "" {
		where = " WHERE project_id = ?"
		args = append(args, projectID)
	}
	if len(states) > 0 {
		if where == "" {
			where = " WHERE state IN ("
		} else {
			where += " AND state IN ("
		}
		for i, st := range states {
			if i > 0 {
				where += ","
			}
			where += "?"
			args = append(args, st)
		}
		where += ")"
	}
	rows, err := s.db.QueryContext(ctx, query+where+" ORDER BY project_id, number", args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Issue
	for rows.Next() {
		iss, err := scanIssue(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *iss)
	}
	return out, rows.Err()
}

type scanner interface {
	Scan(dest ...any) error
}

func scanIssue(sc scanner) (*Issue, error) {
	var iss Issue
	var labelsStr, depsStr string
	if err := sc.Scan(&iss.ProjectID, &iss.Number, &iss.State, &iss.Title, &labelsStr, &depsStr,
		&iss.WorktreePath, &iss.BranchName, &iss.ContainerID, &iss.RetryCount, &iss.UpdatedAt); err != nil {
		return nil, err
	}
	_ = json.Unmarshal([]byte(labelsStr), &iss.Labels)
	_ = json.Unmarshal([]byte(depsStr), &iss.DependsOn)
	return &iss, nil
}

// --- Runs --------------------------------------------------------------------

func (s *Store) InsertRun(ctx context.Context, r Run) error {
	if r.StartedAt == "" {
		r.StartedAt = nowRFC3339()
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO runs(id, project_id, issue_number, pr_number, kind, driver, model, session_id, head_sha,
			status, exit_code, cost_usd, tokens_in, tokens_out, tokens_cache_rd, duration_secs,
			stream_log_path, result_json, started_at, finished_at)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	`, r.ID, r.ProjectID, r.IssueNumber, r.PRNumber, r.Kind, r.Driver, r.Model, r.SessionID, r.HeadSHA,
		r.Status, r.ExitCode, r.CostUSD, r.TokensIn, r.TokensOut, r.TokensCacheRd, r.DurationSecs,
		r.StreamLogPath, r.ResultJSON, r.StartedAt, r.FinishedAt)
	return err
}

func (s *Store) FinishRun(ctx context.Context, r Run) error {
	if r.FinishedAt == "" {
		r.FinishedAt = nowRFC3339()
	}
	_, err := s.db.ExecContext(ctx, `
		UPDATE runs SET
			session_id = CASE WHEN ? != '' THEN ? ELSE session_id END,
			head_sha = CASE WHEN ? != '' THEN ? ELSE head_sha END,
			pr_number = CASE WHEN ? != 0 THEN ? ELSE pr_number END,
			status = ?, exit_code = ?, cost_usd = ?,
			tokens_in = ?, tokens_out = ?, tokens_cache_rd = ?,
			duration_secs = ?, result_json = ?, finished_at = ?
		WHERE id = ?
	`, r.SessionID, r.SessionID, r.HeadSHA, r.HeadSHA, r.PRNumber, r.PRNumber,
		r.Status, r.ExitCode, r.CostUSD, r.TokensIn, r.TokensOut, r.TokensCacheRd,
		r.DurationSecs, r.ResultJSON, r.FinishedAt, r.ID)
	return err
}

func (s *Store) LatestRunForIssue(ctx context.Context, projectID string, issueNumber int) (*Run, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT id, project_id, issue_number, pr_number, kind, driver, model, session_id, head_sha,
			status, exit_code, cost_usd, tokens_in, tokens_out, tokens_cache_rd, duration_secs,
			stream_log_path, result_json, started_at, finished_at
		FROM runs WHERE project_id = ? AND issue_number = ?
		ORDER BY started_at DESC LIMIT 1`, projectID, issueNumber)
	return scanRun(row)
}

func (s *Store) ListRuns(ctx context.Context, limit int) ([]Run, error) {
	if limit <= 0 {
		limit = 50
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, project_id, issue_number, pr_number, kind, driver, model, session_id, head_sha,
			status, exit_code, cost_usd, tokens_in, tokens_out, tokens_cache_rd, duration_secs,
			stream_log_path, result_json, started_at, finished_at
		FROM runs ORDER BY started_at DESC LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Run
	for rows.Next() {
		r, err := scanRun(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *r)
	}
	return out, rows.Err()
}

func scanRun(sc scanner) (*Run, error) {
	var r Run
	if err := sc.Scan(&r.ID, &r.ProjectID, &r.IssueNumber, &r.PRNumber, &r.Kind, &r.Driver, &r.Model,
		&r.SessionID, &r.HeadSHA, &r.Status, &r.ExitCode, &r.CostUSD, &r.TokensIn, &r.TokensOut,
		&r.TokensCacheRd, &r.DurationSecs, &r.StreamLogPath, &r.ResultJSON, &r.StartedAt, &r.FinishedAt); err != nil {
		return nil, err
	}
	return &r, nil
}

// --- Pull Requests -----------------------------------------------------------

func (s *Store) UpsertPullRequest(ctx context.Context, pr PullRequest) error {
	if pr.UpdatedAt == "" {
		pr.UpdatedAt = nowRFC3339()
	}
	draft := 0
	if pr.IsDraft {
		draft = 1
	}
	reasonsJSON, _ := json.Marshal(nonNilStrings(pr.RiskReasons))
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO pull_requests(project_id, number, issue_number, head_sha, base_branch, is_draft, mergeable,
			ci_state, check_runs_etag, rollup_state, risk_claimed, risk_effective, risk_reasons, hold_reason, fsm_state, desk_worded_sha, updated_at, head_ref)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(project_id, number) DO UPDATE SET
			issue_number = CASE WHEN excluded.issue_number != 0 THEN excluded.issue_number ELSE pull_requests.issue_number END,
			head_sha = excluded.head_sha,
			base_branch = excluded.base_branch,
			is_draft = excluded.is_draft,
			mergeable = excluded.mergeable,
			ci_state = excluded.ci_state,
			check_runs_etag = excluded.check_runs_etag,
			rollup_state = excluded.rollup_state,
			risk_claimed = CASE WHEN excluded.risk_claimed != '' THEN excluded.risk_claimed ELSE pull_requests.risk_claimed END,
			risk_effective = CASE WHEN excluded.risk_effective != '' THEN excluded.risk_effective ELSE pull_requests.risk_effective END,
			risk_reasons = CASE WHEN excluded.risk_reasons != '[]' THEN excluded.risk_reasons ELSE pull_requests.risk_reasons END,
			hold_reason = excluded.hold_reason,
			fsm_state = excluded.fsm_state,
			desk_worded_sha = CASE WHEN excluded.desk_worded_sha != '' THEN excluded.desk_worded_sha ELSE pull_requests.desk_worded_sha END,
			head_ref = CASE WHEN excluded.head_ref != '' THEN excluded.head_ref ELSE pull_requests.head_ref END,
			updated_at = excluded.updated_at
	`, pr.ProjectID, pr.Number, pr.IssueNumber, pr.HeadSHA, pr.BaseBranch, draft, pr.Mergeable,
		pr.CIState, pr.CheckRunsETag, pr.RollupState, pr.RiskClaimed, pr.RiskEffective, string(reasonsJSON), pr.HoldReason,
		pr.FSMState, pr.DeskWordedSHA, pr.UpdatedAt, pr.HeadRef)
	return err
}

func (s *Store) GetPullRequest(ctx context.Context, projectID string, number int) (*PullRequest, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT project_id, number, issue_number, head_sha, base_branch, is_draft, mergeable,
			ci_state, check_runs_etag, rollup_state, risk_claimed, risk_effective, risk_reasons, hold_reason, fsm_state, desk_worded_sha, updated_at, head_ref
		FROM pull_requests WHERE project_id = ? AND number = ?`, projectID, number)
	return scanPR(row)
}

func (s *Store) ListPullRequests(ctx context.Context, projectID string) ([]PullRequest, error) {
	q := `SELECT project_id, number, issue_number, head_sha, base_branch, is_draft, mergeable,
		ci_state, check_runs_etag, rollup_state, risk_claimed, risk_effective, risk_reasons, hold_reason, fsm_state, desk_worded_sha, updated_at, head_ref
		FROM pull_requests`
	var args []any
	if projectID != "" {
		q += " WHERE project_id = ?"
		args = append(args, projectID)
	}
	q += " ORDER BY project_id, number"
	rows, err := s.db.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []PullRequest
	for rows.Next() {
		pr, err := scanPR(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *pr)
	}
	return out, rows.Err()
}

func (s *Store) ListOpenPullRequests(ctx context.Context, projectID string) ([]PullRequest, error) {
	q := `SELECT project_id, number, issue_number, head_sha, base_branch, is_draft, mergeable,
		ci_state, check_runs_etag, rollup_state, risk_claimed, risk_effective, risk_reasons, hold_reason, fsm_state, desk_worded_sha, updated_at, head_ref
		FROM pull_requests WHERE fsm_state NOT IN ('closed', 'merged')`
	var args []any
	if projectID != "" {
		q += " AND project_id = ?"
		args = append(args, projectID)
	}
	q += " ORDER BY project_id, number"
	rows, err := s.db.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []PullRequest
	for rows.Next() {
		pr, err := scanPR(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *pr)
	}
	return out, rows.Err()
}

func (s *Store) MarkPullRequestClosed(ctx context.Context, projectID string, number int) error {
	_, err := s.db.ExecContext(ctx, `
		UPDATE pull_requests SET fsm_state = 'closed', updated_at = ?
		WHERE project_id = ? AND number = ? AND fsm_state NOT IN ('closed', 'merged')
	`, nowRFC3339(), projectID, number)
	return err
}

func (s *Store) MarkIssueClosed(ctx context.Context, projectID string, number int) error {
	_, err := s.db.ExecContext(ctx, `
		UPDATE issues SET state = 'closed', updated_at = ?
		WHERE project_id = ? AND number = ? AND state != 'closed'
	`, nowRFC3339(), projectID, number)
	return err
}

func (s *Store) ListOpenIssues(ctx context.Context, projectID string) ([]Issue, error) {
	q := `SELECT project_id, number, state, title, labels_json, depends_on_json, worktree_path, branch_name, container_id, retry_count, updated_at
		FROM issues WHERE state != 'closed'`
	var args []any
	if projectID != "" {
		q += " AND project_id = ?"
		args = append(args, projectID)
	}
	q += " ORDER BY project_id, number"
	rows, err := s.db.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Issue
	for rows.Next() {
		iss, err := scanIssue(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *iss)
	}
	return out, rows.Err()
}

func scanPR(sc scanner) (*PullRequest, error) {
	var pr PullRequest
	var draft int
	var reasonsStr string
	if err := sc.Scan(&pr.ProjectID, &pr.Number, &pr.IssueNumber, &pr.HeadSHA, &pr.BaseBranch, &draft,
		&pr.Mergeable, &pr.CIState, &pr.CheckRunsETag, &pr.RollupState, &pr.RiskClaimed, &pr.RiskEffective, &reasonsStr, &pr.HoldReason,
		&pr.FSMState, &pr.DeskWordedSHA, &pr.UpdatedAt, &pr.HeadRef); err != nil {
		return nil, err
	}
	pr.IsDraft = draft != 0
	_ = json.Unmarshal([]byte(reasonsStr), &pr.RiskReasons)
	return &pr, nil
}

// --- Decisions ---------------------------------------------------------------

func (s *Store) OpenDecision(ctx context.Context, d Decision) error {
	now := nowRFC3339()
	if d.CreatedAt == "" {
		d.CreatedAt = now
	}
	if d.UpdatedAt == "" {
		d.UpdatedAt = now
	}
	if d.Status == "" {
		d.Status = "open"
	}
	optsJSON, err := json.Marshal(d.Options)
	if err != nil {
		return fmt.Errorf("marshal decision options: %w", err)
	}
	_, err = s.db.ExecContext(ctx, `
		INSERT INTO decisions(id, project_id, kind, ref_type, ref_id, pinned_sha, status, check_cmd, facts_json, options_json, resolution_json, created_at, updated_at)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	`, d.ID, d.ProjectID, d.Kind, d.RefType, d.RefID, d.PinnedSHA, d.Status, d.CheckCmd,
		d.FactsJSON, string(optsJSON), d.ResolutionJSON, d.CreatedAt, d.UpdatedAt)
	return err
}

func (s *Store) GetDecision(ctx context.Context, id string) (*Decision, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT id, project_id, kind, ref_type, ref_id, pinned_sha, status, check_cmd, facts_json, options_json, resolution_json, created_at, updated_at
		FROM decisions WHERE id = ?`, id)
	return scanDecision(row)
}

func (s *Store) ListDecisions(ctx context.Context, status string) ([]Decision, error) {
	q := `SELECT id, project_id, kind, ref_type, ref_id, pinned_sha, status, check_cmd, facts_json, options_json, resolution_json, created_at, updated_at FROM decisions`
	var args []any
	if status != "" {
		q += " WHERE status = ?"
		args = append(args, status)
	}
	q += " ORDER BY created_at ASC"
	rows, err := s.db.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Decision
	for rows.Next() {
		d, err := scanDecision(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *d)
	}
	return out, rows.Err()
}

func (s *Store) ResolveDecision(ctx context.Context, id, status, resolutionJSON string) error {
	res, err := s.db.ExecContext(ctx, `
		UPDATE decisions SET status = ?, resolution_json = ?, updated_at = ? WHERE id = ? AND status = 'open'
	`, status, resolutionJSON, nowRFC3339(), id)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return fmt.Errorf("decision %s is not open or does not exist", id)
	}
	return nil
}

// ExpireDecisionsForRef marks open decisions for a specific ref (e.g. closed PR) as expired.
func (s *Store) ExpireDecisionsForRef(ctx context.Context, projectID, refType, refID, reason string) (int64, error) {
	resJSON, _ := json.Marshal(map[string]string{"reason": reason})
	res, err := s.db.ExecContext(ctx, `
		UPDATE decisions SET status = 'expired', resolution_json = ?, updated_at = ?
		WHERE project_id = ? AND ref_type = ? AND ref_id = ? AND status = 'open'
	`, string(resJSON), nowRFC3339(), projectID, refType, refID)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

// ExpireDecisionsNotMatchingSHA expires open SHA-pinned decisions for a ref whose head moved on.
func (s *Store) ExpireDecisionsNotMatchingSHA(ctx context.Context, projectID, refType, refID, currentSHA string) (int64, error) {
	resJSON, _ := json.Marshal(map[string]string{"reason": "head_sha_superseded", "new_sha": currentSHA})
	res, err := s.db.ExecContext(ctx, `
		UPDATE decisions SET status = 'expired', resolution_json = ?, updated_at = ?
		WHERE project_id = ? AND ref_type = ? AND ref_id = ? AND status = 'open'
		  AND pinned_sha != '' AND pinned_sha != ?
	`, string(resJSON), nowRFC3339(), projectID, refType, refID, currentSHA)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

func scanDecision(sc scanner) (*Decision, error) {
	var d Decision
	var optsStr string
	if err := sc.Scan(&d.ID, &d.ProjectID, &d.Kind, &d.RefType, &d.RefID, &d.PinnedSHA, &d.Status,
		&d.CheckCmd, &d.FactsJSON, &optsStr, &d.ResolutionJSON, &d.CreatedAt, &d.UpdatedAt); err != nil {
		return nil, err
	}
	_ = json.Unmarshal([]byte(optsStr), &d.Options)
	return &d, nil
}

// --- Desk Outbox -------------------------------------------------------------

func (s *Store) EnqueueOutbox(ctx context.Context, eventID, eventType, payloadJSON string) error {
	_, err := s.db.ExecContext(ctx, `
		INSERT OR IGNORE INTO desk_outbox(event_id, event_type, payload_json, created_at, delivered_at)
		VALUES(?, ?, ?, ?, '')
	`, eventID, eventType, payloadJSON, nowRFC3339())
	return err
}

func (s *Store) PendingOutbox(ctx context.Context, limit int) ([]OutboxEvent, error) {
	if limit <= 0 {
		limit = 100
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT seq, event_id, event_type, payload_json, created_at, delivered_at
		FROM desk_outbox WHERE delivered_at = '' ORDER BY seq ASC LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []OutboxEvent
	for rows.Next() {
		var e OutboxEvent
		if err := rows.Scan(&e.Seq, &e.EventID, &e.EventType, &e.PayloadJSON, &e.CreatedAt, &e.DeliveredAt); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

func (s *Store) MarkOutboxDelivered(ctx context.Context, eventID string) error {
	_, err := s.db.ExecContext(ctx, `UPDATE desk_outbox SET delivered_at = ? WHERE event_id = ?`, nowRFC3339(), eventID)
	return err
}

// --- Commands Applied (single-use / replay guard) ----------------------------

func (s *Store) RecordCommandApplied(ctx context.Context, cmd CommandApplied) error {
	if cmd.AppliedAt == "" {
		cmd.AppliedAt = nowRFC3339()
	}
	res, err := s.db.ExecContext(ctx, `
		INSERT OR IGNORE INTO commands_applied(command_id, decision_id, command_type, actor, pinned_sha, payload_json, status, result_json, applied_at)
		VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
	`, cmd.CommandID, cmd.DecisionID, cmd.CommandType, cmd.Actor, cmd.PinnedSHA, cmd.PayloadJSON, cmd.Status, cmd.ResultJSON, cmd.AppliedAt)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrAlreadyApplied
	}
	return nil
}

// --- Events (bounded transition log; never *.skip noise) ---------------------

func (s *Store) AppendEvent(ctx context.Context, projectID, category, payloadJSON string) error {
	if payloadJSON == "" {
		payloadJSON = "{}"
	}
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO events(ts, project_id, category, payload_json) VALUES(?, ?, ?, ?)`,
		nowRFC3339(), projectID, category, payloadJSON)
	return err
}

func (s *Store) ListRecentEvents(ctx context.Context, limit int) ([]Event, error) {
	if limit <= 0 {
		limit = 50
	}
	rows, err := s.db.QueryContext(ctx,
		`SELECT id, ts, project_id, category, payload_json FROM events ORDER BY id DESC LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Event
	for rows.Next() {
		var e Event
		if err := rows.Scan(&e.ID, &e.TS, &e.ProjectID, &e.Category, &e.PayloadJSON); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

// LatestIssueEvent returns the newest event in category whose payload names the
// given issue (payload field "issue"), or nil. Scans a bounded window of recent
// events for the project, so very old events are not found.
func (s *Store) LatestIssueEvent(ctx context.Context, projectID, category string, issue int) (*Event, error) {
	rows, err := s.db.QueryContext(ctx,
		`SELECT id, ts, project_id, category, payload_json FROM events
		 WHERE project_id = ? AND category = ? ORDER BY id DESC LIMIT 200`, projectID, category)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var e Event
		if err := rows.Scan(&e.ID, &e.TS, &e.ProjectID, &e.Category, &e.PayloadJSON); err != nil {
			return nil, err
		}
		var p struct {
			Issue int `json:"issue"`
		}
		if json.Unmarshal([]byte(e.PayloadJSON), &p) == nil && p.Issue == issue {
			return &e, nil
		}
	}
	return nil, rows.Err()
}

// ListIssueEvents returns every event in category whose payload names the issue
// (payload field "issue"), oldest first. It is unbounded, so use it only for
// low-volume categories whose count must survive restarts (pr.repair, issue #1321).
func (s *Store) ListIssueEvents(ctx context.Context, projectID, category string, issue int) ([]Event, error) {
	rows, err := s.db.QueryContext(ctx,
		`SELECT id, ts, project_id, category, payload_json FROM events
		 WHERE project_id = ? AND category = ? ORDER BY id`, projectID, category)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Event
	for rows.Next() {
		var e Event
		if err := rows.Scan(&e.ID, &e.TS, &e.ProjectID, &e.Category, &e.PayloadJSON); err != nil {
			return nil, err
		}
		var p struct {
			Issue int `json:"issue"`
		}
		if json.Unmarshal([]byte(e.PayloadJSON), &p) == nil && p.Issue == issue {
			out = append(out, e)
		}
	}
	return out, rows.Err()
}

// IssueForPR returns the issue of the newest run that produced the PR, or 0.
func (s *Store) IssueForPR(ctx context.Context, projectID string, prNumber int) (int, error) {
	var n int
	err := s.db.QueryRowContext(ctx,
		`SELECT issue_number FROM runs WHERE project_id = ? AND pr_number = ? ORDER BY started_at DESC LIMIT 1`,
		projectID, prNumber).Scan(&n)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil
	}
	return n, err
}

func (s *Store) PruneOldEvents(ctx context.Context, olderThan time.Time) (int64, error) {
	res, err := s.db.ExecContext(ctx, `DELETE FROM events WHERE ts < ?`, olderThan.UTC().Format(time.RFC3339Nano))
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

func nonNilStrings(in []string) []string {
	if in == nil {
		return []string{}
	}
	return in
}

func nonNilInts(in []int) []int {
	if in == nil {
		return []int{}
	}
	return in
}
