// Package webui provides a tiny, zero-dependency, standalone local reference
// web dashboard embedded into swarmd (`swarmd --ui-addr 127.0.0.1:7777`).
// It renders live decisions, pull requests, issues, worker runs, and run logs
// using only Go's html/template and the local control API — no CorpusMinder,
// Postgres, Keycloak, or external CDN required.
//
// Colour tokens are drawn directly from OconEco's contrast-tested theme palette
// (oconeco-ui/themes.css), defaulting to light ("charcoal") with a dark ("night")
// option and other OconEco app palettes selectable in the header.
package webui

import (
	"html/template"
	"net/http"

	"github.com/seanoc5/llm-swarm-runner/internal/control"
)

const indexHTML = `<!doctype html>
<html lang="en" data-theme="charcoal">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>swarmd — Reference Local Desk ({{.HostID}})</title>
  <script>
    (function () {
      var valid = {
        'charcoal': 1, 'paper': 1, 'slate-indigo': 1, 'public-record-blue': 1,
        'federal-teal': 1, 'ledger-green': 1, 'high-contrast': 1, 'night': 1
      };
      try {
        var saved = localStorage.getItem('swarmd.theme');
        if (saved && valid[saved]) document.documentElement.setAttribute('data-theme', saved);
      } catch (_) {}
    })();
  </script>
  <style>
    /* OconEco shared contrast-tested theme tokens (from oconeco-ui themes.css) */
    [data-theme="charcoal"],
    [data-theme="paper"],
    [data-theme="slate-indigo"],
    [data-theme="public-record-blue"],
    [data-theme="federal-teal"],
    [data-theme="ledger-green"] {
      --surface: #FFFFFF;
      --ink: #1B1E22;
      --ink-muted: #52585F;
      --accent-ink: #FFFFFF;
      --ok: #2F5E10;
      --ok-soft: #E3F1DA;
      --warn: #8A4A00;
      --warn-soft: #FBEBD0;
      --bad: #A61B1B;
      --bad-soft: #FBE1E1;
      --header-ink: #FFFFFF;
      --code-bg: #F1F1EC;
      --log-bg: #171B21;
      --log-ink: #E6E9ED;
    }

    [data-theme="charcoal"] {
      --page: #EDEDE8;
      --surface-2: #F6F6F2;
      --band: #DCDCD4;
      --line: #86867D;
      --hairline: #C0C0B9;
      --line-strong: #7A7A70;
      --link: #0D5BA6;
      --accent: #0D5BA6;
      --accent-hover: #094580;
      --accent-text: #0D5BA6;
      --accent-soft: #DCE8F4;
      --row-hover: #F0F5FA;
      --row-selected: #CFDEED;
      --header-bg: #22272E;
      --header-muted: #AEB6BF;
      --stripe-1: #58AC1C;
      --stripe-2: #0057A3;
      --stripe-3: #F7A21B;
    }

    [data-theme="paper"] {
      --page: #F7F5EF;
      --surface-2: #F9F7F2;
      --band: #E6E3DA;
      --line: #8F8B7E;
      --hairline: #CAC7BE;
      --line-strong: #8A8679;
      --link: #1F5FA8;
      --accent: #2A2A26;
      --accent-hover: #141412;
      --accent-text: #2A2A26;
      --accent-soft: #EEEBE2;
      --row-hover: #F2F2F2;
      --row-selected: #E1E1E0;
      --header-bg: #FAF8F3;
      --header-ink: #2A2A26;
      --header-muted: #6A675E;
      --stripe-1: #2A2A26;
      --stripe-2: #2A2A26;
      --stripe-3: #2A2A26;
    }

    [data-theme="slate-indigo"] {
      --page: #EEEFF6;
      --surface-2: #F6F7FB;
      --band: #DADDEB;
      --line: #7F86A4;
      --hairline: #BEC1D2;
      --line-strong: #747C9C;
      --link: #4338CA;
      --accent: #4338CA;
      --accent-hover: #3127A3;
      --accent-text: #4338CA;
      --accent-soft: #E0E3F8;
      --row-hover: #F4F3FC;
      --row-selected: #D9D7F4;
      --header-bg: #20253A;
      --header-muted: #A5ADC4;
      --stripe-1: #6366F1;
      --stripe-2: #6366F1;
      --stripe-3: #6366F1;
    }

    [data-theme="public-record-blue"] {
      --page: #ECF1F6;
      --surface-2: #F4F7FB;
      --band: #D3E0EC;
      --line: #768AA1;
      --hairline: #B9C4D1;
      --line-strong: #6C819A;
      --link: #0057A3;
      --accent: #0057A3;
      --accent-hover: #003F77;
      --accent-text: #0057A3;
      --accent-soft: #D6E3F0;
      --row-hover: #F0F5F9;
      --row-selected: #CCDDED;
      --header-bg: #001D36;
      --header-muted: #9DB6CF;
      --stripe-1: #0057A3;
      --stripe-2: #0057A3;
      --stripe-3: #0057A3;
    }

    [data-theme="federal-teal"] {
      --page: #EBF3F3;
      --surface-2: #F3F8F8;
      --band: #CFE4E4;
      --line: #708F8F;
      --hairline: #B5C7C7;
      --line-strong: #6A8A8A;
      --link: #1A6B6C;
      --accent: #1A6B6C;
      --accent-hover: #124E4F;
      --accent-text: #1A6B6C;
      --accent-soft: #D3E9E9;
      --row-hover: #F1F6F6;
      --row-selected: #D1E1E2;
      --header-bg: #1A4242;
      --header-muted: #A3C9C9;
      --stripe-1: #4DBABB;
      --stripe-2: #4DBABB;
      --stripe-3: #4DBABB;
    }

    [data-theme="ledger-green"] {
      --page: #EEF3E8;
      --surface-2: #F5F8F1;
      --band: #D7E4CA;
      --line: #7A8F6A;
      --hairline: #BCC7B1;
      --line-strong: #748A63;
      --link: #2F6B12;
      --accent: #2F6B12;
      --accent-hover: #214D0C;
      --accent-text: #2F6B12;
      --accent-soft: #DCEACF;
      --row-hover: #F3F6F1;
      --row-selected: #D5E1D0;
      --ok: #00695C;
      --ok-soft: #E4F4F1;
      --header-bg: #1F3F0A;
      --header-muted: #B4CCA0;
      --stripe-1: #58AC1C;
      --stripe-2: #58AC1C;
      --stripe-3: #58AC1C;
    }

    [data-theme="high-contrast"] {
      --page: #FFFFFF;
      --surface: #FFFFFF;
      --surface-2: #F2F2F2;
      --band: #E6E6E6;
      --line: #8C8C8C;
      --hairline: #8C8C8C;
      --line-strong: #000000;
      --ink: #000000;
      --ink-muted: #2E2E2E;
      --link: #0033CC;
      --accent: #0033CC;
      --accent-hover: #002299;
      --accent-text: #0033CC;
      --accent-ink: #FFFFFF;
      --accent-soft: #E3E9FF;
      --row-hover: #F0F3FC;
      --row-selected: #CCD6F5;
      --ok: #0B5A00;
      --ok-soft: #E3F3DF;
      --warn: #7A3E00;
      --warn-soft: #FFF0D6;
      --bad: #B00000;
      --bad-soft: #FFE3E3;
      --header-bg: #000000;
      --header-ink: #FFFFFF;
      --header-muted: #CFCFCF;
      --stripe-1: #FFD500;
      --stripe-2: #FFD500;
      --stripe-3: #FFD500;
      --code-bg: #EFEFEF;
      --log-bg: #000000;
      --log-ink: #FFFFFF;
    }

    [data-theme="night"] {
      --page: #0F1216;
      --surface: #171B21;
      --surface-2: #1D232A;
      --band: #242C36;
      --line: #606976;
      --hairline: #353D47;
      --line-strong: #6E7782;
      --ink: #E6E9ED;
      --ink-muted: #9AA4B0;
      --link: #7DB6F0;
      --accent: #F2B33D;
      --accent-hover: #E0A024;
      --accent-text: #F2B33D;
      --accent-ink: #1C1203;
      --accent-soft: #3A2D12;
      --row-hover: #292723;
      --row-selected: #3A3325;
      --ok: #9BD36A;
      --ok-soft: #1E3314;
      --warn: #FF8F5A;
      --warn-soft: #3A2A10;
      --bad: #FF8A80;
      --bad-soft: #3D1A1A;
      --header-bg: #0B0E12;
      --header-ink: #FFFFFF;
      --header-muted: #8792A0;
      --stripe-1: #F2B33D;
      --stripe-2: #F2B33D;
      --stripe-3: #F2B33D;
      --code-bg: #0B0E12;
      --log-bg: #0B0E12;
      --log-ink: #E6E9ED;
    }

    * { box-sizing: border-box; }
    body {
      margin: 0;
      font: 14px/1.45 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif;
      background: var(--page);
      color: var(--ink);
    }

    .brand-stripe {
      display: flex;
      height: 3px;
      width: 100%;
    }
    .brand-stripe span:nth-child(1) { flex: 1; background: var(--stripe-1); }
    .brand-stripe span:nth-child(2) { flex: 1; background: var(--stripe-2); }
    .brand-stripe span:nth-child(3) { flex: 1; background: var(--stripe-3); }

    header.topbar {
      background: var(--header-bg);
      color: var(--header-ink);
      border-bottom: 1px solid var(--line);
      padding: 12px 20px;
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
    }
    .topbar h1 { margin: 0 0 2px; font-size: 18px; line-height: 1.25; }
    .topbar .sub { color: var(--header-muted); font-size: 12.5px; }
    .topbar code {
      background: rgba(255, 255, 255, 0.12);
      color: var(--header-ink);
      padding: 1px 5px;
      border-radius: 4px;
      font-size: 12px;
    }
    [data-theme="paper"] .topbar code { background: var(--band); color: var(--ink); }

    .theme-controls {
      display: flex;
      align-items: center;
      gap: 8px;
      font-size: 12.5px;
    }
    .theme-controls label { color: var(--header-muted); font-weight: 600; }
    .theme-controls select {
      background: var(--surface);
      color: var(--ink);
      border: 1px solid var(--line-strong);
      border-radius: 5px;
      padding: 4px 8px;
      font: inherit;
      cursor: pointer;
    }
    .theme-controls button {
      background: transparent;
      color: var(--header-ink);
      border: 1px solid var(--header-muted);
      border-radius: 5px;
      padding: 4px 9px;
      font: inherit;
      font-weight: 600;
      cursor: pointer;
      margin: 0;
    }
    .theme-controls button:hover {
      background: rgba(255, 255, 255, 0.12);
    }
    [data-theme="paper"] .theme-controls button:hover {
      background: var(--band);
    }

    main { padding: 16px 20px 28px; }

    .status-banner {
      display: none;
      margin-bottom: 14px;
      padding: 9px 12px;
      border-radius: 6px;
      border: 1px solid var(--bad);
      background: var(--bad-soft);
      color: var(--bad);
      font-size: 13px;
      font-weight: 600;
    }
    .status-banner.visible { display: block; }

    .filter-bar {
      background: var(--surface);
      border: 1px solid var(--line);
      border-radius: 8px;
      padding: 10px 14px;
      margin-bottom: 16px;
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      gap: 10px;
    }
    .filter-label {
      font-size: 12.5px;
      font-weight: 700;
      color: var(--ink-muted);
      text-transform: uppercase;
      letter-spacing: 0.04em;
    }
    .filter-input {
      flex: 1 1 240px;
      min-width: 180px;
      padding: 5px 9px;
      font: 13px/1.35 inherit;
      background: var(--surface-2);
      color: var(--ink);
      border: 1px solid var(--line);
      border-radius: 5px;
    }
    .filter-select {
      padding: 5px 8px;
      font: 13px/1.35 inherit;
      background: var(--surface-2);
      color: var(--ink);
      border: 1px solid var(--line);
      border-radius: 5px;
      cursor: pointer;
    }
    .filter-summary {
      margin-left: auto;
      font-size: 12px;
      color: var(--ink-muted);
    }

    .desk-grid {
      display: grid;
      grid-template-columns: minmax(0, 1fr);
      gap: 16px;
      align-items: start;
    }
    .desk-col {
      min-width: 0;
      display: flex;
      flex-direction: column;
      gap: 16px;
    }
    .desk-col .card { margin-bottom: 0; }
    @media (min-width: 1100px) {
      .desk-grid {
        grid-template-columns: minmax(0, 1fr) minmax(0, 1fr);
      }
    }

    .card {
      background: var(--surface);
      border: 1px solid var(--line);
      border-radius: 8px;
      padding: 14px;
      margin-bottom: 16px;
    }
    .card h2 {
      margin: 0 0 10px;
      font-size: 13.5px;
      color: var(--accent-text);
      text-transform: uppercase;
      letter-spacing: 0.04em;
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 8px;
    }
    .card h2 .sub-inline {
      font-size: 12px;
      font-weight: 500;
      text-transform: none;
      letter-spacing: 0;
      color: var(--ink-muted);
    }

    .table-wrap { overflow-x: auto; }
    table { width: 100%; border-collapse: collapse; font-size: 13px; }
    th, td {
      text-align: left;
      padding: 7px 8px;
      border-bottom: 1px solid var(--hairline);
      vertical-align: top;
    }
    th {
      color: var(--ink-muted);
      font-weight: 600;
      border-bottom: 1px solid var(--line);
      white-space: nowrap;
    }
    tbody tr:hover { background: var(--row-hover); }
    tbody tr.selected {
      background: var(--row-selected);
      box-shadow: inset 3px 0 0 var(--accent);
    }

    a { color: var(--link); text-decoration: none; }
    a:hover { text-decoration: underline; }

    code {
      background: var(--code-bg);
      color: var(--ink);
      padding: 1px 5px;
      border-radius: 4px;
      font-size: 12px;
      font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
    }

    .pill {
      display: inline-block;
      padding: 2px 8px;
      border-radius: 999px;
      font-size: 11.5px;
      font-weight: 600;
      background: var(--band);
      color: var(--ink);
      white-space: nowrap;
    }
    .pill.ok { background: var(--ok-soft); color: var(--ok); }
    .pill.warn { background: var(--warn-soft); color: var(--warn); }
    .pill.bad { background: var(--bad-soft); color: var(--bad); }

    .btn {
      display: inline-block;
      border-radius: 5px;
      padding: 4px 10px;
      cursor: pointer;
      font-size: 12px;
      font-weight: 600;
      line-height: 1.35;
      margin: 0 6px 4px 0;
      border: 1px solid var(--line-strong);
      background: var(--surface);
      color: var(--ink);
    }
    .btn:hover:not(:disabled) { background: var(--surface-2); border-color: var(--accent); }
    .btn.primary {
      background: var(--accent);
      color: var(--accent-ink);
      border-color: var(--accent);
    }
    .btn.primary:hover:not(:disabled) {
      background: var(--accent-hover);
      border-color: var(--accent-hover);
    }
    .btn:disabled {
      opacity: 0.55;
      cursor: not-allowed;
    }

    button:focus-visible, select:focus-visible, input:focus-visible, a:focus-visible {
      outline: 2px solid var(--accent);
      outline-offset: 2px;
    }

    .dec-title { font-weight: 700; color: var(--ink); margin-bottom: 3px; }
    .dec-question { color: var(--ink); margin-bottom: 4px; }
    .dec-meta { font-size: 12px; color: var(--ink-muted); line-height: 1.4; }
    .dec-meta div { margin-top: 2px; }
    .dec-meta strong { color: var(--ink); font-weight: 600; }

    .actions-cell { min-width: 180px; }
    .note-row { margin-top: 6px; }
    .note-input {
      width: 100%;
      max-width: 260px;
      padding: 4px 7px;
      font: 12px/1.35 inherit;
      background: var(--surface);
      color: var(--ink);
      border: 1px solid var(--line);
      border-radius: 4px;
    }
    .note-error {
      color: var(--bad);
      font-size: 11.5px;
      font-weight: 600;
      margin-top: 3px;
    }

    a.ref-issue { font-style: italic; }
    .muted { color: var(--ink-muted); font-size: 12px; }
    .empty { color: var(--ink-muted); font-style: italic; padding: 4px 0; }
    .label-list { font-size: 12px; color: var(--ink-muted); }

    pre.log {
      background: var(--log-bg);
      color: var(--log-ink);
      border: 1px solid var(--line);
      border-radius: 6px;
      padding: 10px;
      margin: 0;
      max-height: 300px;
      overflow: auto;
      font: 12px/1.4 ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
      white-space: pre-wrap;
      word-break: break-word;
    }
  </style>
</head>
<body>
  <div class="brand-stripe" aria-hidden="true"><span></span><span></span><span></span></div>
  <header class="topbar">
    <div>
      <h1>swarmd — Reference Local Desk</h1>
      <div class="sub">
        Host: <code>{{.HostID}}</code> · Auto-refresh every 5s ·
        <span id="sync-status">Connecting…</span>
      </div>
      <div class="sub" id="unattended-status" hidden></div>
    </div>
    <div class="theme-controls">
      <label for="theme-select">Theme</label>
      <select id="theme-select" aria-label="Color theme">
        <option value="charcoal">Charcoal (light)</option>
        <option value="paper">Paper (light)</option>
        <option value="slate-indigo">Slate Indigo (light)</option>
        <option value="public-record-blue">Public Record Blue (light)</option>
        <option value="federal-teal">Federal Teal (light)</option>
        <option value="ledger-green">Ledger Green (light)</option>
        <option value="high-contrast">High Contrast (light)</option>
        <option value="night">Night (dark)</option>
      </select>
      <button type="button" id="theme-toggle" title="Toggle between light and dark theme">Dark</button>
    </div>
  </header>

  <main>
    <div id="conn-banner" class="status-banner" role="alert"></div>

    <div class="filter-bar" role="search" aria-label="Filter tickets and runs">
      <label for="filter-query" class="filter-label">Filter</label>
      <input type="search" id="filter-query" class="filter-input" placeholder="Search #number, title, or label… (press /)" autocomplete="off">
      <select id="filter-project" class="filter-select" aria-label="Filter by project" hidden>
        <option value="">All projects</option>
      </select>
      <button type="button" id="filter-clear" class="btn" style="margin:0" hidden>Clear</button>
      <span id="filter-summary" class="filter-summary"></span>
    </div>

    <div class="desk-grid">
      <div class="desk-col">
        <section class="card" aria-labelledby="h-decisions">
          <h2 id="h-decisions">Needs you (<span id="decisions-count">0</span>)</h2>
          <div id="decisions"><div class="empty">Loading…</div></div>
        </section>

        <section class="card" aria-labelledby="h-issues">
          <h2 id="h-issues">Issues (<span id="issues-count">0</span>) <span class="sub-inline">Click Run for human-initiated worker</span></h2>
          <div id="issues"><div class="empty">Loading…</div></div>
        </section>
      </div>

      <div class="desk-col">
        <section class="card" aria-labelledby="h-prs">
          <h2 id="h-prs">Pull Requests (<span id="prs-count">0</span>)</h2>
          <div id="prs"><div class="empty">Loading…</div></div>
        </section>

        <section class="card" aria-labelledby="h-runs">
          <h2 id="h-runs">Recent Worker Runs</h2>
          <div id="runs"><div class="empty">Loading…</div></div>
        </section>

        <section class="card" aria-labelledby="h-log">
          <h2 id="h-log">Run Log <span id="log-title" class="sub-inline"></span></h2>
          <pre id="log-box" class="log">Click "Tail" on any worker run to inspect its NDJSON events.</pre>
        </section>

        <section class="card" aria-labelledby="h-projects">
          <h2 id="h-projects">Projects</h2>
          <div id="projects"><div class="empty">Loading…</div></div>
        </section>
      </div>
    </div>
  </main>

<script>
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({
  '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
}[c]));

const safeJSON = raw => {
  if (!raw || typeof raw !== 'string') return {};
  try { return JSON.parse(raw) || {}; } catch (_) { return {}; }
};

const lastHTML = Object.create(null);
let lastUpdatedAt = null;
let lastLightTheme = 'charcoal';
let selectedRun = null; // { project, issue }
let latestRuns = [];
let lastSnapshot = null;
let filterQuery = '';
let filterProject = '';
try { filterProject = localStorage.getItem('swarmd.projectFilter') || ''; } catch (_) {}

// ---- Theme controls (OconEco palettes, persisted in localStorage) ----
function applyTheme(id) {
  const html = document.documentElement;
  html.setAttribute('data-theme', id);
  if (id !== 'night') lastLightTheme = id;
  try { localStorage.setItem('swarmd.theme', id); } catch (_) {}
  const sel = document.getElementById('theme-select');
  if (sel && sel.value !== id) sel.value = id;
  const btn = document.getElementById('theme-toggle');
  if (btn) btn.textContent = (id === 'night') ? 'Light' : 'Dark';
}

(function initThemeControls() {
  const initial = document.documentElement.getAttribute('data-theme') || 'charcoal';
  applyTheme(initial);
  const sel = document.getElementById('theme-select');
  if (sel) sel.addEventListener('change', () => applyTheme(sel.value));
  const btn = document.getElementById('theme-toggle');
  if (btn) {
    btn.addEventListener('click', () => {
      const cur = document.documentElement.getAttribute('data-theme') || 'charcoal';
      applyTheme(cur === 'night' ? lastLightTheme : 'night');
    });
  }
})();

// ---- Formatting helpers ----
function fmtClock(date) {
  return date.toLocaleTimeString([], { hour12: false, hour: '2-digit', minute: '2-digit', second: '2-digit' });
}

function fmtRelative(iso) {
  if (!iso) return '';
  const ts = Date.parse(iso);
  if (Number.isNaN(ts)) return esc(iso);
  const diffSec = Math.max(0, Math.round((Date.now() - ts) / 1000));
  let label;
  if (diffSec < 45) label = 'just now';
  else if (diffSec < 3600) label = Math.round(diffSec / 60) + ' min';
  else if (diffSec < 86400) label = Math.round(diffSec / 3600) + ' hr';
  else label = Math.round(diffSec / 86400) + ' d';
  const full = new Date(ts).toLocaleString();
  return '<time datetime="' + esc(iso) + '" title="' + esc(full) + '">' + esc(label) + '</time>';
}

function fmtDuration(secs) {
  if (!secs || secs <= 0) return '';
  if (secs < 60) return secs + 's';
  const m = Math.floor(secs / 60);
  const s = secs % 60;
  return s ? (m + 'm ' + s + 's') : (m + 'm');
}

// Project display: the server resolves a compact slug per project (host override →
// repo config → auto-slug). Canonical owner/repo stays in tooltips and the filter haystack.
let projectSlugs = {};

function slugOf(projectID) {
  if (!projectID) return '';
  return projectSlugs[projectID] || (projectID.includes('/') ? projectID.split('/').pop() : projectID);
}

// kind: 'pr' → <slug>#<N>; 'issue' → <slug>#iss-<N>.
function refLabel(projectID, kind, num) {
  return slugOf(projectID) + '#' + (kind === 'pr' ? String(num) : 'iss-' + num);
}

function fullRef(projectID, num) {
  return projectID + '#' + num;
}

// Filter haystack entries for one PR/issue reference: the label as displayed (slug#N, slug#iss-N),
// the full owner/repo#N, and the bare number / iss-N forms.
function refHay(projectID, kind, num) {
  if (num === undefined || num === null || num === '' || String(num) === '0') return [];
  const out = [refLabel(projectID, kind, num), fullRef(projectID, num), '#' + num, String(num)];
  if (kind !== 'pr') out.push('iss-' + num);
  return out;
}

function ghLink(projectID, kind, num, label) {
  if (!projectID || !num || String(num) === '0') return '';
  const seg = (kind === 'pr') ? 'pull' : 'issues';
  const url = 'https://github.com/' + projectID.split('/').map(encodeURIComponent).join('/') + '/' + seg + '/' + encodeURIComponent(String(num));
  return '<a class="ref-' + (kind === 'pr' ? 'pr' : 'issue') + '" href="' + esc(url) + '" title="' + esc(fullRef(projectID, num)) + '" target="_blank" rel="noopener noreferrer">' + esc(label) + '</a>';
}

// ---- Unsaved decision-note drafts, keyed by decision id ----
// Filtering or a refresh can remove a decision's card from the DOM; the draft
// outlives the card and is restored when the card returns. Cleared on resolve.
const noteDrafts = Object.create(null);
function setNoteDraft(id, value) {
  if (value) noteDrafts[id] = value; else delete noteDrafts[id];
}
document.addEventListener('input', ev => {
  const t = ev.target;
  if (t && t.dataset && t.dataset.noteFor !== undefined) setNoteDraft(t.dataset.noteFor, t.value);
});

// ---- Safe DOM swap (preserves focus, selection, and in-progress notes) ----
function swapHTML(id, html) {
  if (lastHTML[id] === html) return;
  const el = document.getElementById(id);
  if (!el) return;

  // Capture in-progress note inputs into the draft store (keyed by decision id)
  // so they survive this swap, and any later swap that drops the card entirely.
  el.querySelectorAll('input[data-note-for]').forEach(inp => {
    setNoteDraft(inp.dataset.noteFor, inp.value);
  });

  // Save active focus if inside this container
  const active = document.activeElement;
  let focusKey = null;
  let selStart = null, selEnd = null;
  if (active && el.contains(active) && active.dataset && active.dataset.focusKey) {
    focusKey = active.dataset.focusKey;
    if (typeof active.selectionStart === 'number') {
      selStart = active.selectionStart;
      selEnd = active.selectionEnd;
    }
  }

  el.innerHTML = html;
  lastHTML[id] = html;

  // Restore notes from drafts (also covers a card that was hidden by a filter)
  el.querySelectorAll('input[data-note-for]').forEach(inp => {
    const v = noteDrafts[inp.dataset.noteFor];
    if (v !== undefined) inp.value = v;
  });

  // Restore focus
  if (focusKey) {
    const next = el.querySelector('[data-focus-key="' + CSS.escape(focusKey) + '"]');
    if (next && typeof next.focus === 'function') {
      next.focus({ preventScroll: true });
      if (selStart !== null && typeof next.setSelectionRange === 'function') {
        try { next.setSelectionRange(selStart, selEnd); } catch (_) {}
      }
    }
  }
}

// ---- Renderers ----
function renderDecisions(decisions, projectCount) {
  const countEl = document.getElementById('decisions-count');
  const list = decisions || [];
  if (countEl) countEl.textContent = String(list.length);

  if (list.length === 0) {
    swapHTML('decisions', '<div class="empty">' + (hasActiveFilter() ? 'No decisions match filter.' : 'Nothing waiting on you.') + '</div>');
    return;
  }

  const rows = list.map(x => {
    const f = safeJSON(x.facts_json);
    const repoLabel = slugOf(x.project_id);
    const hasRef = x.ref_id && String(x.ref_id) !== '0';

    let title = f.title || '';
    if (!title) {
      if (x.kind === 'merge_approval' && hasRef) title = 'Approve merge of PR #' + x.ref_id;
      else title = x.kind || 'Decision';
    }

    const metaParts = [];
    if (f.target) metaParts.push('<div><strong>Target:</strong> <code>' + esc(f.target) + '</code></div>');
    if (f.reason) metaParts.push('<div><strong>Why:</strong> ' + esc(f.reason) + '</div>');
    if (f.impact) metaParts.push('<div><strong>Impact:</strong> ' + esc(f.impact) + '</div>');
    if (f.recommendation) metaParts.push('<div><strong>Recommendation:</strong> ' + esc(f.recommendation) + '</div>');

    const refParts = [];
    if (hasRef) {
      const refKind = x.ref_type === 'pr' ? 'pr' : 'issue';
      const refText = refLabel(x.project_id, refKind, x.ref_id);
      const linked = ghLink(x.project_id, refKind, x.ref_id, refText);
      refParts.push(linked || ('<code title="' + esc(fullRef(x.project_id, x.ref_id)) + '">' + esc(refText) + '</code>'));
    } else if (projectCount > 1) {
      refParts.push('<code title="' + esc(x.project_id) + '">' + esc(repoLabel) + '</code>');
    }
    if (x.pinned_sha) refParts.push('<code>' + esc(x.pinned_sha.slice(0, 7)) + '</code>');
    if (x.kind) refParts.push('<span class="pill warn">' + esc(x.kind) + '</span>');

    const recNorm = String(f.recommendation || '').trim().toLowerCase();
    const opts = x.options || [];
    const needsNote = opts.some(o => o.requires_note);

    const btns = opts.map((o, idx) => {
      let isPrimary = false;
      if (x.kind === 'merge_approval') {
        isPrimary = (o.key === 'merge');
      } else if (recNorm && String(o.key || '').trim().toLowerCase() === recNorm) {
        isPrimary = true;
      }
      const cls = isPrimary ? 'btn primary' : 'btn';
      const sha = o.pinned_sha || x.pinned_sha || '';
      return '<button type="button" class="' + cls + '"' +
        ' data-action="resolve"' +
        ' data-id="' + esc(x.id) + '"' +
        ' data-option="' + esc(o.key) + '"' +
        ' data-sha="' + esc(sha) + '"' +
        ' data-title="' + esc(title) + '"' +
        ' data-requires-note="' + (o.requires_note ? '1' : '0') + '"' +
        ' data-focus-key="dec-' + esc(x.id) + '-' + idx + '">' +
        esc(o.key) + '</button>';
    }).join('');

    const noteHTML = needsNote
      ? '<div class="note-row"><input type="text" class="note-input" data-note-for="' + esc(x.id) + '"' +
        ' data-focus-key="note-' + esc(x.id) + '" placeholder="Note (required for requeue)" aria-label="Note for ' + esc(title) + '">' +
        '<div class="note-error" data-note-err="' + esc(x.id) + '"></div></div>'
      : '';

    return '<tr>' +
      '<td>' +
        '<div class="dec-title">' + esc(title) + '</div>' +
        (f.question ? '<div class="dec-question">' + esc(f.question) + '</div>' : '') +
        (metaParts.length ? '<div class="dec-meta">' + metaParts.join('') + '</div>' : '') +
      '</td>' +
      '<td>' + refParts.join(' ') + '</td>' +
      '<td class="actions-cell">' + btns + noteHTML + '</td>' +
      '</tr>';
  }).join('');

  swapHTML('decisions',
    '<div class="table-wrap"><table><thead><tr><th>Decision</th><th>Target</th><th>Actions</th></tr></thead><tbody>' +
    rows + '</tbody></table></div>');
}

function renderPRs(prs, projectCount) {
  const list = prs || [];
  const countEl = document.getElementById('prs-count');
  if (countEl) countEl.textContent = String(list.length);
  if (list.length === 0) {
    swapHTML('prs', '<div class="empty">' + (hasActiveFilter() ? 'No pull requests match filter.' : 'No tracked pull requests.') + '</div>');
    return;
  }
  const rows = list.map(pr => {
    const label = refLabel(pr.project_id, 'pr', pr.number);
    const ci = String(pr.ci_state || '').toUpperCase();
    const ciCls = (ci === 'GREEN' || ci === 'SUCCESS') ? 'ok'
      : (ci === 'RED' || ci === 'FAILURE' || ci === 'ERROR') ? 'bad'
      : (ci === 'PENDING' || ci === 'RUNNING') ? 'warn'
      : '';
    const risk = pr.risk_effective || pr.risk_claimed || '';
    const hold = pr.hold_reason || '';
    return '<tr>' +
      '<td>' + ghLink(pr.project_id, 'pr', pr.number, label) + '</td>' +
      '<td><span class="pill">' + esc(pr.fsm_state) + '</span></td>' +
      '<td>' + (ci ? '<span class="pill ' + ciCls + '">' + esc(ci) + '</span>' : '') + '</td>' +
      '<td>' + esc(risk) + '</td>' +
      '<td>' + esc(hold) + '</td>' +
      '<td>' + (pr.head_sha ? '<code>' + esc(pr.head_sha.slice(0, 7)) + '</code>' : '') + '</td>' +
      '</tr>';
  }).join('');

  swapHTML('prs',
    '<div class="table-wrap"><table><thead><tr><th>PR</th><th>State</th><th>CI</th><th>Risk</th><th>Hold</th><th>SHA</th></tr></thead><tbody>' +
    rows + '</tbody></table></div>');
}

function renderIssues(issues, projectCount) {
  const list = issues || [];
  const countEl = document.getElementById('issues-count');
  if (countEl) countEl.textContent = String(list.length);
  if (list.length === 0) {
    swapHTML('issues', '<div class="empty">' + (hasActiveFilter() ? 'No issues match filter.' : 'No open issues synced.') + '</div>');
    return;
  }
  const rows = list.map(x => {
    const label = refLabel(x.project_id, 'issue', x.number);
    const labels = x.labels || [];
    const lowerLabels = labels.map(l => String(l).toLowerCase());
    const hasBlockedLabel = lowerLabels.includes('blocked') || lowerLabels.includes('on-hold') || lowerLabels.includes('hold');

    const stateCls = x.state === 'running' ? 'warn'
      : x.state === 'pr_open' ? 'ok'
      : x.state === 'blocked' ? 'warn'
      : '';

    let actionHTML;
    if (hasBlockedLabel) {
      actionHTML = '<button type="button" class="btn" disabled title="Blocked by GitHub label">Blocked</button>' +
        '<div class="muted">labelled blocked</div>';
    } else if (x.state === 'running') {
      actionHTML = '<button type="button" class="btn" disabled title="Worker is already running">Running</button>';
    } else if (x.state === 'pr_open') {
      actionHTML = '<button type="button" class="btn" disabled title="Pull request is already open">PR open</button>';
    } else if (x.state === 'blocked') {
      actionHTML = '<button type="button" class="btn" data-action="run"' +
        ' data-project="' + esc(x.project_id) + '"' +
        ' data-issue="' + esc(x.number) + '"' +
        ' data-title="' + esc(x.title) + '"' +
        ' data-focus-key="run-' + esc(x.project_id) + '-' + esc(x.number) + '"' +
        ' title="Previous run stopped blocked — click to retry">Retry</button>';
    } else {
      actionHTML = '<button type="button" class="btn" data-action="run"' +
        ' data-project="' + esc(x.project_id) + '"' +
        ' data-issue="' + esc(x.number) + '"' +
        ' data-title="' + esc(x.title) + '"' +
        ' data-focus-key="run-' + esc(x.project_id) + '-' + esc(x.number) + '">Run</button>';
    }

    return '<tr>' +
      '<td>' + ghLink(x.project_id, 'issue', x.number, label) + '</td>' +
      '<td><span class="pill ' + stateCls + '">' + esc(x.state) + '</span></td>' +
      '<td class="label-list">' + esc(labels.join(', ')) + '</td>' +
      '<td>' + esc(x.title) + '</td>' +
      '<td>' + actionHTML + '</td>' +
      '</tr>';
  }).join('');

  swapHTML('issues',
    '<div class="table-wrap"><table><thead><tr><th>Issue</th><th>State</th><th>Labels</th><th>Title</th><th>Action</th></tr></thead><tbody>' +
    rows + '</tbody></table></div>');
}

function runOutcomePill(run) {
  if (run.status === 'running') return { text: 'running', cls: 'warn' };
  if (run.status && run.status !== 'ok') return { text: run.status, cls: 'bad' };
  const res = safeJSON(run.result_json);
  const out = String(res.outcome || '').trim();
  if (!out) return { text: run.status || 'ok', cls: 'ok' };
  if (out === 'blocked' || out === 'needs_decision') return { text: out, cls: 'warn' };
  if (out === 'no_changes') return { text: out, cls: '' };
  if (out === 'pr_opened' || out === 'pr_updated' || out === 'completed' || out === 'ok' || out === 'success') {
    return { text: out, cls: 'ok' };
  }
  return { text: out, cls: 'bad' };
}

function renderRuns(runs, projectCount) {
  const list = runs || [];
  latestRuns = list;
  if (list.length === 0) {
    swapHTML('runs', '<div class="empty">' + (hasActiveFilter() ? 'No runs match filter.' : 'No runs yet.') + '</div>');
    return;
  }
  const rows = list.map(run => {
    const label = refLabel(run.project_id, 'issue', run.issue_number);
    const pill = runOutcomePill(run);
    const isSel = selectedRun && selectedRun.project === run.project_id && String(selectedRun.issue) === String(run.issue_number);
    return '<tr class="' + (isSel ? 'selected' : '') + '">' +
      '<td>' + ghLink(run.project_id, 'issue', run.issue_number, label) + '</td>' +
      '<td>' + esc(run.driver) + '</td>' +
      '<td><span class="pill ' + pill.cls + '">' + esc(pill.text) + '</span></td>' +
      '<td>' + esc(fmtDuration(run.duration_secs)) + '</td>' +
      '<td>$' + Number(run.cost_usd || 0).toFixed(2) + '</td>' +
      '<td><button type="button" class="btn" data-action="tail"' +
        ' data-project="' + esc(run.project_id) + '"' +
        ' data-issue="' + esc(run.issue_number) + '"' +
        ' data-focus-key="tail-' + esc(run.project_id) + '-' + esc(run.issue_number) + '">Tail</button></td>' +
      '</tr>';
  }).join('');

  swapHTML('runs',
    '<div class="table-wrap"><table><thead><tr><th>Issue</th><th>Driver</th><th>Outcome</th><th>Time</th><th>Cost</th><th></th></tr></thead><tbody>' +
    rows + '</tbody></table></div>');
}

// "read N of M" for issues and PRs; flags incremental reads and a hit page cap.
function fmtReadCoverage(sync) {
  if (!sync) return '<span class="muted">-</span>';
  let out = 'issues ' + sync.issues_read + ' of ' + sync.issues_total +
    ', PRs ' + sync.prs_read + ' of ' + sync.prs_total;
  if (sync.capped) out += ' <span class="pill warn">page cap hit</span>';
  else if (!sync.full_read) out += ' <span class="muted">(incremental)</span>';
  return out;
}

function renderProjects(projects) {
  const list = projects || [];
  if (list.length === 0) {
    swapHTML('projects', '<div class="empty">No projects registered.</div>');
    return;
  }
  const rows = list.map(p =>
    '<tr>' +
      '<td><code>' + esc(p.id) + '</code>' + (p.slug ? ' <span class="muted">(' + esc(p.slug) + ')</span>' : '') + '</td>' +
      '<td><span class="pill ' + (p.paused ? 'warn">paused' : 'ok">active') + '</span></td>' +
      '<td>' + fmtRelative(p.last_synced_at) + '</td>' +
      '<td>' + fmtReadCoverage(p.sync) + '</td>' +
      '<td><button type="button" class="btn" data-action="sync" data-project="' + esc(p.id) + '"' +
        ' title="Force a full read of all open issues and PRs on the next tick">Sync now</button></td>' +
    '</tr>'
  ).join('');

  swapHTML('projects',
    '<div class="table-wrap"><table><thead><tr><th>Project</th><th>Status</th><th>Last Sync</th><th>Read</th><th></th></tr></thead><tbody>' +
    rows + '</tbody></table></div>');
}

// ---- Actions (delegated listener, zero inline onclick strings) ----
async function resolveDecision(btn) {
  const id = btn.dataset.id;
  const option = btn.dataset.option;
  const sha = btn.dataset.sha || '';
  const title = btn.dataset.title || id;
  const requiresNote = btn.dataset.requiresNote === '1';

  let note = '';
  const noteInput = document.querySelector('input[data-note-for="' + CSS.escape(id) + '"]');
  const noteErr = document.querySelector('[data-note-err="' + CSS.escape(id) + '"]');
  if (noteErr) noteErr.textContent = '';
  if (noteInput) note = noteInput.value.trim();

  if (requiresNote && !note) {
    if (noteErr) noteErr.textContent = 'Enter a short note before clicking "' + option + '".';
    if (noteInput) noteInput.focus();
    return;
  }

  if (!confirm('Execute "' + option + '" for "' + title + '"?')) return;

  btn.disabled = true;
  btn.setAttribute('aria-busy', 'true');
  try {
    const r = await fetch('/v1/decisions/' + encodeURIComponent(id) + '/resolve', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ option, actor: 'local-webui', note, expected_sha: sha })
    });
    const data = await r.json().catch(() => ({}));
    if (!r.ok) { alert('Refused: ' + (data.error || r.status)); return; }
    delete noteDrafts[id];
    if (noteInput) noteInput.value = '';
    await refresh();
  } catch (err) {
    alert('Request failed: ' + err.message);
  } finally {
    btn.disabled = false;
    btn.removeAttribute('aria-busy');
  }
}

async function runIssue(btn) {
  const project = btn.dataset.project;
  const issue = Number(btn.dataset.issue);
  const title = btn.dataset.title || '';
  const promptText = title
    ? 'Start a worker for ' + project + '#' + issue + ' ("' + title + '")?'
    : 'Start a worker for ' + project + '#' + issue + '?';
  if (!confirm(promptText)) return;

  btn.disabled = true;
  btn.setAttribute('aria-busy', 'true');
  try {
    const r = await fetch('/v1/issues/run', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ project, issue, actor: 'local-webui' })
    });
    const data = await r.json().catch(() => ({}));
    if (!r.ok) { alert('Refused: ' + (data.reason || data.error || r.status)); return; }
    await refresh();
  } catch (err) {
    alert('Request failed: ' + err.message);
  } finally {
    btn.disabled = false;
    btn.removeAttribute('aria-busy');
  }
}

async function syncNow(btn) {
  const project = btn.dataset.project;
  btn.disabled = true;
  btn.setAttribute('aria-busy', 'true');
  try {
    const r = await fetch('/v1/projects/sync', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ project })
    });
    const data = await r.json().catch(() => ({}));
    if (!r.ok) { alert('Refused: ' + (data.error || r.status)); return; }
    btn.textContent = 'Queued';
  } catch (err) {
    alert('Request failed: ' + err.message);
  } finally {
    btn.disabled = false;
    btn.removeAttribute('aria-busy');
  }
}

async function tailRun(project, issue, silent) {
  selectedRun = { project, issue: String(issue) };
  const titleEl = document.getElementById('log-title');
  if (titleEl) titleEl.textContent = project + '#' + issue;
  const box = document.getElementById('log-box');
  if (!silent && box) box.textContent = 'Loading run log…';
  try {
    const r = await fetch('/v1/runs/tail?project=' + encodeURIComponent(project) + '&issue=' + encodeURIComponent(String(issue)));
    const text = r.ok ? (await r.text() || '(no stream events yet)') : ('Error: ' + await r.text());
    if (box && box.textContent !== text) {
      const atBottom = (box.scrollTop + box.clientHeight) >= (box.scrollHeight - 24);
      box.textContent = text;
      if (atBottom) box.scrollTop = box.scrollHeight;
    }
  } catch (err) {
    if (!silent && box) box.textContent = 'Error fetching run log: ' + err.message;
  }
}

document.addEventListener('click', ev => {
  const btn = ev.target.closest('button[data-action]');
  if (!btn || btn.disabled) return;
  const act = btn.dataset.action;
  if (act === 'resolve') resolveDecision(btn);
  else if (act === 'run') runIssue(btn);
  else if (act === 'sync') syncNow(btn);
  else if (act === 'tail') {
    tailRun(btn.dataset.project, btn.dataset.issue, false).then(() => {
      renderRuns(latestRuns, lastProjectCount);
    });
  }
});

let lastProjectCount = 1;

function setConnected(now) {
  lastUpdatedAt = now;
  const statusEl = document.getElementById('sync-status');
  if (statusEl) statusEl.textContent = 'Last updated ' + fmtClock(now);
  const banner = document.getElementById('conn-banner');
  if (banner) { banner.classList.remove('visible'); banner.textContent = ''; }
}

function setDisconnected(detail) {
  const banner = document.getElementById('conn-banner');
  const since = lastUpdatedAt ? ('showing data from ' + fmtClock(lastUpdatedAt)) : 'no data loaded yet';
  if (banner) {
    banner.textContent = 'Disconnected (' + detail + ') — ' + since + '.';
    banner.classList.add('visible');
  }
  const statusEl = document.getElementById('sync-status');
  if (statusEl) statusEl.textContent = lastUpdatedAt ? ('Disconnected (last ' + fmtClock(lastUpdatedAt) + ')') : 'Disconnected';
}

// ---- SAYT + Project filter ----
function hasActiveFilter() {
  return filterQuery.trim() !== '' || filterProject !== '';
}

function queryTokens() {
  return filterQuery.trim().toLowerCase().split(/\s+/).filter(Boolean);
}

function matchesFilter(projectID, parts) {
  if (filterProject && projectID !== filterProject) return false;
  const toks = queryTokens();
  if (toks.length === 0) return true;
  const hay = parts.filter(Boolean).join(' ').toLowerCase();
  return toks.every(tok => {
    if (hay.includes(tok)) return true;
    if (tok.startsWith('#') && tok.length > 1 && hay.includes(tok.slice(1))) return true;
    return false;
  });
}

function syncProjectSelect(projects) {
  const sel = document.getElementById('filter-project');
  if (!sel) return;
  const list = projects || [];
  if (list.length <= 1) {
    sel.hidden = true;
    if (filterProject) {
      filterProject = '';
      try { localStorage.removeItem('swarmd.projectFilter'); } catch (_) {}
    }
    return;
  }
  sel.hidden = false;
  const ids = list.map(p => p.id);
  const key = ids.join('|');
  if (sel.dataset.optionsKey !== key) {
    sel.innerHTML = '<option value="">All projects (' + ids.length + ')</option>' +
      ids.map(id => '<option value="' + esc(id) + '">' + esc(id) + '</option>').join('');
    sel.dataset.optionsKey = key;
  }
  if (filterProject && !ids.includes(filterProject)) {
    filterProject = '';
    try { localStorage.removeItem('swarmd.projectFilter'); } catch (_) {}
  }
  if (sel.value !== filterProject) sel.value = filterProject;
}

function renderSnapshot(d) {
  if (!d) return;
  const un = document.getElementById('unattended-status');
  if (un) {
    if (d.unattended) {
      un.textContent = d.unattended.summary;
      un.hidden = false;
    } else {
      un.hidden = true;
    }
  }
  const projects = d.projects || [];
  projectSlugs = {};
  projects.forEach(p => { if (p.slug) projectSlugs[p.id] = p.slug; });
  syncProjectSelect(projects);
  const projectCount = filterProject ? 1 : projects.length;
  lastProjectCount = projectCount;

  const allDecs = d.open_decisions || [];
  const allPRs = d.pull_requests || [];
  const allIssues = d.issues || [];
  const allRuns = d.recent_runs || [];

  // Drop drafts for decisions that no longer exist (resolved elsewhere).
  const liveDecIDs = new Set(allDecs.map(x => String(x.id)));
  Object.keys(noteDrafts).forEach(k => { if (!liveDecIDs.has(k)) delete noteDrafts[k]; });

  const filteredDecs = allDecs.filter(x => {
    const f = safeJSON(x.facts_json);
    return matchesFilter(x.project_id, [
      x.project_id, slugOf(x.project_id), ...refHay(x.project_id, x.ref_type === 'pr' ? 'pr' : 'issue', x.ref_id), x.kind, f.title, f.question, f.target, f.reason
    ]);
  });
  const filteredPRs = allPRs.filter(pr => matchesFilter(pr.project_id, [
    pr.project_id, slugOf(pr.project_id), ...refHay(pr.project_id, 'pr', pr.number), pr.fsm_state, pr.ci_state, pr.head_sha, pr.hold_reason
  ]));
  const filteredIssues = allIssues.filter(x => matchesFilter(x.project_id, [
    x.project_id, slugOf(x.project_id), ...refHay(x.project_id, 'issue', x.number), x.title, x.state, (x.labels || []).join(' ')
  ]));
  const filteredRuns = allRuns.filter(run => {
    const res = safeJSON(run.result_json);
    return matchesFilter(run.project_id, [
      run.project_id, slugOf(run.project_id), ...refHay(run.project_id, 'issue', run.issue_number), run.driver, run.status, res.outcome
    ]);
  });

  renderDecisions(filteredDecs, projectCount);
  renderPRs(filteredPRs, projectCount);
  renderIssues(filteredIssues, projectCount);
  renderRuns(filteredRuns, projectCount);
  renderProjects(projects);

  const clearBtn = document.getElementById('filter-clear');
  if (clearBtn) clearBtn.hidden = !hasActiveFilter();
  const sumEl = document.getElementById('filter-summary');
  if (sumEl) {
    if (hasActiveFilter()) {
      sumEl.textContent = 'Showing ' + filteredIssues.length + '/' + allIssues.length + ' issues · ' +
        filteredPRs.length + '/' + allPRs.length + ' PRs · ' +
        filteredDecs.length + '/' + allDecs.length + ' decisions';
    } else {
      sumEl.textContent = allIssues.length + ' issues · ' + allPRs.length + ' PRs · ' + allDecs.length + ' decisions';
    }
  }
}

(function initFilterControls() {
  const qEl = document.getElementById('filter-query');
  const pEl = document.getElementById('filter-project');
  const cEl = document.getElementById('filter-clear');
  if (qEl) {
    qEl.addEventListener('input', () => {
      filterQuery = qEl.value;
      renderSnapshot(lastSnapshot);
    });
    qEl.addEventListener('keydown', ev => {
      if (ev.key === 'Escape' && qEl.value) {
        qEl.value = '';
        filterQuery = '';
        renderSnapshot(lastSnapshot);
      }
    });
  }
  if (pEl) {
    pEl.addEventListener('change', () => {
      filterProject = pEl.value;
      try {
        if (filterProject) localStorage.setItem('swarmd.projectFilter', filterProject);
        else localStorage.removeItem('swarmd.projectFilter');
      } catch (_) {}
      renderSnapshot(lastSnapshot);
    });
  }
  if (cEl) {
    cEl.addEventListener('click', () => {
      filterQuery = '';
      filterProject = '';
      if (qEl) qEl.value = '';
      if (pEl) pEl.value = '';
      try { localStorage.removeItem('swarmd.projectFilter'); } catch (_) {}
      renderSnapshot(lastSnapshot);
    });
  }
  document.addEventListener('keydown', ev => {
    if (ev.key !== '/' || ev.ctrlKey || ev.metaKey || ev.altKey) return;
    const tag = (document.activeElement && document.activeElement.tagName || '').toLowerCase();
    if (tag === 'input' || tag === 'textarea' || tag === 'select') return;
    if (qEl) {
      ev.preventDefault();
      qEl.focus();
    }
  });
})();

async function refresh() {
  try {
    const r = await fetch('/v1/status', { cache: 'no-store' });
    if (!r.ok) {
      setDisconnected('HTTP ' + r.status);
      return;
    }
    const d = await r.json();
    lastSnapshot = d;
    renderSnapshot(d);
    setConnected(new Date());

    // Keep the selected run log fresh while that run is actively running.
    if (selectedRun) {
      const active = (d.recent_runs || []).find(
        run => run.project_id === selectedRun.project &&
               String(run.issue_number) === selectedRun.issue &&
               run.status === 'running'
      );
      if (active) await tailRun(selectedRun.project, selectedRun.issue, true);
    }
  } catch (err) {
    setDisconnected(err.message || 'network error');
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
