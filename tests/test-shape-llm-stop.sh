#!/usr/bin/env bash
# test-shape-llm-stop.sh — Deterministic tests for llm-stop.sh.
# Exercises clean SIGTERM-before-tmux-kill ordering, watcher-check.sh
# compatibility (stopped-deliberately), live iss-* worker guard, --watcher-only,
# --force, --dry-run, recycled-PID protection, and unresponsive watcher handling.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LLM_STOP="$REPO_ROOT/llm-stop.sh"
WATCHER_CHECK="$REPO_ROOT/scripts/watcher-check.sh"

TMP="$(mktemp -d)"
PIDS_TO_CLEAN=()
cleanup() {
    local p
    for p in "${PIDS_TO_CLEAN[@]:-}"; do
        [ -n "$p" ] && kill -KILL "$p" 2>/dev/null || true
    done
    rm -rf "$TMP"
}
trap cleanup EXIT

PASS=0
FAIL=0
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1" >&2; FAIL=$((FAIL + 1)); }

# Build a stubbed tmux on PATH that records calls and answers has-session /
# list-windows / kill-session from files in STUB_STATE.
STUB_BIN="$TMP/bin"
mkdir -p "$STUB_BIN"

cat > "$STUB_BIN/tmux" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "TMUX_ENV=${TMUX:-<unset>} ARGS=$*" >> "$STUB_TMUX_LOG"
socket=""
if [ "${1:-}" = "-L" ]; then
    socket="$2"
    shift 2
fi
cmd="${1:-}"
shift || true
case "$cmd" in
    has-session)
        [ -f "$STUB_TMUX_SESSION" ] && [ "$(cat "$STUB_TMUX_SESSION")" = "$socket:${2:-}" ]
        ;;
    list-windows)
        [ -f "$STUB_TMUX_WINDOWS" ] && cat "$STUB_TMUX_WINDOWS"
        ;;
    kill-session)
        # Record whether watcher-stopped already existed at kill-session time.
        if [ -n "${STUB_STOPPED_CHECK:-}" ] && [ -e "$STUB_STOPPED_CHECK" ]; then
            echo "STOPPED_BEFORE_KILL=1" >> "$STUB_TMUX_LOG"
        else
            echo "STOPPED_BEFORE_KILL=0" >> "$STUB_TMUX_LOG"
        fi
        rm -f "$STUB_TMUX_SESSION"
        ;;
    *)
        exit 0
        ;;
esac
EOF
chmod +x "$STUB_BIN/tmux"

# Fake coordinator-watch.sh script whose cmdline contains "coordinator-watch".
FAKE_WATCHER="$TMP/fake-coordinator-watch.sh"
cat > "$FAKE_WATCHER" <<'EOF'
#!/usr/bin/env bash
mode="$1"
marker="$2"
if [ "$mode" = "clean" ]; then
    trap ': > "'"$marker"'"; exit 143' TERM INT
else
    trap '' TERM
fi
while true; do sleep 0.2; done
EOF
chmod +x "$FAKE_WATCHER"

new_case_dir() {
    local name="$1"
    local d="$TMP/$name/myproj"
    mkdir -p "$d/.swarm"
    echo "$d"
}

LAST_WATCHER_PID=""
spawn_fake_watcher() {
    local mode="$1" proj="$2"
    bash "$FAKE_WATCHER" "$mode" "$proj/.swarm/watcher-stopped" </dev/null >/dev/null 2>&1 &
    local pid=$!
    PIDS_TO_CLEAN+=("$pid")
    printf 'pid=%s\nscript_mtime_at_launch=1\n' "$pid" > "$proj/.swarm/coordinator-watch.state"
    # Give bash a moment to install its trap.
    sleep 0.2
    LAST_WATCHER_PID="$pid"
}

export PATH="$STUB_BIN:$PATH"

echo "=== Test 1: --help and invalid args ==="
if "$LLM_STOP" --help >/dev/null; then
    pass "--help exits 0"
else
    fail "--help exited nonzero"
fi
rc=0; "$LLM_STOP" --bogus >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] && pass "unknown flag exits 2" || fail "unknown flag exited $rc (expected 2)"
rc=0; "$LLM_STOP" "$TMP/no-such-dir" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] && pass "missing dir exits 2" || fail "missing dir exited $rc (expected 2)"

echo "=== Test 2: clean --session stop orders SIGTERM before tmux kill-session ==="
proj="$(new_case_dir t2)"
spawn_fake_watcher clean "$proj"; pid="$LAST_WATCHER_PID"
export STUB_TMUX_LOG="$TMP/t2.tmux.log"
export STUB_TMUX_SESSION="$TMP/t2.session"
export STUB_TMUX_WINDOWS="$TMP/t2.windows"
export STUB_STOPPED_CHECK="$proj/.swarm/watcher-stopped"
printf 'swarm-myproj:llm-myproj' > "$STUB_TMUX_SESSION"
printf 'coordinator\nutil\n' > "$STUB_TMUX_WINDOWS"

TMUX="/tmp/some-other-socket,123,0" "$LLM_STOP" "$proj" >/dev/null
if ! kill -0 "$pid" 2>/dev/null; then
    pass "watcher exited on SIGTERM"
else
    fail "watcher pid $pid still alive"
fi
if grep -q '^STOPPED_BEFORE_KILL=1$' "$STUB_TMUX_LOG"; then
    pass ".swarm/watcher-stopped written BEFORE tmux kill-session"
else
    fail ".swarm/watcher-stopped missing before tmux kill-session"
fi
if grep -q 'TMUX_ENV=<unset> ARGS=-L swarm-myproj kill-session -t llm-myproj' "$STUB_TMUX_LOG"; then
    pass "cleared caller TMUX and targeted -L swarm-myproj"
else
    fail "unexpected tmux kill-session invocation: $(cat "$STUB_TMUX_LOG")"
fi
wc_out="$("$WATCHER_CHECK" --status "$proj")"
case "$wc_out" in
    stopped-deliberately*watcher-stopped*)
        pass "watcher-check.sh --status reports '$wc_out'"
        ;;
    *)
        fail "watcher-check.sh --status reported '$wc_out'"
        ;;
esac

echo "=== Test 3: refuses --session when live iss-* windows exist ==="
proj="$(new_case_dir t3)"
spawn_fake_watcher clean "$proj"; pid="$LAST_WATCHER_PID"
export STUB_TMUX_LOG="$TMP/t3.tmux.log"
export STUB_TMUX_SESSION="$TMP/t3.session"
export STUB_TMUX_WINDOWS="$TMP/t3.windows"
export STUB_STOPPED_CHECK="$proj/.swarm/watcher-stopped"
printf 'swarm-myproj:llm-myproj' > "$STUB_TMUX_SESSION"
printf 'coordinator\nutil\niss-42\n' > "$STUB_TMUX_WINDOWS"

rc=0; "$LLM_STOP" "$proj" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 3 ] && pass "exits 3 on live iss-42 window" || fail "expected exit 3, got $rc"
if kill -0 "$pid" 2>/dev/null; then
    pass "watcher left running on refusal"
else
    fail "watcher was killed despite refusal"
fi
if [ -f "$STUB_TMUX_SESSION" ]; then
    pass "tmux session kept alive on refusal"
else
    fail "tmux session was killed despite refusal"
fi

echo "=== Test 4: --watcher-only stops watcher while keeping live iss-* windows ==="
"$LLM_STOP" --watcher-only "$proj" >/dev/null
if ! kill -0 "$pid" 2>/dev/null && [ -e "$proj/.swarm/watcher-stopped" ]; then
    pass "--watcher-only stopped watcher and left watcher-stopped"
else
    fail "--watcher-only did not stop watcher cleanly"
fi
if [ -f "$STUB_TMUX_SESSION" ]; then
    pass "--watcher-only preserved tmux session"
else
    fail "--watcher-only killed tmux session"
fi

echo "=== Test 5: --session --force proceeds with live iss-* windows ==="
spawn_fake_watcher clean "$proj"; pid="$LAST_WATCHER_PID"
"$LLM_STOP" --session --force "$proj" >/dev/null
if ! kill -0 "$pid" 2>/dev/null && [ ! -f "$STUB_TMUX_SESSION" ]; then
    pass "--force stopped watcher and killed session with live workers"
else
    fail "--force did not complete teardown"
fi

echo "=== Test 6: --dry-run makes no changes ==="
proj="$(new_case_dir t6)"
spawn_fake_watcher clean "$proj"; pid="$LAST_WATCHER_PID"
export STUB_TMUX_LOG="$TMP/t6.tmux.log"
export STUB_TMUX_SESSION="$TMP/t6.session"
export STUB_TMUX_WINDOWS="$TMP/t6.windows"
printf 'swarm-myproj:llm-myproj' > "$STUB_TMUX_SESSION"
printf 'coordinator\nutil\n' > "$STUB_TMUX_WINDOWS"

out="$("$LLM_STOP" --dry-run "$proj")"
if kill -0 "$pid" 2>/dev/null && [ ! -e "$proj/.swarm/watcher-stopped" ] && [ -f "$STUB_TMUX_SESSION" ] && grep -q 'dry-run' <<<"$out"; then
    pass "--dry-run left watcher, marker, and session untouched"
else
    fail "--dry-run modified state"
fi
kill -KILL "$pid" 2>/dev/null || true

echo "=== Test 7: recycled PID (non-watcher process) is never signalled ==="
proj="$(new_case_dir t7)"
sleep 60 &
other_pid=$!
PIDS_TO_CLEAN+=("$other_pid")
printf 'pid=%s\nscript_mtime_at_launch=1\n' "$other_pid" > "$proj/.swarm/coordinator-watch.state"
export STUB_TMUX_LOG="$TMP/t7.tmux.log"
export STUB_TMUX_SESSION="$TMP/t7.session"
rm -f "$STUB_TMUX_SESSION"

"$LLM_STOP" "$proj" >/dev/null
if kill -0 "$other_pid" 2>/dev/null; then
    pass "unrelated live PID was not signalled"
else
    fail "unrelated live PID was killed!"
fi
if [ -e "$proj/.swarm/watcher-stopped" ]; then
    pass "wrote watcher-stopped for already-dead watcher state"
else
    fail "did not write watcher-stopped"
fi
kill -KILL "$other_pid" 2>/dev/null || true

echo "=== Test 8: unresponsive watcher (ignores SIGTERM) ==="
proj="$(new_case_dir t8)"
spawn_fake_watcher ignore "$proj"; pid="$LAST_WATCHER_PID"
export STUB_TMUX_LOG="$TMP/t8.tmux.log"
export STUB_TMUX_SESSION="$TMP/t8.session"
export STUB_TMUX_WINDOWS="$TMP/t8.windows"
export STUB_STOPPED_CHECK="$proj/.swarm/watcher-stopped"
printf 'swarm-myproj:llm-myproj' > "$STUB_TMUX_SESSION"
printf 'coordinator\nutil\n' > "$STUB_TMUX_WINDOWS"

rc=0; LLM_STOP_WAIT_SECS=1 "$LLM_STOP" "$proj" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 4 ] && pass "exits 4 when watcher ignores SIGTERM without --force" || fail "expected exit 4, got $rc"
[ -f "$STUB_TMUX_SESSION" ] && pass "aborted before tmux kill-session on exit 4" || fail "killed tmux despite exit 4"

LLM_STOP_WAIT_SECS=1 "$LLM_STOP" --force "$proj" >/dev/null 2>&1
if ! kill -0 "$pid" 2>/dev/null && [ -e "$proj/.swarm/watcher-stopped" ] && [ ! -f "$STUB_TMUX_SESSION" ]; then
    pass "--force SIGKILLed stuck watcher, wrote marker, and killed session"
else
    fail "--force did not recover from stuck watcher"
fi

echo "=== Test 9: idempotent on already-stopped project ==="
proj="$(new_case_dir t9)"
rm -f "$STUB_TMUX_SESSION"
if "$LLM_STOP" "$proj" >/dev/null; then
    pass "idempotent exit 0 when nothing running"
else
    fail "failed on already-stopped project"
fi

echo "=== Summary: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
