#!/usr/bin/env bash
# Issue #1088: tests must not leave tmux sockets in the operator's real
# /tmp/tmux-$UID, where `sa` lists them as stale swarms.
#   1. static: every suite that starts a real tmux server sources
#      tests/lib/tmux-isolate.sh;
#   2. dynamic: the helper keeps a server out of the real dir and removes
#      its own dir, even when the shell is killed before cleanup;
#   3. runner: run-all-tests.sh leaves no socket from a real tmux suite in
#      the real dir.
# Checks 2 and 3 look only for sockets with names unique to this run, so a
# live swarm creating sockets at the same moment cannot fail the test.
set -euo pipefail
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
command -v tmux >/dev/null 2>&1 || { echo "SKIP: no tmux"; exit 0; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REAL_DIR="/tmp/tmux-$(id -u)"
unset TMUX_TMPDIR TMUX TMUX_ISOLATE_DIR TMUX_ISOLATE_OWNER

echo "=== 1. static: tmux-starting suites source the helper ==="
missing=()
for f in "$ROOT"/tests/test-*.sh; do
    [ "$(basename "$f")" = "test-tmux-isolation.sh" ] && continue
    grep -qE '(tmux|TMUX) +(-[LSf] |new-session|start-server)|REAL_TMUX" +-L|command tmux -L' "$f" || continue
    grep -q 'lib/tmux-isolate.sh' "$f" || missing+=("$(basename "$f")")
done
[ "${#missing[@]}" -eq 0 ] || red "suites start tmux without sourcing lib/tmux-isolate.sh: ${missing[*]}"
green "every tmux-starting suite sources lib/tmux-isolate.sh"

echo "=== 2. helper: server stays private, dir removed even on SIGKILL ==="
SOCK="iso-guard-$$"
# Killed before any cleanup could run: the helper's dir is orphaned, but it
# lives under $TMPDIR, never under the real tmux dir.
out="$(bash -c '
    . "'"$ROOT"'/tests/lib/tmux-isolate.sh"
    tmux -L "'"$SOCK"'" -f /dev/null new-session -d -s g "sleep 60"
    echo "$TMUX_ISOLATE_DIR"
    kill -9 $$
' 2>/dev/null || true)"
[ -n "$out" ] || red "helper subshell printed no TMUX_ISOLATE_DIR"
[ ! -e "$REAL_DIR/$SOCK" ] || { tmux -L "$SOCK" kill-server 2>/dev/null || true; red "socket $SOCK leaked into $REAL_DIR"; }
ls "$out"/tmux-*/"$SOCK" >/dev/null 2>&1 || red "socket not in private dir $out"
tmux -S "$(ls "$out"/tmux-*/"$SOCK")" kill-server 2>/dev/null || true
rm -rf "$out"
green "SIGKILLed shell leaves nothing in $REAL_DIR"

bash -c '
    . "'"$ROOT"'/tests/lib/tmux-isolate.sh"
    tmux -L "'"$SOCK"'-2" -f /dev/null new-session -d -s g "sleep 60"
    d="$TMUX_ISOLATE_DIR"
    tmux_isolate_cleanup
    [ ! -e "$d" ]
' || red "tmux_isolate_cleanup left its directory behind"
green "tmux_isolate_cleanup kills the server and removes the directory"

echo "=== 2b. helper: operator ~/.tmux.conf is ignored (issue #1296) ==="
cfg_home="$(mktemp -d -t tmux-cfg-XXXXXX)"
printf 'set -g base-index 1\nsetw -g pane-base-index 1\n' >"$cfg_home/.tmux.conf"
first="$(HOME="$cfg_home" XDG_CONFIG_HOME="$cfg_home" bash -c '
    . "'"$ROOT"'/tests/lib/tmux-isolate.sh"
    tmux -L cfg-guard new-session -d -s g "sleep 60"
    tmux -L cfg-guard list-panes -t g:0 -F "#{pane_index}" 2>&1
    tmux_isolate_cleanup
' || true)"
rm -rf "$cfg_home"
[ "$first" = "0" ] || red "pane index under a pane-base-index 1 config was '$first', want 0"
green "bare tmux in a test ignores the operator's tmux.conf"

echo "=== 3. runner: real tmux suite leaves nothing in the real dir ==="
before="$(ls "$REAL_DIR" 2>/dev/null | grep -E '^test-chk-windows-' | sort || true)"
"$ROOT/scripts/run-all-tests.sh" --only test-close-chk-windows.sh >/dev/null 2>&1 || red "test-close-chk-windows.sh failed under the runner"
after="$(ls "$REAL_DIR" 2>/dev/null | grep -E '^test-chk-windows-' | sort || true)"
[ "$before" = "$after" ] || red "runner leaked sockets into $REAL_DIR: $(diff <(echo "$before") <(echo "$after") | tr '\n' ' ')"
green "runner-run suite added no sockets to $REAL_DIR"
