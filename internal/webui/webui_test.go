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
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "Reference Local Desk") {
		t.Fatalf("GET / got %d: %s", rec.Code, rec.Body.String())
	}

	// 2. JSON API still reachable through combined handler
	rec2 := httptest.NewRecorder()
	h.ServeHTTP(rec2, httptest.NewRequest(http.MethodGet, "/v1/status", nil))
	if rec2.Code != http.StatusOK || !strings.Contains(rec2.Body.String(), "publicdocs-harvest-py") {
		t.Fatalf("GET /v1/status got %d: %s", rec2.Code, rec2.Body.String())
	}
}
