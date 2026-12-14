#!/usr/bin/env bash
# Antigravity receives the swarm prompt and model; unknown workers fail closed.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d -t agy-shape-XXXXXX)"
cleanup() {
    rm -rf "$TEST_DIR"
}
trap cleanup EXIT
mkdir -p "$TEST_DIR/bin"
cat > "$TEST_DIR/bin/agy" <<'EOF'
#!/usr/bin/env bash
if [ -n "${AGY_ARGS_LOG:-}" ]; then
    printf '%s\n' "$*" >> "$AGY_ARGS_LOG"
    printf '%s\n' "${!#}" >> "$AGY_PROMPT_LOG"
    [ -n "${AGY_PROBE_ENV_LOG:-}" ] && printf '%s\n' "${STATUSLINE_PROBE:-}" >> "$AGY_PROBE_ENV_LOG"
fi
printf 'AGY_RUN_COMPLETE\n'
exit "${AGY_EXIT:-0}"
EOF
chmod +x "$TEST_DIR/bin/agy"
export PATH="$TEST_DIR/bin:$PATH"
export AGY_ARGS_LOG="$TEST_DIR/agy.args" AGY_PROMPT_LOG="$TEST_DIR/agy.prompt" AGY_PROBE_ENV_LOG="$TEST_DIR/agy.probe_env"

printf 'COORDINATOR PROCEDURE\n' > "$TEST_DIR/system.md"
printf 'START REQUEST\n' > "$TEST_DIR/start.md"
(cd "$TEST_DIR" && env -u STATUSLINE_PROBE XDG_RUNTIME_DIR="$TEST_DIR/run" COORD_MODEL=test-flash COORDINATOR_HEADLESS=1 "$ROOT/scripts/coordinator-agy.sh" "$TEST_DIR/system.md" "$TEST_DIR/start.md")
grep -qF -- '--model test-flash --print' "$AGY_ARGS_LOG"
grep -q COORDINATOR.PROCEDURE "$AGY_PROMPT_LOG"
grep -q START.REQUEST "$AGY_PROMPT_LOG"
grep -qF -- "$TEST_DIR/run/claude-statusline-$(basename "$TEST_DIR")-coordinator.json" "$AGY_PROBE_ENV_LOG"
[ ! -e "$TEST_DIR/start.md" ]

printf 'INTERACTIVE REQUEST\n' > "$TEST_DIR/interactive.md"
STATUSLINE_PROBE="$TEST_DIR/custom-probe.json" COORD_MODEL=test-flash COORDINATOR_HEADLESS=0 "$ROOT/scripts/coordinator-agy.sh" "$TEST_DIR/system.md" "$TEST_DIR/interactive.md"
grep -qF -- '--prompt-interactive' "$AGY_ARGS_LOG"
grep -qF -- "$TEST_DIR/custom-probe.json" "$AGY_PROBE_ENV_LOG"

# Experimental agy pane busy + composer chrome detection (_pane-composer.sh)
# shellcheck source=../scripts/_pane-composer.sh
. "$ROOT/scripts/_pane-composer.sh"
printf '%s\n' "esc to cancel          accept-edits · Gemini 4 Neon · high · █ 90%(5d)" | LC_ALL=C grep -E "$PANE_BUSY_PATTERN_DEFAULT" >/dev/null
if printf '%s\n' "You can press esc to cancel a turn" | LC_ALL=C grep -E "$PANE_BUSY_PATTERN_DEFAULT" >/dev/null; then
    echo 'FAIL: mid-line prose matched agy busy pattern' >&2
    exit 1
fi
tmux() {
    cat "$TEST_DIR/fake-pane.txt"
}
cat > "$TEST_DIR/fake-pane.txt" <<'PANE'
────────────────────────────────────────────────────────────────────────────────
> Accept-edits mode: file edits auto-approved (shift+tab to cycle)
─────────────────────────────────────────────────────────────────── ctx 13% ──
? for shortcuts                              accept-edits · Gemini 4 Neon · high · █ 90%(5d)
Gemini 4 Neon (High) · llm-swarm-runner · ctx: 65k/500k (13%)
PANE
compact_composer_clear fake:coordinator.0
cat > "$TEST_DIR/fake-pane.txt" <<'PANE'
────────────────────────────────────────────────────────────────────────────────
> merge 1135
─────────────────────────────────────────────────────────────────── ctx 13% ──
? for shortcuts                              accept-edits · Gemini 4 Neon · high · █ 90%(5d)
PANE
if compact_composer_clear fake:coordinator.0; then
    echo 'FAIL: unsent text in agy composer read as clear' >&2
    exit 1
fi
unset -f tmux

WT="$TEST_DIR/wt"
mkdir -p "$WT/.swarm/tasks/inbox"
printf 'WORKER TASK\n' > "$WT/.swarm/tasks/inbox/t1.md"
set +e
(cd "$WT" && AGY_EXIT=7 WORKER_HEADLESS=1 WORKER_MODEL=test-worker LLM_SWARM_DIR="$ROOT" timeout 4 "$ROOT/scripts/worker-listener.sh" agy) >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 124 ]
grep -q '"exit_code": 7' "$WT/.swarm/tasks/done/t1.err.json"
grep -q '"agent": "agy"' "$WT/.swarm/tasks/done/t1.err.json"
grep -qF -- '--model test-worker --dangerously-skip-permissions --print' "$AGY_ARGS_LOG"
grep -q WORKER.TASK "$AGY_PROMPT_LOG"
grep -q 'Worker conventions' "$AGY_PROMPT_LOG"

if (cd "$WT" && LLM_SWARM_DIR="$ROOT" COORDINATOR_CMD=unknown NON_INTERACTIVE=1 WATCH=0 \
    "$ROOT/llm-start.sh" 'bad backend') >"$TEST_DIR/unknown-coord.log" 2>&1; then
    echo 'FAIL: unsupported coordinator backend succeeded' >&2
    exit 1
fi
grep -q 'unsupported COORDINATOR_CMD' "$TEST_DIR/unknown-coord.log"

printf 'touch %s\n' "$TEST_DIR/should-not-exist" > "$WT/.swarm/tasks/inbox/t2.md"
if (cd "$WT" && LLM_SWARM_DIR="$ROOT" "$ROOT/scripts/worker-listener.sh" unknown) >"$TEST_DIR/unknown.log" 2>&1; then
    echo 'FAIL: unsupported worker backend succeeded' >&2
    exit 1
fi
[ ! -e "$TEST_DIR/should-not-exist" ]
grep -q 'unsupported WORKER_CMD' "$TEST_DIR/unknown.log"
echo 'PASS: agy coordinator/worker prompts and models, failure outcome, unknown-backend guard'
