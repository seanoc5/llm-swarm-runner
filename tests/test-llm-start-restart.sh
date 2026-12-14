#!/usr/bin/env bash
# test-llm-start-restart.sh — verify `llm-start.sh --restart`:
#   1. Refuses to run from inside the coordinator window itself (exit 2).
#   2. Kills and recreates the coordinator window and replaces the watcher pane
#      in `util` while leaving the `util` bash pane and worker (`iss-*`) windows
#      untouched.
set -euo pipefail

green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
command -v tmux >/dev/null 2>&1 || red "tmux not found"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d -t llm-start-restart-XXXXXX)"
PROJ="$T/repro"
mkdir -p "$PROJ/.swarm" "$T/bin"
SOCK="swarm-repro"
SESS="llm-repro"

. "$ROOT/tests/lib/tmux-isolate.sh"
cleanup() {
    tmux -L "$SOCK" kill-server 2>/dev/null || true
    rm -rf "$T"
    tmux_isolate_cleanup
}
trap cleanup EXIT

git -C "$PROJ" init -q
# Fake agy CLI so the restarted coordinator launches cleanly without network/auth.
cat > "$T/bin/agy" <<'EOF'
#!/usr/bin/env bash
printf 'FAKE_AGY_STARTED pid=%s\n' "$$"
sleep 300
EOF
chmod +x "$T/bin/agy"
export PATH="$T/bin:$PATH"

# Seed a live session with:
#   - coordinator window running a long-lived process (not shell)
#   - util window with pane 0 = fake coordinator-watch.sh, pane 1 = bash
#   - iss-42 worker window that must survive --restart untouched
tmux -L "$SOCK" new-session -d -s "$SESS" -n coordinator -c "$PROJ" "sleep 300"
tmux -L "$SOCK" new-window -d -t "$SESS" -n util -c "$PROJ" "bash"
tmux -L "$SOCK" split-window -d -v -b -t "$SESS:util" -c "$PROJ" "exec bash -c 'sleep 300' /opt/old/scripts/coordinator-watch.sh $PROJ"
tmux -L "$SOCK" new-window -d -t "$SESS" -n iss-42 -c "$PROJ" "sleep 300"
sleep 0.3

OLD_COORD_PANE="$(tmux -L "$SOCK" list-panes -t "$SESS:coordinator" -F '#{pane_id}' | head -n1)"
OLD_WATCH_PANE="$(tmux -L "$SOCK" list-panes -t "$SESS:util" -F '#{pane_id} #{pane_start_command}' | awk '/coordinator-watch\.sh/ {print $1; exit}')"
UTIL_BASH_PANE="$(tmux -L "$SOCK" list-panes -t "$SESS:util" -F '#{pane_id} #{pane_start_command}' | awk '!/coordinator-watch\.sh/ {print $1; exit}')"
WORKER_PANE="$(tmux -L "$SOCK" list-panes -t "$SESS:iss-42" -F '#{pane_id}' | head -n1)"

[ -n "$OLD_COORD_PANE" ] || red "missing initial coordinator pane"
[ -n "$OLD_WATCH_PANE" ] || red "missing initial watcher pane"
[ -n "$UTIL_BASH_PANE" ] || red "missing util bash pane"
[ -n "$WORKER_PANE" ]    || red "missing iss-42 worker pane"

# 1. Calling --restart from inside the coordinator window must refuse (exit 2)
#    and leave everything intact.
set +e
(
    cd "$PROJ"
    TMUX="/tmp/tmux-test/$SOCK,1234,0" TMUX_PANE="$OLD_COORD_PANE" \
        COORDINATOR_CMD=agy COORDINATOR_HEADLESS=0 WATCH=0 NON_INTERACTIVE=1 \
        "$ROOT/llm-start.sh" --restart
) >"$T/self.log" 2>&1
rc=$?
set -e
[ "$rc" -eq 2 ] || red "expected exit 2 from inside coordinator window, got $rc ($(cat "$T/self.log"))"
grep -q "cannot run from inside the coordinator window" "$T/self.log" || red "missing self-kill guard message"
[ "$(tmux -L "$SOCK" list-panes -t "$SESS:coordinator" -F '#{pane_id}' | head -n1)" = "$OLD_COORD_PANE" ] \
    || red "coordinator pane changed despite refusal"
green "refuses --restart from inside coordinator window (exit 2)"

# 2. Calling --restart from the util bash pane kills old coordinator + old watcher,
#    preserves util bash + iss-42 worker, and creates a new coordinator window.
(
    cd "$PROJ"
    TMUX="/tmp/tmux-test/$SOCK,1234,0" TMUX_PANE="$UTIL_BASH_PANE" \
        COORDINATOR_CMD=agy COORDINATOR_HEADLESS=0 WATCH=0 NON_INTERACTIVE=1 \
        "$ROOT/llm-start.sh" --restart
) >"$T/restart.log" 2>&1
sleep 0.5

NEW_COORD_PANE="$(tmux -L "$SOCK" list-panes -t "$SESS:coordinator" -F '#{pane_id}' | head -n1)"
[ -n "$NEW_COORD_PANE" ] && [ "$NEW_COORD_PANE" != "$OLD_COORD_PANE" ] \
    || red "coordinator pane was not replaced (old=$OLD_COORD_PANE new=$NEW_COORD_PANE)"
green "replaced coordinator window ($OLD_COORD_PANE -> $NEW_COORD_PANE)"

tmux -L "$SOCK" list-panes -t "$SESS:util" -F '#{pane_id}' | grep -Fx -- "$OLD_WATCH_PANE" >/dev/null \
    && red "old watcher pane $OLD_WATCH_PANE survived --restart"
tmux -L "$SOCK" list-panes -t "$SESS:util" -F '#{pane_id}' | grep -Fx -- "$UTIL_BASH_PANE" >/dev/null \
    || red "util bash pane $UTIL_BASH_PANE was killed by --restart"
green "stopped old watcher pane while keeping util bash pane ($UTIL_BASH_PANE)"

[ "$(tmux -L "$SOCK" list-panes -t "$SESS:iss-42" -F '#{pane_id}' | head -n1)" = "$WORKER_PANE" ] \
    || red "worker window iss-42 was disturbed by --restart"
green "worker window iss-42 survived untouched ($WORKER_PANE)"

echo "PASS: llm-start.sh --restart"
