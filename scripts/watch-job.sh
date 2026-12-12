#!/usr/bin/env bash
#
# watch-job.sh — run a job in THIS pane and make sure someone hears how it ended (issue #1189).
#
# Why: in split mode the conversation session cannot wake itself, so "I'll tell
# you if it worked" after starting a util-pane job was a promise nothing kept.
# This wrapper does the wiring by hand-wired parts that already exist:
#   1. .swarm/jobs/<id>.json   label, command, exit code, start/end, log path,
#                              last 20 lines. coord-hook.sh shows every new one on
#                              the operator's next message ("Jobs finished since
#                              your last message: ...").
#   2. operator-signal.sh --text "<label> finished, exit N"   one quiet tmux line.
#   3. a coord-inbox note (kind job) so a work run can act on it, e.g. put a
#      follow-up on Needs-you. Exit 0 is batched, anything else is urgent.
# Nothing is ever typed into the conversation pane (#1051, ADR 0006).
#
# Usage:
#   watch-job.sh <project-dir> --label "<what>" -- <command...>
#   watch-job.sh <project-dir> --label "<what>" --until '<check>' [--every 5m] [--timeout 2h]
#
#   One command argument runs as a shell string ("make a && make b"); several
#   are quoted as argv. The command runs under `bash -lc` in the current
#   directory, output goes to the pane and to .swarm/jobs/<id>.log, whose last
#   two lines are `FINISHED <utc ts>` and `EXIT=<code>` (the same log shape as
#   run-long.sh, #1146). The exit code of watch-job.sh is the job's.
#
#   --until '<check>' (no command): the watcher itself, not the chat, runs
#   <check> every --every (default 5m) until it exits 0 ("condition met", exit 0)
#   or --timeout (default 2h) passes ("timed out", exit 124). For state the
#   harness cannot see, e.g. "PR 3742 rebased and CI green".
#
# Pass secrets through the environment, never on the command line: the command
# is recorded in the job file.
#
# Env: COORD_SIGNAL=0 silences the tmux line (operator-signal.sh); the job file
# and inbox note are always written.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
usage() { sed -n '2,/^set -uo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "watch-job.sh: $*" >&2; exit 2; }

# secs <5m|2h|90s|90> -> seconds, empty on a bad value.
secs() {
    [[ "$1" =~ ^([0-9]+)([smh]?)$ ]] || return 1
    case "${BASH_REMATCH[2]}" in h) echo $((BASH_REMATCH[1] * 3600)) ;; m) echo $((BASH_REMATCH[1] * 60)) ;; *) echo "${BASH_REMATCH[1]}" ;; esac
}

PROJECT="" LABEL="" UNTIL="" EVERY="5m" TIMEOUT="2h"
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --label)   [ -n "${2:-}" ] || die "--label needs a value"; LABEL="$2"; shift 2 ;;
        --until)   [ -n "${2:-}" ] || die "--until needs a value"; UNTIL="$2"; shift 2 ;;
        --every)   [ -n "${2:-}" ] || die "--every needs a value"; EVERY="$2"; shift 2 ;;
        --timeout) [ -n "${2:-}" ] || die "--timeout needs a value"; TIMEOUT="$2"; shift 2 ;;
        --)        shift; break ;;
        -*)        die "unknown flag: $1 (try --help)" ;;
        *)         [ -z "$PROJECT" ] || die "unexpected arg '$1' (put the command after --)"; PROJECT="$1"; shift ;;
    esac
done
[ -n "$PROJECT" ] || die "missing <project-dir> (try --help)"
PROJECT="$(cd "$PROJECT" 2>/dev/null && pwd)" || die "not a directory: $PROJECT"
[ -d "$PROJECT/.swarm" ] || die "no .swarm/ in $PROJECT"
[ -n "$LABEL" ] || die "missing --label \"<what>\""
if [ -n "$UNTIL" ]; then
    [ $# -eq 0 ] || die "--until takes no command after --"
    EVERY_S="$(secs "$EVERY")" && [ "$EVERY_S" -gt 0 ] || die "bad --every: $EVERY (use 90s, 5m, 2h)"
    TIMEOUT_S="$(secs "$TIMEOUT")" || die "bad --timeout: $TIMEOUT (use 90s, 5m, 2h)"
    CMD_DESC="until: $UNTIL (every $EVERY, timeout $TIMEOUT)"
else
    [ $# -gt 0 ] || die "missing command after -- (or give --until)"
    if [ $# -eq 1 ]; then CMD="$1"; else CMD="$(printf '%q ' "$@")"; fi
    CMD_DESC="$CMD"
fi

JOBS="$PROJECT/.swarm/jobs"
mkdir -p "$JOBS" || die "cannot create $JOBS"
START_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
SLUG="$(printf '%s' "$LABEL" | tr -c 'A-Za-z0-9' '-' | sed -E 's/-+/-/g; s/^-|-$//g' | cut -c1-30)"
ID="$(date -u +%Y%m%dT%H%M%SZ)-${SLUG:-job}-$$"
LOG="$JOBS/$ID.log"
{ echo "START $START_ISO cwd=$PWD"; echo "CMD $CMD_DESC"; } > "$LOG"

# Ctrl-C, a closing pane or a TERM must still be reported. Plain-command mode: the job's
# child dies with the signal (exit 130/129/143) and this script carries on to record it.
# --until mode: the trap only records WHICH signal arrived; the poll loop checks it after
# every check and every sleep and stops with that signal's exit code (130 INT, 129 HUP,
# 143 TERM), so a signal ends the wait instead of being swallowed.
GOT_SIG=""
trap 'GOT_SIG=INT' INT
trap 'GOT_SIG=HUP' HUP
trap 'GOT_SIG=TERM' TERM
sig_exit() { case "$GOT_SIG" in INT) echo 130 ;; HUP) echo 129 ;; TERM) echo 143 ;; esac; }
if [ -n "$UNTIL" ]; then
    deadline=$(( $(date +%s) + TIMEOUT_S ))
    while :; do
        if [ -z "$GOT_SIG" ] && bash -lc "$UNTIL" >> "$LOG" 2>&1 && [ -z "$GOT_SIG" ]; then
            echo "condition met: $UNTIL" | tee -a "$LOG"; ec=0; break
        fi
        if [ -n "$GOT_SIG" ]; then
            echo "interrupted by SIG$GOT_SIG: $UNTIL" | tee -a "$LOG"; ec="$(sig_exit)"; break
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "timed out after $TIMEOUT: $UNTIL" | tee -a "$LOG"; ec=124; break
        fi
        # sleep in the background and wait on it: bash runs a trap immediately during
        # `wait`, but only after a foreground `sleep` ends.
        sleep "$EVERY_S" & spid=$!
        wait "$spid" 2>/dev/null || true
        kill "$spid" 2>/dev/null || true
    done
else
    bash -lc "$CMD" 2>&1 | tee -a "$LOG"
    ec=${PIPESTATUS[0]}
fi
[ -z "$(tail -c 1 "$LOG")" ] || echo >> "$LOG"     # no trailing newline would swallow the markers
END_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
{ echo "FINISHED $END_ISO"; echo "EXIT=$ec"; } >> "$LOG"

# 1. job file (atomic, so the hook never reads half a file)
TMP="$(mktemp "$JOBS/.tmp.XXXXXX")"
tail -n 20 "$LOG" | jq -Rs --arg id "$ID" --arg label "$LABEL" --arg cmd "$CMD_DESC" --argjson exit "$ec" \
    --arg start "$START_ISO" --arg end "$END_ISO" --arg log "$LOG" \
    '{id: $id, label: $label, command: $cmd, exit: $exit, start: $start, end: $end, log: $log, tail: (split("\n") | map(select(length > 0)))}' > "$TMP" \
    && mv -f "$TMP" "$JOBS/$ID.json" || { rm -f "$TMP"; echo "watch-job.sh: could not write the job file" >&2; }

# 2. one quiet tmux line (operator-signal.sh always exits 0)
"$SCRIPT_DIR/operator-signal.sh" "$PROJECT" --text "$LABEL finished, exit $ec" || true

# 3. inbox note for the work run
INBOX="$PROJECT/.swarm/coord-inbox"
mkdir -p "$INBOX"
TMP="$(mktemp "$INBOX/.tmp.watch-job.XXXXXX")"
{
    printf 'Job finished (%s): %s\n\nexit=%s\nlog: %s\njob file: %s\ncommand: %s\n\nLast lines:\n' "$END_ISO" "$LABEL" "$ec" "$LOG" "$JOBS/$ID.json" "$CMD_DESC"
    tail -n 20 "$LOG" | sed 's/^/    /'
} > "$TMP" && mv -f "$TMP" "$INBOX/$(date -u +%Y%m%dT%H%M%SZ)-job-$$-${RANDOM}.md" || rm -f "$TMP"

echo "--- $LABEL finished, exit $ec (job: $JOBS/$ID.json) ---"
exit "$ec"
