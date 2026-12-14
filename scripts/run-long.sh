#!/usr/bin/env bash
#
# run-long.sh — run a job that may outlast the Bash tool's 10-minute cap in
# its own detached tmux window, logged to a file that ends with `EXIT=<code>`.
#
# The coordinator's foreground Bash calls die at 10 minutes (snapshots, full
# loads, dumps). Raising the cap would block the coordinator's doorbell and
# operator turns, so long jobs go here instead: start, end the turn, and read
# the log on the next wake.
#
# USAGE
#     run-long.sh <name> [--cwd DIR] [--log FILE] [--session NAME] -- <command...>
#
#   One command argument is run as a shell string ("make a && make b");
#   several are quoted as argv. The command runs under `bash -lc` in DIR
#   (default: the current directory), output is tee'd to FILE (default
#   .swarm/long/<name>.log, truncated at start), and the log's last two lines
#   are `FINISHED <utc timestamp>` then `EXIT=<code>`. The pane then stays
#   open (an interactive shell) so the scrollback can be read; reap it with
#   `kill-finished-workers.sh --long`.
#
#   Pass secrets via the caller's own environment mechanism, never on the
#   command line (the window name, the log header and `ps` show the command).
#
# EXIT
#     0  window started        1  bad args        2  long-<name> already exists
#     3  MAX_TMUX_WINDOWS full 4  tmux session missing / tmux failed
set -euo pipefail

usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; }

NAME="" CWD="$PWD" LOG="" SESSION_NAME="${SESSION_NAME:-}"
PROJECT_DIR="$PWD"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --cwd)     [ -n "${2:-}" ] || { echo "ERROR: --cwd needs a value" >&2; exit 1; }; CWD="$2"; shift 2 ;;
        --log)     [ -n "${2:-}" ] || { echo "ERROR: --log needs a value" >&2; exit 1; }; LOG="$2"; shift 2 ;;
        --session) [ -n "${2:-}" ] || { echo "ERROR: --session needs a value" >&2; exit 1; }; SESSION_NAME="$2"; shift 2 ;;
        --)        shift; break ;;
        -*)        echo "ERROR: unknown flag: $1 (try --help)" >&2; exit 1 ;;
        *)         if [ -z "$NAME" ]; then NAME="$1"; shift
                   else echo "ERROR: unexpected arg '$1' (put the command after --)" >&2; exit 1; fi ;;
    esac
done

[ -n "$NAME" ] || { echo "ERROR: missing <name> (try --help)" >&2; exit 1; }
[[ "$NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || { echo "ERROR: name must match [A-Za-z0-9][A-Za-z0-9_-]* (got: $NAME; no dots, tmux reads them as pane separators)" >&2; exit 1; }
[ $# -gt 0 ] || { echo "ERROR: missing command after --" >&2; exit 1; }
[ -d "$CWD" ] || { echo "ERROR: --cwd is not a directory: $CWD" >&2; exit 1; }
CWD="$(cd "$CWD" && pwd)"

# Loads <project>/.swarm/.env (MAX_TMUX_WINDOWS etc.).
# shellcheck source=_load-env.sh
. "$SCRIPT_DIR/_load-env.sh" "$PROJECT_DIR" >/dev/null 2>&1 || true
SESSION_NAME="${SESSION_NAME:-llm-$(basename "$PROJECT_DIR")}"
MAX_TMUX_WINDOWS="${MAX_TMUX_WINDOWS:-10}"
WINDOW="long-$NAME"

if ! tmux has-session -t "$SESSION_NAME" 2>/dev/null; then
    echo "ERROR: tmux session '$SESSION_NAME' does not exist" >&2; exit 4
fi

windows="$(tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null || true)"
if grep -Fxq "$WINDOW" <<<"$windows"; then
    echo "ERROR: window $WINDOW already exists in session $SESSION_NAME (still running, or finished and not reaped)." >&2
    echo "       Read it: tail -n 5 ${LOG:-$PROJECT_DIR/.swarm/long/$NAME.log}   Reap: kill-finished-workers.sh --long" >&2
    exit 2
fi
total="$(printf '%s\n' "$windows" | grep -c . || true)"
if [ "$total" -ge "$MAX_TMUX_WINDOWS" ]; then
    echo "ERROR: MAX_TMUX_WINDOWS cap reached (total=$total, max=$MAX_TMUX_WINDOWS)" >&2
    echo "       Reap finished jobs with kill-finished-workers.sh --long, or raise MAX_TMUX_WINDOWS in <project>/.swarm/.env." >&2
    echo "cap.refused reason=max_tmux_windows" >&2
    exit 3
fi

LONG_DIR="$PROJECT_DIR/.swarm/long"
mkdir -p "$LONG_DIR"
[ -n "$LOG" ] || LOG="$LONG_DIR/$NAME.log"
case "$LOG" in /*) ;; *) LOG="$PWD/$LOG" ;; esac
mkdir -p "$(dirname "$LOG")"

# One argument = a shell string; several = argv, quoted so they survive bash -lc.
if [ $# -eq 1 ]; then CMD="$1"; else CMD="$(printf '%q ' "$@")"; fi

# The wrapper is a file (not a tmux command string) so no quoting layer can
# mangle the command. It is deliberately not executable-by-others state: it
# only holds what the caller already put on the command line.
RUNNER="$LONG_DIR/$NAME.run.sh"
{
    echo '#!/usr/bin/env bash'
    printf 'cd %q || exit 1\n' "$CWD"
    printf 'LOG=%q\nCMD=%q\n' "$LOG" "$CMD"
    cat <<'WRAP'
: > "$LOG"
{ echo "START $(date -u +%Y-%m-%dT%H:%M:%SZ) cwd=$PWD"; echo "CMD $CMD"; } >> "$LOG"
set +e
bash -lc "$CMD" 2>&1 | tee -a "$LOG"
ec=${PIPESTATUS[0]}
# Output without a trailing newline would swallow FINISHED/EXIT= onto its last line.
[ -z "$(tail -c 1 "$LOG")" ] || echo >> "$LOG"
echo "FINISHED $(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$LOG"
echo "EXIT=$ec" >> "$LOG"
echo "--- finished, exit $ec (log: $LOG). Close this window or run kill-finished-workers.sh --long ---"
exec bash
WRAP
} > "$RUNNER"

tmux new-window -d -t "$SESSION_NAME:" -n "$WINDOW" -c "$CWD" "bash $(printf '%q' "$RUNNER")" \
    || { echo "ERROR: tmux new-window failed" >&2; exit 4; }
# kill-finished-workers.sh --long reads the log path back from the window.
tmux set-option -w -t "$SESSION_NAME:=$WINDOW" @long_log "$LOG" 2>/dev/null || true

printf '%s  %-15s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" long.start "window=$WINDOW log=$LOG" >> "$PROJECT_DIR/.swarm/events.log" 2>/dev/null || true

echo "window: $WINDOW (session $SESSION_NAME)"
echo "log:    $LOG"
echo "check:  tail -n 3 '$LOG'   # done when the last line is EXIT=<code>"
