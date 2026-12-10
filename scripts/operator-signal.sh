#!/usr/bin/env bash
#
# operator-signal.sh — one quiet line to the operator, outside the chat (issue #1083).
#
# Why: in COORD_MODE=split the watcher wakes only the non-interactive work run,
# so the operator learned about a new Needs-you item or a finished job only when
# they next typed. Waking the chat again is what split mode exists to avoid
# (#1051). This script shows ONE line in tmux instead and never touches a pane:
#   - the session option @swarm_signal (render it with #{@swarm_signal} in
#     status-right; gh-status-bar.sh's default format already does), cleared when
#     the operator sends their next message (coord-hook.sh UserPromptSubmit);
#   - tmux display-message on each attached client of the swarm session;
#   - optionally COORD_SIGNAL_NOTIFY_CMD "<line>" (e.g. notify-send) for a
#     desktop notification.
#
# Usage:
#   operator-signal.sh <project-dir>                 after a work run: diff .swarm/needs-you.md
#                                                    against .swarm/needs-you.signaled and
#                                                    signal "needs you: N new, newest: <label> <title>"
#                                                    (silent when nothing new; records the snapshot)
#   operator-signal.sh <project-dir> --else "LINE"   like the first form, but when nothing is new signal
#                                                    LINE instead of staying silent (the end of a work run:
#                                                    "needs you: N new" wins over "coordinator done", #1181)
#   operator-signal.sh <project-dir> --quiet --text "LINE"   status-bar option only: no popup, no notify cmd, and
#                                                    an unread "needs you" line is kept, not overwritten (#1181)
#   operator-signal.sh <project-dir> --text "LINE"   signal LINE as given (a util-pane job:
#                                                    ./reload.sh; operator-signal.sh . --text "reload done, exit $?")
#
# Merge-ready PRs reach the operator as Needs-you items (explicit merges are the
# conversation session's, ADR 0006), so the diff above covers them too.
#
# Env: COORD_SIGNAL=0 turns every signal off (default 1); SESSION_NAME overrides
# the tmux session (default llm-<project basename>, as the watcher). Always exits 0:
# a missing tmux or session is no reason to fail the caller.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="${1:?usage: operator-signal.sh <project-dir> [--text LINE]}"
shift
TEXT=""
ELSE_TEXT=""
QUIET=0
while [ $# -gt 0 ]; do
    case "$1" in
        --text) TEXT="${2:-}"; shift 2 || shift ;;
        --quiet) QUIET=1; shift ;;
        --else) ELSE_TEXT="${2:-}"; shift 2 || shift ;;
        *) echo "operator-signal.sh: unknown argument: $1" >&2; exit 0 ;;
    esac
done
PROJECT_DIR="$(cd "$PROJECT_DIR" 2>/dev/null && pwd)" || exit 0

# shellcheck source=_load-env.sh
. "$SCRIPT_DIR/_load-env.sh" "$PROJECT_DIR"
# shellcheck source=_coord-name.sh
. "$SCRIPT_DIR/_coord-name.sh"
# shellcheck source=_coord-split.sh
. "$SCRIPT_DIR/_coord-split.sh"

[ "${COORD_SIGNAL:-1}" = "0" ] && exit 0

SWARM="$PROJECT_DIR/.swarm"
EVENTS_LOG="${EVENTS_LOG:-$SWARM/events.log}"
log_event() {
    local cat="$1"; shift
    printf '%s  %-15s %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$cat" "$*" >> "$EVENTS_LOG" 2>/dev/null || true
}

if [ -z "$TEXT" ]; then
    cur="$SWARM/needs-you.md" snap="$SWARM/needs-you.signaled"
    if [ ! -f "$cur" ] || { [ -f "$snap" ] && cmp -s "$cur" "$snap"; }; then
        [ -n "$ELSE_TEXT" ] || exit 0
        TEXT="$ELSE_TEXT" QUIET=1
    fi
fi
if [ -z "$TEXT" ]; then
    : > "$SWARM/.operator-signal.empty" 2>/dev/null || true
    prev="$snap"; [ -f "$prev" ] || prev="$SWARM/.operator-signal.empty"
    new_bodies="$(coord_needs_you_bodies "$cur" | grep -vxFf <(coord_needs_you_bodies "$prev") || true)"
    cp -f "$cur" "$snap" 2>/dev/null || true
    rm -f "$SWARM/.operator-signal.empty"
    if [ -z "$new_bodies" ]; then           # items only resolved or relabelled: nothing for the operator to act on
        [ -n "$ELSE_TEXT" ] || exit 0
        TEXT="$ELSE_TEXT" QUIET=1
    fi
fi
if [ -z "$TEXT" ]; then
    n="$(printf '%s\n' "$new_bodies" | grep -c .)"
    # Newest = the last new item in the file; keep its label for the message.
    newest="$(coord_needs_you_items "$cur" | grep -F -- "$(printf '%s\n' "$new_bodies" | tail -n 1)" | tail -n 1 |
        sed -E 's/^[[:space:]]*-[[:space:]]+\*\*([^*]+)\*\*[[:space:]]*/\1 /; s/\*\*//g')"
    TEXT="needs you: $n new, newest: $newest"
fi

# One line, bounded, no control characters.
TEXT="$(printf '%s' "$TEXT" | tr '\r\n\t' '   ' | tr -d '\000-\010\013\014\016-\037' | cut -c1-120)"
[ -n "$TEXT" ] || exit 0
SAFE="${TEXT//#/##}"                         # tmux would read "#[" / "#(" in the text as format

if command -v tmux >/dev/null 2>&1; then
    SESSION="$(coord_tmux_session_name "$PROJECT_DIR")"
    if tmux has-session -t "$SESSION" 2>/dev/null; then
        if [ "$QUIET" = 1 ]; then
            # Busy/done lines never replace a needs-you alert the operator has not seen yet.
            case "$(tmux show-option -t "$SESSION" -qv @swarm_signal 2>/dev/null)" in "needs you"*) exit 0 ;; esac
        fi
        tmux set-option -t "$SESSION" @swarm_signal "$SAFE" 2>/dev/null || true
        [ "$QUIET" = 1 ] || \
        # -c names the client explicitly: a bare display-message from a process with
        # no client of its own has no defined target. It paints the status line only.
        [ "$QUIET" = 1 ] || while IFS= read -r client; do
            [ -n "$client" ] && tmux display-message -c "$client" -d 8000 "$SAFE" 2>/dev/null || true
        done < <(tmux list-clients -t "$SESSION" -F '#{client_name}' 2>/dev/null)
    fi
fi
if [ "$QUIET" != 1 ] && [ -n "${COORD_SIGNAL_NOTIFY_CMD:-}" ]; then
    bash -c "$COORD_SIGNAL_NOTIFY_CMD" operator-signal "$TEXT" >/dev/null 2>&1 || true
fi
log_event operator.signal "text=$(printf '%s' "$TEXT" | cut -c1-100)"
exit 0
