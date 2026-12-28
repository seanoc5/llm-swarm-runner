// Package webui provides a tiny, zero-dependency, standalone local reference
// web dashboard embedded into swarmd (`swarmd --ui-addr 127.0.0.1:7777`).
// It renders live projects, pull requests, worker stream logs, and SHA-pinned
// decision controls using only Go's html/template and the local control API —
// no CorpusMinder, Postgres, Keycloak, or external CDN required.
package webui

import (
	"html/template"
	"net/http"

	"github.com/seanoc5/llm-swarm-runner/internal/control"
)

const indexHTML = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>swarmd — Reference Local Desk ({{.HostID}})</title>
  <style>
    :root { --bg:#0f172a; --card:#1e293b; --muted:#94a3b8; --text:#f1f5f9; --accent:#38bdf8; --ok:#22c55e; --warn:#f59e0b; --bad:#ef4444; --border:#334155; }
    * { box-sizing:border-box; }
    body { margin:0; font:14px/1.45 system-ui,-apple-system,sans-serif; background:var(--bg); color:var(--text); padding:20px; }
    h1 { margin:0 0 4px; font-size:20px; }
    h2 { margin:20px 0 8px; font-size:15px; color:var(--accent); text-transform:uppercase; letter-spacing:.04em; }
    .sub { color:var(--muted); margin-bottom:16px; font-size:13px; }
    .grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(360px,1fr)); gap:16px; }
    .card { background:var(--card); border:1px solid var(--border); border-radius:8px; padding:14px; }
    table { width:100%; border-collapse:collapse; font-size:13px; }
    th,td { text-align:left; padding:6px 8px; border-bottom:1px solid var(--border); vertical-align:top; }
    th { color:var(--muted); font-weight:600; }
    code { background:#0b1220; padding:2px 5px; border-radius:4px; font-size:12px; }
    .pill { display:inline-block; padding:2px 7px; border-radius:999px; font-size:11px; font-weight:600; background:#334155; }
    .pill.ok { background:#14532d; color:#86efac; }
    .pill.warn { background:#78350f; color:#fde68a; }
    .pill.bad { background:#7f1d1d; color:#fecaca; }
    button { background:#0284c7; color:#fff; border:none; border-radius:5px; padding:5px 10px; cursor:pointer; font-size:12px; margin-right:6px; }
    button:hover { background:#0369a1; }
    button.secondary { background:#334155; }
    pre.log { background:#020617; border:1px solid var(--border); border-radius:6px; padding:10px; max-height:280px; overflow:auto; font:12px/1.4 ui-monospace,SFMono-Regular,monospace; white-space:pre-wrap; }
    .empty { color:var(--muted); font-style:italic; }
  </style>
</head>
<body>
  <h1>swarmd — Reference Local Desk</h1>
  <div class="sub">Host: <code>{{.HostID}}</code> · Auto-refresh every 5s · Standalone reference UI (no CorpusMinder required)</div>

  <div class="grid">
    <div class="card">
      <h2>Projects</h2>
      <div id="projects" class="empty">Loading...</div>
    </div>
    <div class="card">
      <h2>Open Decisions (SHA-Pinned)</h2>
      <div id="decisions" class="empty">Loading...</div>
    </div>
  </div>

  <div class="card" style="margin-top:16px">
    <h2>Pull Requests</h2>
    <div id="prs" class="empty">Loading...</div>
  </div>

  <div class="card" style="margin-top:16px">
    <h2>Issues (Click Run for Human-Initiated Worker)</h2>
    <div id="issues" class="empty">Loading...</div>
  </div>

  <div class="grid" style="margin-top:16px">
    <div class="card">
      <h2>Recent Worker Runs</h2>
      <div id="runs" class="empty">Loading...</div>
    </div>
    <div class="card">
      <h2>Live Stream Log <span id="log-title" class="sub"></span></h2>
      <pre id="log-box" class="log">Click "Tail" on any worker run to stream its NDJSON events.</pre>
    </div>
  </div>

<script>
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));

async function resolveDecision(id, option, sha) {
  if (!confirm('Execute "' + option + '" for decision ' + id + '?')) return;
  const r = await fetch('/v1/decisions/' + encodeURIComponent(id) + '/resolve', {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({option, actor: 'local-webui', expected_sha: sha || ''})
  });
  const data = await r.json();
  if (!r.ok) { alert('Refused: ' + (data.error || r.status)); return; }
  await refresh();
}

async function runIssue(project, issue) {
  if (!confirm('Start a worker for ' + project + '#' + issue + '?')) return;
  const r = await fetch('/v1/issues/run', {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({project, issue, actor: 'local-webui'})
  });
  const data = await r.json();
  if (!r.ok) { alert('Refused: ' + (data.reason || data.error || r.status)); return; }
  await refresh();
}

async function tailRun(project, issue) {
  document.getElementById('log-title').textContent = project + '#' + issue;
  const box = document.getElementById('log-box');
  box.textContent = 'Loading stream...';
  const r = await fetch('/v1/runs/tail?project=' + encodeURIComponent(project) + '&issue=' + encodeURIComponent(issue));
  box.textContent = r.ok ? (await r.text() || '(no stream events yet)') : ('Error: ' + await r.text());
}

async function refresh() {
  const r = await fetch('/v1/status');
  if (!r.ok) return;
  const d = await r.json();

  const pEl = document.getElementById('projects');
  if (!d.projects || d.projects.length === 0) {
    pEl.innerHTML = '<div class="empty">No projects registered.</div>';
  } else {
    pEl.innerHTML = '<table><tr><th>Project</th><th>Status</th><th>Last Sync</th></tr>' +
      d.projects.map(p => '<tr><td><code>' + esc(p.id) + '</code></td><td><span class="pill ' +
        (p.paused ? 'warn">paused' : 'ok">active') + '</span></td><td>' + esc(p.last_synced_at || '-') + '</td></tr>').join('') + '</table>';
  }

  const decEl = document.getElementById('decisions');
  if (!d.open_decisions || d.open_decisions.length === 0) {
    decEl.innerHTML = '<div class="empty">No open decisions.</div>';
  } else {
    decEl.innerHTML = '<table><tr><th>Kind</th><th>Target</th><th>Actions</th></tr>' +
      d.open_decisions.map(x => {
        const btns = (x.options || []).map(o =>
          '<button onclick="resolveDecision(\'' + esc(x.id) + '\',\'' + esc(o.key) + '\',\'' + esc(o.pinned_sha || x.pinned_sha) + '\')">' + esc(o.key) + '</button>'
        ).join('');
        return '<tr><td><span class="pill warn">' + esc(x.kind) + '</span></td><td><code>' + esc(x.project_id) + '</code> ' +
          esc(x.ref_type) + ':' + esc(x.ref_id) + (x.pinned_sha ? ' <code>' + esc(x.pinned_sha.slice(0,7)) + '</code>' : '') +
          '</td><td>' + btns + '</td></tr>';
      }).join('') + '</table>';
  }

  const prEl = document.getElementById('prs');
  if (!d.pull_requests || d.pull_requests.length === 0) {
    prEl.innerHTML = '<div class="empty">No tracked pull requests.</div>';
  } else {
    prEl.innerHTML = '<table><tr><th>PR</th><th>FSM</th><th>CI</th><th>Risk</th><th>Hold</th><th>SHA</th></tr>' +
      d.pull_requests.map(pr => '<tr><td><code>' + esc(pr.project_id) + '#' + pr.number + '</code></td>' +
        '<td><span class="pill">' + esc(pr.fsm_state) + '</span></td>' +
        '<td><span class="pill ' + (pr.ci_state==='GREEN'?'ok':pr.ci_state==='RED'?'bad':'warn') + '">' + esc(pr.ci_state) + '</span></td>' +
        '<td>' + esc(pr.risk_effective || pr.risk_claimed || '-') + '</td>' +
        '<td>' + esc(pr.hold_reason || '-') + '</td>' +
        '<td><code>' + esc((pr.head_sha||'').slice(0,7)) + '</code></td></tr>').join('') + '</table>';
  }

  const iEl = document.getElementById('issues');
  if (!d.issues || d.issues.length === 0) {
    iEl.innerHTML = '<div class="empty">No open issues synced.</div>';
  } else {
    iEl.innerHTML = '<table><tr><th>Issue</th><th>State</th><th>Labels</th><th>Title</th><th></th></tr>' +
      d.issues.map(x => '<tr><td><code>' + esc(x.project_id) + '#' + x.number + '</code></td>' +
        '<td><span class="pill ' + (x.state==='running'?'warn':x.state==='pr_open'?'ok':'') + '">' + esc(x.state) + '</span></td>' +
        '<td>' + esc((x.labels||[]).join(', ')) + '</td>' +
        '<td>' + esc(x.title) + '</td>' +
        '<td><button onclick="runIssue(\'' + esc(x.project_id) + '\',' + x.number + ')">Run</button></td></tr>').join('') + '</table>';
  }

  const rEl = document.getElementById('runs');
  if (!d.recent_runs || d.recent_runs.length === 0) {
    rEl.innerHTML = '<div class="empty">No runs yet.</div>';
  } else {
    rEl.innerHTML = '<table><tr><th>Issue</th><th>Driver</th><th>Status</th><th>Cost</th><th></th></tr>' +
      d.recent_runs.map(run => '<tr><td><code>' + esc(run.project_id) + '#' + run.issue_number + '</code></td>' +
        '<td>' + esc(run.driver) + '</td>' +
        '<td><span class="pill ' + (run.status==='ok'?'ok':run.status==='running'?'warn':'bad') + '">' + esc(run.status) + '</span></td>' +
        '<td>$' + Number(run.cost_usd || 0).toFixed(2) + '</td>' +
        '<td><button class="secondary" onclick="tailRun(\'' + esc(run.project_id) + '\',' + run.issue_number + ')">Tail</button></td></tr>').join('') + '</table>';
  }
}

refresh();
setInterval(refresh, 5000);
</script>
</body>
</html>`

var pageTmpl = template.Must(template.New("index").Parse(indexHTML))

// NewHandler combines the embedded reference HTML dashboard at `/` with the
// control JSON API (`/v1/...`) on a single http.Handler.
func NewHandler(ctrl *control.Server) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_ = pageTmpl.Execute(w, map[string]string{"HostID": ctrl.HostID})
	})
	mux.Handle("/v1/", ctrl.Handler())
	return mux
}
