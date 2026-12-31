// Package control exposes swarmd's local HTTP-over-Unix-socket API (and client)
// used by the `swarm` CLI (`status`, `tail`, `shell`, `resume`, `decide`) and
// the optional local reference web UI.
package control

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/seanoc5/llm-swarm-runner/internal/config"
	"github.com/seanoc5/llm-swarm-runner/internal/driver"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
	"github.com/seanoc5/llm-swarm-runner/internal/ulid"
)

// StatusSnapshot is returned by GET /v1/status.
type StatusSnapshot struct {
	HostID    string              `json:"host_id"`
	Generated string              `json:"generated_at"`
	Projects  []store.Project     `json:"projects"`
	Issues    []store.Issue       `json:"issues"`
	PRs       []store.PullRequest `json:"pull_requests"`
	Runs      []store.Run         `json:"recent_runs"`
	Decisions []store.Decision    `json:"open_decisions"`
	Events    []store.Event       `json:"recent_events"`
	// Unattended says whether swarmd starts work by itself (absent when the daemon does not report it).
	Unattended *UnattendedStatus `json:"unattended,omitempty"`
}

// UnattendedStatus reports whether unattended (background) dispatch can run, and why not.
type UnattendedStatus struct {
	Enabled bool   `json:"enabled"`
	Summary string `json:"summary"`
	// Repos lists each repo's route: "api_key", "subscription (cap N)" or "off".
	Repos []UnattendedRepo `json:"repos,omitempty"`
}

// UnattendedRepo is one repo's unattended-work route.
type UnattendedRepo struct {
	Repo  string `json:"repo"`
	Route string `json:"route"`
}

// RunIssueRequest is the POST /v1/issues/run body for human-initiated worker runs (`swarm run`).
type RunIssueRequest struct {
	Project string `json:"project"`
	Issue   int    `json:"issue"`
	Actor   string `json:"actor,omitempty"`
}

// RunIssueResponse is returned by POST /v1/issues/run.
type RunIssueResponse struct {
	ProjectID string `json:"project_id"`
	Issue     int    `json:"issue"`
	Launched  bool   `json:"launched"`
	Reason    string `json:"reason,omitempty"`
}

// RunTrigger launches a single human-initiated worker run (`swarm run <repo>#<issue>`).
type RunTrigger func(ctx context.Context, projectID string, issueNumber int, actor string) (launched bool, reason string, err error)

// SyncRequest is the POST /v1/projects/sync body ("sync now": force a full GitHub read).
type SyncRequest struct {
	Project string `json:"project"`
}

// SyncResponse is returned by POST /v1/projects/sync.
type SyncResponse struct {
	ProjectID string `json:"project_id"`
	Queued    bool   `json:"queued"`
}

// SyncTrigger queues a full GitHub read of one project; false when unknown or the queue is full.
type SyncTrigger func(projectID string) bool

// RunInspect is returned by GET /v1/runs/inspect?project=...&issue=...
type RunInspect struct {
	ProjectID     string `json:"project_id"`
	IssueNumber   int    `json:"issue_number"`
	WorktreePath  string `json:"worktree_path"`
	ContainerID   string `json:"container_id"`
	SessionID     string `json:"session_id"`
	StreamLogPath string `json:"stream_log_path"`
	Status        string `json:"status"`
}

// ResolveRequest is the POST /v1/decisions/{id}/resolve body.
type ResolveRequest struct {
	Option      string `json:"option"`
	Actor       string `json:"actor"`
	Note        string `json:"note,omitempty"`
	ExpectedSHA string `json:"expected_sha,omitempty"`
	CommandID   string `json:"command_id,omitempty"`
}

// ResolveResponse is returned by POST /v1/decisions/{id}/resolve.
type ResolveResponse struct {
	CommandID   string `json:"command_id"`
	DecisionID  string `json:"decision_id"`
	CommandType string `json:"command_type"`
	Status      string `json:"status"`
	Message     string `json:"message,omitempty"`
}

// CommandExecutor optionally performs side effects (merge/hold/deploy) when a
// local operator resolves a decision. If nil, resolution is recorded cleanly in SQLite.
type CommandExecutor func(ctx context.Context, dec *store.Decision, opt store.DecisionOption, req ResolveRequest) error

// Server serves swarmd's local control API.
type Server struct {
	HostID     string
	Store      *store.Store
	Executor   CommandExecutor
	RunTrigger RunTrigger
	// Unattended, if set, supplies the unattended-work report shown in /v1/status.
	Unattended func() *UnattendedStatus
	// SyncTrigger backs POST /v1/projects/sync; nil means the daemon has no GitHub sync loop.
	SyncTrigger SyncTrigger
	// Slugs maps project id → resolved display slug (config.ResolveSlug). Missing ids fall
	// back to config.AutoSlug in /v1/status.
	Slugs map[string]string
	mux   *http.ServeMux
}

func NewServer(hostID string, st *store.Store, exec CommandExecutor) *Server {
	s := &Server{
		HostID:   hostID,
		Store:    st,
		Executor: exec,
		mux:      http.NewServeMux(),
	}
	s.mux.HandleFunc("GET /v1/status", s.handleStatus)
	s.mux.HandleFunc("GET /v1/runs/inspect", s.handleRunInspect)
	s.mux.HandleFunc("GET /v1/runs/tail", s.handleRunTail)
	s.mux.HandleFunc("POST /v1/issues/run", s.handleRunIssue)
	s.mux.HandleFunc("POST /v1/projects/sync", s.handleSyncNow)
	s.mux.HandleFunc("POST /v1/decisions/{id}/resolve", s.handleResolveDecision)
	return s
}

func (s *Server) slugFor(projectID string) string {
	if sl := s.Slugs[projectID]; sl != "" {
		return sl
	}
	return config.AutoSlug(projectID, "")
}

func (s *Server) Handler() http.Handler { return s.mux }

// ListenUnix binds a 0600 Unix domain socket at socketPath and serves until ctx cancels.
func (s *Server) ListenUnix(ctx context.Context, socketPath string) (net.Listener, *http.Server, error) {
	if err := os.MkdirAll(filepath.Dir(socketPath), 0o700); err != nil {
		return nil, nil, fmt.Errorf("mkdir socket dir: %w", err)
	}
	_ = os.Remove(socketPath)
	ln, err := net.Listen("unix", socketPath)
	if err != nil {
		return nil, nil, fmt.Errorf("listen unix %s: %w", socketPath, err)
	}
	_ = os.Chmod(socketPath, 0o600)

	srv := &http.Server{Handler: s.mux, ReadHeaderTimeout: 10 * time.Second}
	go func() {
		<-ctx.Done()
		shutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutCtx)
		_ = os.Remove(socketPath)
	}()
	go func() {
		_ = srv.Serve(ln)
	}()
	return ln, srv, nil
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	projects, err := s.Store.ListProjects(ctx)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	issues, err := s.Store.ListOpenIssues(ctx, "")
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	prs, err := s.Store.ListOpenPullRequests(ctx, "")
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	runs, err := s.Store.ListRuns(ctx, 25)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	decs, err := s.Store.ListDecisions(ctx, "open")
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	evts, err := s.Store.ListRecentEvents(ctx, 30)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	syncStats, err := s.Store.GetSyncStats(ctx)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	for i := range projects {
		projects[i].Slug = s.slugFor(projects[i].ID)
		if st, ok := syncStats[projects[i].ID]; ok {
			st := st
			projects[i].Sync = &st
		}
	}
	snap := StatusSnapshot{
		HostID:    s.HostID,
		Generated: time.Now().UTC().Format(time.RFC3339),
		Projects:  projects,
		Issues:    issues,
		PRs:       prs,
		Runs:      runs,
		Decisions: decs,
		Events:    evts,
	}
	if s.Unattended != nil {
		snap.Unattended = s.Unattended()
	}
	writeJSON(w, http.StatusOK, snap)
}

func (s *Server) handleRunIssue(w http.ResponseWriter, r *http.Request) {
	if s.RunTrigger == nil {
		writeErr(w, http.StatusNotImplemented, "manual issue dispatch is not configured on this daemon")
		return
	}
	var req RunIssueRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<16)).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	if strings.TrimSpace(req.Project) == "" || req.Issue <= 0 {
		writeErr(w, http.StatusBadRequest, "project and positive issue are required")
		return
	}
	if req.Actor == "" {
		req.Actor = "local-cli"
	}
	projectID := s.resolveProjectID(r.Context(), req.Project)
	launched, reason, err := s.RunTrigger(r.Context(), projectID, req.Issue, req.Actor)
	if err != nil {
		writeErr(w, http.StatusBadRequest, err.Error())
		return
	}
	code := http.StatusOK
	if !launched {
		code = http.StatusConflict
	}
	writeJSON(w, code, RunIssueResponse{
		ProjectID: projectID,
		Issue:     req.Issue,
		Launched:  launched,
		Reason:    reason,
	})
}

func (s *Server) handleSyncNow(w http.ResponseWriter, r *http.Request) {
	if s.SyncTrigger == nil {
		writeErr(w, http.StatusNotImplemented, "GitHub sync is not configured on this daemon")
		return
	}
	var req SyncRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<16)).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	if strings.TrimSpace(req.Project) == "" {
		writeErr(w, http.StatusBadRequest, "project is required")
		return
	}
	projectID := s.resolveProjectID(r.Context(), req.Project)
	if !s.SyncTrigger(projectID) {
		writeErr(w, http.StatusConflict, "unknown project or sync queue full")
		return
	}
	writeJSON(w, http.StatusAccepted, SyncResponse{ProjectID: projectID, Queued: true})
}

func (s *Server) handleRunInspect(w http.ResponseWriter, r *http.Request) {
	project := r.URL.Query().Get("project")
	issueNum, err := strconv.Atoi(r.URL.Query().Get("issue"))
	if project == "" || err != nil || issueNum <= 0 {
		writeErr(w, http.StatusBadRequest, "project and positive issue query params are required")
		return
	}
	info, err := s.lookupRunInfo(r.Context(), project, issueNum)
	if err != nil {
		writeErr(w, http.StatusNotFound, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, info)
}

func (s *Server) handleRunTail(w http.ResponseWriter, r *http.Request) {
	project := r.URL.Query().Get("project")
	issueNum, err := strconv.Atoi(r.URL.Query().Get("issue"))
	if project == "" || err != nil || issueNum <= 0 {
		writeErr(w, http.StatusBadRequest, "project and positive issue query params are required")
		return
	}
	rawMode := r.URL.Query().Get("raw") == "1"
	follow := r.URL.Query().Get("follow") == "1"

	info, err := s.lookupRunInfo(r.Context(), project, issueNum)
	if err != nil {
		writeErr(w, http.StatusNotFound, err.Error())
		return
	}
	if info.StreamLogPath == "" {
		writeErr(w, http.StatusNotFound, "no stream_log_path recorded for run")
		return
	}
	f, err := os.Open(info.StreamLogPath)
	if err != nil {
		writeErr(w, http.StatusNotFound, fmt.Sprintf("open stream log: %v", err))
		return
	}
	defer f.Close()

	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	flusher, _ := w.(http.Flusher)

	reader := bufio.NewReader(f)
	var lastTS string // last event time seen; carried across lines (each line is parsed alone)
	for {
		line, err := reader.ReadString('\n')
		if len(line) > 0 {
			if rawMode {
				_, _ = io.WriteString(w, line)
			} else {
				var emitted string
				res := driver.ParseStreamJSON(strings.NewReader(line), nil, func(ev driver.StreamEvent) {
					ts := ev.TS
					if ts == "" {
						ts = lastTS
					}
					if ts != "" {
						emitted = fmt.Sprintf("[%s] %s: %s\n", ts, ev.Type, ev.Summary)
					} else {
						emitted = fmt.Sprintf("%s: %s\n", ev.Type, ev.Summary)
					}
				})
				// Carry the time forward even when this line printed nothing.
				if res.LastTS != "" {
					lastTS = res.LastTS
				}
				if emitted != "" {
					_, _ = io.WriteString(w, emitted)
				}
			}
			if flusher != nil {
				flusher.Flush()
			}
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				if !follow {
					return
				}
				select {
				case <-r.Context().Done():
					return
				case <-time.After(250 * time.Millisecond):
					continue
				}
			}
			return
		}
	}
}

func (s *Server) handleResolveDecision(w http.ResponseWriter, r *http.Request) {
	decID := r.PathValue("id")
	var req ResolveRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<16)).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	if strings.TrimSpace(req.Option) == "" {
		writeErr(w, http.StatusBadRequest, "option is required")
		return
	}
	if req.Actor == "" {
		req.Actor = "local-cli"
	}
	if req.CommandID == "" {
		req.CommandID = ulid.New()
	}

	ctx := r.Context()
	dec, err := s.Store.GetDecision(ctx, decID)
	if err != nil {
		writeErr(w, http.StatusNotFound, "decision not found: "+decID)
		return
	}
	if dec.Status != "open" {
		writeErr(w, http.StatusConflict, fmt.Sprintf("decision %s already %s", decID, dec.Status))
		return
	}

	// Match chosen option.
	var chosen *store.DecisionOption
	for i := range dec.Options {
		if dec.Options[i].Key == req.Option {
			chosen = &dec.Options[i]
			break
		}
	}
	if chosen == nil {
		writeErr(w, http.StatusBadRequest, fmt.Sprintf("unknown option %q for decision %s", req.Option, decID))
		return
	}

	// Verify pinned SHA against explicit caller expectation AND current live PR head_sha in SQLite.
	pinned := dec.PinnedSHA
	if chosen.PinnedSHA != "" {
		pinned = chosen.PinnedSHA
	}
	if req.ExpectedSHA != "" && pinned != "" && req.ExpectedSHA != pinned {
		writeErr(w, http.StatusConflict, fmt.Sprintf("head_sha_moved: expected %s, decision pinned to %s", req.ExpectedSHA, pinned))
		return
	}
	if pinned != "" && dec.RefType == "pr" {
		if prNum, err := strconv.Atoi(dec.RefID); err == nil {
			if pr, err := s.Store.GetPullRequest(ctx, dec.ProjectID, prNum); err == nil {
				if pr.HeadSHA != "" && pr.HeadSHA != pinned {
					writeErr(w, http.StatusConflict, fmt.Sprintf("head_sha_moved: PR #%d is now at %s (decision pinned to %s)", prNum, pr.HeadSHA, pinned))
					return
				}
			}
		}
	}

	payloadJSON, _ := json.Marshal(req)
	cmdStatus := "applied"
	msg := "decision resolved"
	if s.Executor != nil {
		if err := s.Executor(ctx, dec, *chosen, req); err != nil {
			cmdStatus = "failed"
			msg = err.Error()
		}
	}
	resJSON, _ := json.Marshal(map[string]any{"status": cmdStatus, "message": msg})

	if err := s.Store.RecordCommandApplied(ctx, store.CommandApplied{
		CommandID:   req.CommandID,
		DecisionID:  dec.ID,
		CommandType: chosen.CommandType,
		Actor:       req.Actor,
		PinnedSHA:   pinned,
		PayloadJSON: string(payloadJSON),
		Status:      cmdStatus,
		ResultJSON:  string(resJSON),
	}); err != nil {
		if errors.Is(err, store.ErrAlreadyApplied) {
			writeErr(w, http.StatusConflict, "command already applied")
			return
		}
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}

	if cmdStatus == "applied" {
		_ = s.Store.ResolveDecision(ctx, dec.ID, "resolved", string(payloadJSON))
		_ = s.Store.AppendEvent(ctx, dec.ProjectID, "decision.resolved", string(payloadJSON))
	}
	code := http.StatusOK
	if cmdStatus == "failed" {
		code = http.StatusBadGateway
	}
	writeJSON(w, code, ResolveResponse{
		CommandID:   req.CommandID,
		DecisionID:  dec.ID,
		CommandType: chosen.CommandType,
		Status:      cmdStatus,
		Message:     msg,
	})
}

func (s *Server) resolveProjectID(ctx context.Context, project string) string {
	if strings.Contains(project, "/") {
		return project
	}
	if projs, err := s.Store.ListProjects(ctx); err == nil {
		for _, p := range projs {
			if strings.HasSuffix(p.ID, "/"+project) || p.ID == project {
				return p.ID
			}
		}
	}
	return project
}

func (s *Server) lookupRunInfo(ctx context.Context, project string, issueNum int) (*RunInspect, error) {
	projectID := s.resolveProjectID(ctx, project)
	info := &RunInspect{ProjectID: projectID, IssueNumber: issueNum}
	if iss, err := s.Store.GetIssue(ctx, projectID, issueNum); err == nil {
		info.WorktreePath = iss.WorktreePath
		info.ContainerID = iss.ContainerID
	}
	if run, err := s.Store.LatestRunForIssue(ctx, projectID, issueNum); err == nil {
		info.SessionID = run.SessionID
		info.StreamLogPath = run.StreamLogPath
		info.Status = run.Status
	} else if info.WorktreePath == "" {
		return nil, fmt.Errorf("no run or issue found for %s#%d", projectID, issueNum)
	}
	return info, nil
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]string{"error": msg})
}
