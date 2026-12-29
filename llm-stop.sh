#!/usr/bin/env bash
# llm-stop.sh — Cleanly stop (or sleep) a swarm session without triggering
# sibling watcher_dead alerts.
#
# Stopping a swarm with a bare `tmux kill-session` sends SIGHUP to
# coordinator-watch.sh, which skips writing .swarm/watcher-stopped and causes
# sibling swarms (watcher-check.sh --siblings, issue #756) to report it as a
# crashed watcher. This script sends SIGTERM to the watcher first, waits for
# its trap to exit and record .swarm/watcher-stopped, checks for live iss-*
# worker windows, and only then tears down the per-project tmux session
# (`-L swarm-<project>`).
#
# Usage:
#   llm-stop.sh [options] [project-dir]
#   llm-stop.sh [options] -C <dir>     (or --project <dir> / --project=<dir>)
#
# The target defaults to $PWD. Give it positionally OR with -C/--project, not
# both (exit 2). It must exist and contain .swarm/ or have a live tmux session
# llm-<basename> on socket swarm-<basename>; otherwise exit 2 ("not a swarm
# directory") before any signal or tmux call.
#
# Options:
#   --session        Stop watcher cleanly, then kill the tmux session (default)
#   --watcher-only   Stop only coordinator-watch.sh (0 GitHub API calls; keeps
#                    tmux session, coordinator, and worker windows alive)
#   --force          Allow stopping a session with live iss-* worker windows,
#                    and fall back to SIGKILL if the watcher ignores SIGTERM
#   --dry-run        Print what would be stopped without signalling anything
#   -C, --project D  Target project directory (same as positional [project-dir])
#   -h, --help       Show this help and exit
#
# Environment overrides:
#   SESSION_NAME          Override tmux session name (default: llm-<basename>)
#   SWARM_SOCKET          Override tmux socket name  (default: swarm-<basename>)
#   LLM_STOP_WAIT_SECS    Seconds to wait for SIGTERM exit (default: 5)
#
# Exit codes:
#   0  Stopped cleanly (or already stopped)
#   2  Usage / invalid arguments / not a swarm directory
#   3  Refused: live iss-* worker windows exist in --session mode (pass --force or --watcher-only)
#   4  Watcher did not exit within LLM_STOP_WAIT_SECS (pass --force to SIGKILL)

set -euo pipefail

usage() {
    sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

MODE="session"
FORCE=0
DRY_RUN=0
PROJECT_ARG=""
FLAG_DIR=""

while [ $# -gt 0 ]; do
    case "$1" in
        --session)      MODE="session" ;;
        --watcher-only) MODE="watcher-only" ;;
        --force)        FORCE=1 ;;
        --dry-run)      DRY_RUN=1 ;;
        -h|--help)      usage; exit 0 ;;
        -C|--project)
            if [ -z "${2:-}" ] || [[ "${2:-}" == -* ]]; then echo "llm-stop.sh: $1 requires a directory" >&2; exit 2; fi
            if [ -n "$FLAG_DIR" ]; then echo "llm-stop.sh: project directory given more than once" >&2; exit 2; fi
            FLAG_DIR="$2"; shift ;;
        --project=*)
            if [ -n "$FLAG_DIR" ]; then echo "llm-stop.sh: project directory given more than once" >&2; exit 2; fi
            FLAG_DIR="${1#*=}"
            if [ -z "$FLAG_DIR" ]; then echo "llm-stop.sh: --project requires a directory" >&2; exit 2; fi ;;
        -*)
            echo "llm-stop.sh: unknown option: $1 (try --help)" >&2
            exit 2
            ;;
        *)
            if [ -n "$PROJECT_ARG" ]; then
                echo "llm-stop.sh: unexpected extra argument: $1" >&2
                exit 2
            fi
            PROJECT_ARG="$1"
            ;;
    esac
    shift
done

if [ -n "$FLAG_DIR" ] && [ -n "$PROJECT_ARG" ]; then
    echo "llm-stop.sh: give the project directory positionally or with -C/--project, not both" >&2
    exit 2
fi
PROJECT_ARG="${FLAG_DIR:-${PROJECT_ARG:-$PWD}}"
if [ ! -d "$PROJECT_ARG" ]; then
    echo "llm-stop.sh: directory not found: $PROJECT_ARG" >&2
    exit 2
fi
PROJECT_DIR="$(cd "$PROJECT_ARG" && pwd -P)"
BASENAME="$(basename "$PROJECT_DIR")"
SWARM_DIR="$PROJECT_DIR/.swarm"
STATE_FILE="$SWARM_DIR/coordinator-watch.state"
STOPPED_MARKER="$SWARM_DIR/watcher-stopped"

SESSION_NAME="${SESSION_NAME:-llm-$BASENAME}"
SWARM_SOCKET="${SWARM_SOCKET:-swarm-$BASENAME}"
WAIT_SECS="${LLM_STOP_WAIT_SECS:-5}"

if ! [[ "$WAIT_SECS" =~ ^[0-9]+$ ]] || [ "$WAIT_SECS" -lt 1 ]; then
    echo "llm-stop.sh: LLM_STOP_WAIT_SECS must be a positive integer (got '$WAIT_SECS')" >&2
    exit 2
fi

# Route tmux calls explicitly to this project's swarm socket (matching
# llm-start.sh), clearing $TMUX so calling from inside another swarm pane
# targets the right server.
tmux_swarm() {
    env -u TMUX tmux -L "$SWARM_SOCKET" "$@"
}

# Validate the target before any signal, marker write or kill (issue #1214):
# it must hold .swarm/ or have a live swarm tmux session, so a wrong directory
# fails loudly instead of reporting "already stopped".
if [ ! -d "$SWARM_DIR" ]; then
    if ! { command -v tmux >/dev/null 2>&1 && tmux_swarm has-session -t "$SESSION_NAME" 2>/dev/null; }; then
        echo "llm-stop.sh: not a swarm directory: $PROJECT_DIR (no .swarm/ and no live tmux session $SESSION_NAME on socket $SWARM_SOCKET)" >&2
        exit 2
    fi
fi

mtime_epoch() {
    stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0
}

# Verify a PID is alive and belongs to coordinator-watch.sh (guards against
# recycled PIDs, matching scripts/watcher-check.sh).
watcher_pid_alive() {
    local pid="$1" cmd
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    if [ -r "/proc/$pid/cmdline" ]; then
        cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
        case "$cmd" in
            *coordinator-watch*) return 0 ;;
            *) return 1 ;;
        esac
    fi
    return 0
}

# Inspect tmux session and live iss-* windows BEFORE signalling the watcher so
# a refusal leaves a live worker monitored.
SESSION_EXISTS=0
LIVE_WORKERS=()
if command -v tmux >/dev/null 2>&1 && tmux_swarm has-session -t "$SESSION_NAME" 2>/dev/null; then
    SESSION_EXISTS=1
    while IFS= read -r w; do
        case "$w" in
            iss-*) LIVE_WORKERS+=("$w") ;;
        esac
    done < <(tmux_swarm list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null || true)
fi

if [ "$MODE" = "session" ] && [ "${#LIVE_WORKERS[@]}" -gt 0 ] && [ "$FORCE" != "1" ]; then
    echo "llm-stop.sh: refusing to kill session $SESSION_NAME (socket $SWARM_SOCKET) — ${#LIVE_WORKERS[@]} live worker window(s): ${LIVE_WORKERS[*]}" >&2
    echo "  Reap finished workers first (scripts/kill-finished-workers.sh --pr-finalized --with-worktree --yes)," >&2
    echo "  use --watcher-only to pause GitHub polling without closing workers, or pass --force." >&2
    if [ "$DRY_RUN" = "1" ]; then
        echo "[dry-run] would exit 3 (blocked by live worker windows)"
    fi
    exit 3
fi

# Read watcher PID from state file if present.
WATCHER_PID=""
WATCHER_RUNNING=0
if [ -r "$STATE_FILE" ]; then
    WATCHER_PID="$(grep -m1 '^pid=' "$STATE_FILE" 2>/dev/null | cut -d= -f2- || true)"
    if [ -n "$WATCHER_PID" ] && watcher_pid_alive "$WATCHER_PID"; then
        WATCHER_RUNNING=1
    fi
fi

# Dry-run summary.
if [ "$DRY_RUN" = "1" ]; then
    echo "[dry-run] project: $PROJECT_DIR (mode=$MODE, session=$SESSION_NAME, socket=$SWARM_SOCKET)"
    if [ "$WATCHER_RUNNING" = "1" ]; then
        echo "[dry-run] would send SIGTERM to coordinator-watch.sh (pid $WATCHER_PID) and wait up to ${WAIT_SECS}s for .swarm/watcher-stopped"
    else
        echo "[dry-run] watcher not running (state file: $([ -r "$STATE_FILE" ] && echo present || echo absent))"
    fi
    if [ "$MODE" = "session" ]; then
        if [ "$SESSION_EXISTS" = "1" ]; then
            echo "[dry-run] would run: tmux -L $SWARM_SOCKET kill-session -t $SESSION_NAME (live workers: ${#LIVE_WORKERS[@]})"
        else
            echo "[dry-run] tmux session $SESSION_NAME not running on socket $SWARM_SOCKET"
        fi
    else
        echo "[dry-run] --watcher-only: would keep tmux session $SESSION_NAME intact"
    fi
    exit 0
fi

# Step 1: Stop watcher cleanly with SIGTERM before touching tmux.
if [ "$WATCHER_RUNNING" = "1" ]; then
    echo "Stopping coordinator-watch.sh (pid $WATCHER_PID) for $BASENAME..."
    kill -TERM "$WATCHER_PID" 2>/dev/null || true

    # Wait in 0.2s ticks so the watcher's TERM trap writes .swarm/watcher-stopped
    # and reaps its child poll loops before tmux kill-session sends SIGHUP.
    ticks=$((WAIT_SECS * 5))
    i=0
    while [ "$i" -lt "$ticks" ] && watcher_pid_alive "$WATCHER_PID"; do
        sleep 0.2
        i=$((i + 1))
    done

    if watcher_pid_alive "$WATCHER_PID"; then
        if [ "$FORCE" = "1" ]; then
            echo "WARN: watcher pid $WATCHER_PID did not exit after ${WAIT_SECS}s; sending SIGKILL (--force)" >&2
            kill -KILL "$WATCHER_PID" 2>/dev/null || true
            sleep 0.2
        else
            echo "llm-stop.sh: watcher pid $WATCHER_PID still alive after ${WAIT_SECS}s; aborting before tmux teardown (retry with --force)" >&2
            exit 4
        fi
    fi
    echo "Watcher stopped."
else
    echo "Watcher already stopped for $BASENAME."
fi

# Ensure .swarm/watcher-stopped is newer than coordinator-watch.state whenever
# a state file exists, so sibling watcher-check.sh --siblings classifies this
# swarm as stopped-deliberately (not crashed).
if [ -r "$STATE_FILE" ]; then
    state_mt="$(mtime_epoch "$STATE_FILE")"
    stop_mt=0
    [ -e "$STOPPED_MARKER" ] && stop_mt="$(mtime_epoch "$STOPPED_MARKER")"
    if [ ! -e "$STOPPED_MARKER" ] || [ "$stop_mt" -lt "$state_mt" ]; then
        : > "$STOPPED_MARKER"
    fi
fi

# Step 2: Optionally kill the tmux session.
if [ "$MODE" = "watcher-only" ]; then
    if [ "$SESSION_EXISTS" = "1" ]; then
        echo "Kept tmux session $SESSION_NAME (socket $SWARM_SOCKET) alive (--watcher-only). Restart watcher later with llm-start.sh."
    else
        echo "No tmux session $SESSION_NAME running on socket $SWARM_SOCKET."
    fi
    exit 0
fi

if [ "$SESSION_EXISTS" = "1" ]; then
    echo "Killing tmux session $SESSION_NAME (socket $SWARM_SOCKET)..."
    tmux_swarm kill-session -t "$SESSION_NAME"
    echo "Stopped swarm $BASENAME cleanly. Resume later with llm-start.sh."
else
    echo "No tmux session $SESSION_NAME running on socket $SWARM_SOCKET (already stopped)."
fi
