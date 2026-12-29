package webui

import (
	"context"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"

	"github.com/seanoc5/llm-swarm-runner/internal/control"
	"github.com/seanoc5/llm-swarm-runner/internal/store"
)

func TestWebUI_ServesDashboardAndControlAPI(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	_ = st.UpsertProject(context.Background(), store.Project{
		ID:        "seanoc5/publicdocs-harvest-py",
		LocalPath: "/tmp/publicdocs",
		ConfigSHA: "c1",
	})

	ctrl := control.NewServer("minti9", st, nil)
	h := NewHandler(ctrl)

	// 1. HTML dashboard
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
	body := rec.Body.String()
	if rec.Code != http.StatusOK || !strings.Contains(body, "Reference Local Desk") {
		t.Fatalf("GET / got %d: %s", rec.Code, body)
	}

	// 2. Default light OconEco theme + dark night theme + switcher
	if !strings.Contains(body, `<html lang="en" data-theme="charcoal">`) {
		t.Fatalf("expected default light theme charcoal on <html>")
	}
	for _, theme := range []string{
		`[data-theme="charcoal"]`,
		`[data-theme="paper"]`,
		`[data-theme="slate-indigo"]`,
		`[data-theme="public-record-blue"]`,
		`[data-theme="federal-teal"]`,
		`[data-theme="ledger-green"]`,
		`[data-theme="high-contrast"]`,
		`[data-theme="night"]`,
	} {
		if !strings.Contains(body, theme) {
			t.Fatalf("missing OconEco theme block %s", theme)
		}
	}

	// 3. Security & oconeco-ui review invariants: no inline onclick strings, delegated handlers, calm desk markers
	if strings.Contains(strings.ToLower(body), "onclick=") {
		t.Fatalf("inline onclick= handler found; must use data-action delegated listener")
	}
	if strings.Contains(body, "Default if silent") {
		t.Fatalf("Default if silent boilerplate should not be rendered in dashboard HTML")
	}
	for _, want := range []string{
		`Needs you (<span id="decisions-count">0</span>)`,
		`id="conn-banner"`,
		`data-action="resolve"`,
		`data-note-for`,
		`runOutcomePill`,
		`id="theme-select"`,
		`id="theme-toggle"`,
		`id="filter-query"`,
		`id="filter-project"`,
		`id="filter-clear"`,
		`class="desk-grid"`,
		`@media (min-width: 1100px)`,
	} {
		if !strings.Contains(body, want) {
			t.Fatalf("expected %q in rendered dashboard HTML", want)
		}
	}

	// 4. JSON API still reachable through combined handler
	rec2 := httptest.NewRecorder()
	h.ServeHTTP(rec2, httptest.NewRequest(http.MethodGet, "/v1/status", nil))
	if rec2.Code != http.StatusOK || !strings.Contains(rec2.Body.String(), "publicdocs-harvest-py") {
		t.Fatalf("GET /v1/status got %d: %s", rec2.Code, rec2.Body.String())
	}
}

// Issue #1258: unsaved decision notes must live in a draft store keyed by
// decision id, so filtering (which removes the card) cannot erase them.
func TestWebUI_KeepsNoteDraftsAcrossFilterAndRefresh(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	h := NewHandler(control.NewServer("minti9", st, nil))
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
	body := rec.Body.String()
	for _, want := range []string{
		"const noteDrafts = Object.create(null);",
		"document.addEventListener('input'",
		"const v = noteDrafts[inp.dataset.noteFor];",
		"delete noteDrafts[id];",
		"liveDecIDs",
	} {
		if !strings.Contains(body, want) {
			t.Fatalf("dashboard script missing note-draft marker %q", want)
		}
	}
}

// The dashboard JS is not executed in Go tests; these assert the shipped script carries the
// slug/ref formatting contract (PR → slug#N, issue → slug#iss-N, full owner/repo#N tooltip,
// full project_id still searchable).
func TestWebUI_CompactRefsContract(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "swarm.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	h := NewHandler(control.NewServer("h", st, nil))
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
	body := rec.Body.String()
	for _, want := range []string{
		`projectSlugs[p.id] = p.slug`,
		`slugOf(projectID) + '#' + (kind === 'pr' ? String(num) : 'iss-' + num)`,
		`'" title="' + esc(fullRef(projectID, num))`,
		`refLabel(pr.project_id, 'pr', pr.number)`,
		`refLabel(x.project_id, 'issue', x.number)`,
		`refLabel(run.project_id, 'issue', run.issue_number)`,
		`a.ref-issue`,
		`x.project_id, slugOf(x.project_id), '#' + x.number, 'iss-' + x.number`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("dashboard missing %q", want)
		}
	}
	if strings.Contains(body, "shortRepo(") {
		t.Errorf("shortRepo should be gone; slugs replace it")
	}
}
