#!/usr/bin/env bash
#
# test-run-long.sh — issue #1146: run-long.sh opens a long-<name> tmux window,
# logs output ending in EXIT=<code>, refuses a name clash and a full window
# cap; kill-finished-workers.sh --long reaps only finished windows.
# (The issue asked for bats; the repo has no bats, so this follows tests/test-*.sh.)
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"

green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN="$HERE/../scripts/run-long.sh"
KILL="$HERE/../scripts/kill-finished-workers.sh"
command -v tmux >/dev/null 2>&1 || red "tmux not found"

. "$HERE/lib/tmux-isolate.sh"
PROJ="$(mktemp -d -t run-long-proj-XXXXXX)"
trap 'tmux kill-server 2>/dev/null || true; rm -rf "$PROJ"; tmux_isolate_cleanup' EXIT
cd "$PROJ"
mkdir -p .swarm
export SESSION_NAME=llm-testproj
tmux new-session -d -s "$SESSION_NAME" -n main

wait_exit() { # wait up to 15s for the log to end in EXIT=
    local i; for i in $(seq 1 150); do
        [ -f "$1" ] && [[ "$(tail -n 1 "$1")" == EXIT=* ]] && return 0; sleep 0.1; done; return 1
}
windows() { tmux list-windows -t "$SESSION_NAME" -F '#W' | grep '^long-' | sort | tr '\n' ' '; }

echo "=== start, name clash, EXIT line ==="
out="$("$RUN" demo -- 'sleep 2; echo hi')" || red "start failed"
grep -q '^window: long-demo' <<<"$out" && green "prints window name" || red "no window line: $out"
check "window exists" "long-demo " "$(windows)"
rc=0; "$RUN" demo -- true >/dev/null 2>&1 || rc=$?
check "same name while running exits 2" "2" "$rc"
LOG="$PROJ/.swarm/long/demo.log"
wait_exit "$LOG" || red "log never got EXIT="
check "log ends EXIT=0" "EXIT=0" "$(tail -n 1 "$LOG")"
grep -q '^FINISHED ' "$LOG" && green "finish timestamp present" || red "no FINISHED line"

echo "=== nonzero exit, argv quoting, --cwd ==="
"$RUN" bad --cwd / -- bash -c 'pwd; echo "a b"; exit 7' >/dev/null || red "start bad"
wait_exit "$PROJ/.swarm/long/bad.log" || red "bad never finished"
check "exit code recorded" "EXIT=7" "$(tail -n 1 "$PROJ/.swarm/long/bad.log")"
grep -qx '/' "$PROJ/.swarm/long/bad.log" && grep -qx 'a b' "$PROJ/.swarm/long/bad.log" \
    && green "cwd and argv quoting honored" || red "cwd/argv wrong"

echo "=== reap: only finished windows ==="
"$RUN" still -- sleep 60 >/dev/null || red "start still"
check "dry-run closes nothing" "0" "$("$KILL" --long --dry-run >/dev/null; windows | wc -w | awk '{print $1-3}')"
"$KILL" --long >/dev/null
check "finished reaped, running kept" "long-still " "$(windows)"

echo "=== output without trailing newline still reaps ==="
"$RUN" nonl -- printf done >/dev/null || red "start nonl"
wait_exit "$PROJ/.swarm/long/nonl.log" || red "nonl never got EXIT= on its own line"
check "FINISHED on its own line" "FINISHED" "$(tail -n 2 "$PROJ/.swarm/long/nonl.log" | head -n 1 | cut -d' ' -f1)"
"$KILL" --long >/dev/null
check "no-newline job reaped" "long-still " "$(windows)"

echo "=== cap ==="
rc=0; MAX_TMUX_WINDOWS=1 "$RUN" capped -- true >/dev/null 2>&1 || rc=$?
check "full MAX_TMUX_WINDOWS exits 3" "3" "$rc"
echo "all ok"
