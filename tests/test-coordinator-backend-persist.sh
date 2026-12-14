#!/usr/bin/env bash
# Coordinator backend overrides (COORDINATOR_CMD/MODEL/HEADLESS/VERBOSE) set at
# CLI launch must persist across watcher wakes and bare external llm-start.sh
# re-runs instead of falling back to claude; .swarm/.env-configured values must
# NOT be frozen into tmux session env so edits/symlink flips stay live; and
# hybrid swarms (claude coordinator + agy/gemini worker) must still discover
# GEMINI_API_KEY.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v tmux >/dev/null || { echo "SKIP: no tmux"; exit 0; }

TEST_DIR="$(mktemp -d -t coord-backend-persist-XXXXXX)"
P1="$TEST_DIR/proj-cli-$$"
P2="$TEST_DIR/proj-envfile-$$"
P3="$TEST_DIR/proj-hybrid-$$"
SOCK1="swarm-$(basename "$P1")"; SESS1="llm-$(basename "$P1")"
SOCK2="swarm-$(basename "$P2")"; SESS2="llm-$(basename "$P2")"
SOCK3="swarm-$(basename "$P3")"; SESS3="llm-$(basename "$P3")"

cleanup() {
    for _s in "$SOCK1" "$SOCK2" "$SOCK3"; do
        command tmux -L "$_s" kill-server 2>/dev/null || true
    done
    rm -rf "$TEST_DIR"
}
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/tmux-isolate.sh"
trap 'cleanup; tmux_isolate_cleanup' EXIT

mkdir -p "$P1" "$P2/.swarm" "$P3" "$TEST_DIR/bin"
git -C "$P1" init -q
git -C "$P2" init -q
git -C "$P3" init -q

cat > "$TEST_DIR/bin/agy" <<'EOF'
#!/usr/bin/env bash
printf 'agy %s\n' "$*" >> "$TEST_CALL_LOG"
printf 'AGY_DONE\n'
EOF
cat > "$TEST_DIR/bin/codex" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
printf 'codex %s\n' "$*" >> "$TEST_CALL_LOG"
printf 'CODEX_DONE\n'
EOF
cat > "$TEST_DIR/bin/claude" <<'EOF'
#!/usr/bin/env bash
printf 'claude %s\n' "$*" >> "$TEST_CALL_LOG"
printf 'CLAUDE_DONE\n'
EOF
chmod +x "$TEST_DIR/bin/agy" "$TEST_DIR/bin/codex" "$TEST_DIR/bin/claude"

export PATH="$TEST_DIR/bin:$PATH"
export LLM_SWARM_DIR="$ROOT"
export TMUX_CONF=/dev/null
export NON_INTERACTIVE=1 WATCH=0 STATUS=0
export TEST_CALL_LOG="$TEST_DIR/calls.log"
: > "$TEST_CALL_LOG"

wait_pane_dead() {
    local sock="$1" sess="$2" marker="$3" attempt state
    for ((attempt=0; attempt<150; attempt++)); do
        state="$(command tmux -L "$sock" list-panes -t "$sess:coordinator" -F '#{pane_dead}' 2>/dev/null || true)"
        if [ "$state" = "1" ] && command tmux -L "$sock" capture-pane -t "$sess:coordinator" -p 2>/dev/null | grep -q "$marker"; then
            return 0
        fi
        sleep 0.1
    done
    echo "FAIL: $sess:coordinator did not finish with $marker" >&2
    command tmux -L "$sock" capture-pane -t "$sess:coordinator" -p >&2 || true
    return 1
}

# ── Test 1: CLI launch persists across bare external follow-up ──────────────
# Pre-seed an isolated tmux server with default-shell /bin/sh so login profiles
# cannot reorder PATH ahead of our stub binaries (matches test-codex-coordinator-pane.sh).
command tmux -L "$SOCK1" new-session -d -s setup -n setup -c "$P1"
command tmux -L "$SOCK1" set-option -g default-command /bin/sh

(cd "$P1" && GEMINI_API_KEY=dummy-key COORDINATOR_CMD=agy COORDINATOR_HEADLESS=1 COORDINATOR_MODEL=test-neon \
    "$ROOT/llm-start.sh" "First turn") >/dev/null
wait_pane_dead "$SOCK1" "$SESS1" AGY_DONE

# Verify tmux session env captured the caller overrides (for watcher inheritance)
for expect in "COORDINATOR_CMD=agy" "COORDINATOR_HEADLESS=1" "COORDINATOR_MODEL=test-neon"; do
    k="${expect%%=*}"
    got="$(command tmux -L "$SOCK1" show-environment -t "$SESS1" "$k" 2>/dev/null || true)"
    [ "$got" = "$expect" ] || { echo "FAIL: session env $k expected '$expect', got '$got'" >&2; exit 1; }
done

# Bare external re-run with NO COORDINATOR_* env vars set must stay on agy + test-neon
(cd "$P1" && env -u COORDINATOR_CMD -u COORDINATOR_MODEL -u COORDINATOR_HEADLESS -u COORDINATOR_VERBOSE \
    GEMINI_API_KEY=dummy-key "$ROOT/llm-start.sh" "Second turn") >/dev/null
wait_pane_dead "$SOCK1" "$SESS1" AGY_DONE

agy_calls="$(grep -c '^agy .*--model test-neon --print' "$TEST_CALL_LOG" || true)"
claude_calls="$(grep -c '^claude ' "$TEST_CALL_LOG" || true)"
[ "$agy_calls" -eq 2 ] || { echo "FAIL: expected 2 agy calls with --model test-neon --print, got $agy_calls" >&2; cat "$TEST_CALL_LOG" >&2; exit 1; }
[ "$claude_calls" -eq 0 ] || { echo "FAIL: unexpected fallback to claude ($claude_calls calls)" >&2; cat "$TEST_CALL_LOG" >&2; exit 1; }
echo "PASS: CLI-launched agy coordinator persists across bare follow-up wakes"

# ── Test 2: .swarm/.env-configured backend stays live (not frozen in tmux env)
: > "$TEST_CALL_LOG"
cat > "$P2/.swarm/.env" <<'EOF'
COORDINATOR_CMD=agy
COORDINATOR_HEADLESS=1
EOF
command tmux -L "$SOCK2" new-session -d -s setup -n setup -c "$P2"
command tmux -L "$SOCK2" set-option -g default-command /bin/sh

(cd "$P2" && GEMINI_API_KEY=dummy-key "$ROOT/llm-start.sh" "Envfile turn 1") >/dev/null
wait_pane_dead "$SOCK2" "$SESS2" AGY_DONE

# Must NOT be frozen into session env when it came from .swarm/.env
if command tmux -L "$SOCK2" show-environment -t "$SESS2" COORDINATOR_CMD >/dev/null 2>&1; then
    echo "FAIL: file-loaded COORDINATOR_CMD was frozen into tmux session env" >&2
    exit 1
fi

# Flip .swarm/.env to codex and run a follow-up wake — must switch cleanly
cat > "$P2/.swarm/.env" <<'EOF'
COORDINATOR_CMD=codex
EOF
(cd "$P2" && "$ROOT/llm-start.sh" "Envfile turn 2") >/dev/null
wait_pane_dead "$SOCK2" "$SESS2" CODEX_DONE
grep -q '^codex ' "$TEST_CALL_LOG" || { echo "FAIL: flipping .swarm/.env to codex did not take effect" >&2; cat "$TEST_CALL_LOG" >&2; exit 1; }
echo "PASS: .swarm/.env backend is not frozen in tmux env and flips cleanly"

# ── Test 3: hybrid swarm (claude coordinator + agy worker) OAuth vs API fallback
# Without a host OAuth token, agy falls back to GEMINI_API_KEY in $P3/.env.
# With a host OAuth token, agy stays on OAuth and does NOT leak GEMINI_API_KEY.
mkdir -p "$TEST_DIR/no-oauth-home" "$TEST_DIR/oauth-home/.gemini/antigravity-cli"
printf 'oauth-token\n' > "$TEST_DIR/oauth-home/.gemini/antigravity-cli/antigravity-oauth-token"
printf 'GEMINI_API_KEY=from-project-env-file\n' > "$P3/.env"
command tmux -L "$SOCK3" new-session -d -s setup -n setup -c "$P3"
command tmux -L "$SOCK3" set-option -g default-command /bin/sh

(cd "$P3" && env -u GEMINI_API_KEY HOME="$TEST_DIR/no-oauth-home" COORDINATOR_CMD=claude COORDINATOR_HEADLESS=1 WORKER_CMD=agy \
    "$ROOT/llm-start.sh" "Hybrid turn") >/dev/null
got_key="$(command tmux -L "$SOCK3" show-environment -t "$SESS3" GEMINI_API_KEY 2>/dev/null || true)"
[ "$got_key" = "GEMINI_API_KEY=from-project-env-file" ] \
    || { echo "FAIL: hybrid claude+agy swarm without OAuth did not discover GEMINI_API_KEY from project .env" >&2; exit 1; }
command tmux -L "$SOCK3" kill-session -t "$SESS3" 2>/dev/null || true
(cd "$P3" && env -u GEMINI_API_KEY HOME="$TEST_DIR/oauth-home" COORDINATOR_CMD=claude COORDINATOR_HEADLESS=1 WORKER_CMD=agy \
    "$ROOT/llm-start.sh" "Hybrid oauth turn") >/dev/null
if command tmux -L "$SOCK3" show-environment -t "$SESS3" GEMINI_API_KEY >/dev/null 2>&1; then
    echo "FAIL: hybrid claude+agy swarm leaked GEMINI_API_KEY despite host OAuth token" >&2
    exit 1
fi
echo "PASS: hybrid claude+agy prefers host OAuth and falls back to GEMINI_API_KEY only when absent"
