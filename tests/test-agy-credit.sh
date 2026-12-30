#!/usr/bin/env bash
# shellcheck disable=SC2034
# test-agy-credit.sh — issue #1250: agy "prepayment credits are depleted" (HTTP 402)
# detection from cli.log (not pane text), one inbox note per episode, an agy-only
# dispatch pause (claude swarms unaffected), recovery via an in-container probe (stub
# docker), DRY_RUN writes nothing, a replaced container resets the count. No real docker/agy.
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/scrub-coord-env.sh"
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WATCH="$ROOT/scripts/coordinator-watch.sh"
T="$(mktemp -d -t agy-credit-XXXXXX)"
trap 'rm -rf "$T"' EXIT

PROJECT_DIR="$T/proj"; mkdir -p "$PROJECT_DIR/.swarm"
COORD_INBOX_DIR="$PROJECT_DIR/.swarm/coord-inbox"
COORD_INBOX_PROCESSED_DIR="$COORD_INBOX_DIR/processed"
COORD_INBOX_SELF_DIR="$PROJECT_DIR/.swarm/coord-inbox-self"
HOST_STATE_DIR="$T/host"; mkdir -p "$HOST_STATE_DIR"
DISPATCH_PAUSE_FILE="$HOST_STATE_DIR/dispatch-paused"
AGY_CREDIT_PAUSE_FILE="$HOST_STATE_DIR/agy-credit-paused"
export WORKER_CMD=agy
DISPATCH_PAUSE_SEEN_FILE="$PROJECT_DIR/.swarm/dispatch-pause-seen"
IDLE_CAPACITY_WAKE_FILE="$PROJECT_DIR/.swarm/idle-capacity-wake.last"
SESSION_NAME=llm-proj MAX_WORKERS=5 MAX_TMUX_WINDOWS=10 DRY_RUN=0
WATCH_DISPATCH_PAUSE_WAKE=1
WATCH_AGY_CREDIT_PROBE_SECS=0 WATCH_AGY_CREDIT_PAUSE_SECS=1800

eval "$(sed -n '/^coord_inbox_write() {/,/^}/p; /^dispatch_pause_active() {/,/^}/p; /^capacity_free_slots() {/,/^}/p; /^dispatch_pause_wake_pass() {/,/^}/p' "$WATCH")"
for fn in coord_inbox_write dispatch_pause_active dispatch_pause_wake_pass; do
    declare -F "$fn" >/dev/null || red "could not extract $fn from coordinator-watch.sh"
done
. "$ROOT/scripts/_agy-credit.sh"

EV="$T/events"; : > "$EV"; RINGS="$T/rings"; : > "$RINGS"
log_event() { echo "$*" >> "$EV"; }
coord_split_flag_urgent() { :; }
coord_ring_doorbell() { echo "$1" >> "$RINGS"; }
tmux() { return 1; }
WTS="$T/wts"; mkdir -p "$WTS/wt-issue-11" "$WTS/wt-issue-12" "$WTS/wt-issue-13"
own_worktree_dirs_for_scan() { ls -d "$WTS"/wt-issue-* ; }
LOGDIR="$T/logs"; mkdir -p "$LOGDIR"
agy_credit_read_log() { [ -f "$LOGDIR/$1" ] && cat "$LOGDIR/$1"; }
# Container id per issue: a file $LOGDIR/$1.cid (absent = no running container). Rewriting it = replaced container.
agy_credit_container_id() { [ -f "$LOGDIR/$1" ] && echo "cid-$1-${GEN:-a}"; }
# Stub docker: records every call; "exec" answers like the probe's agy request (PROBE 0 ok, 1 depleted, 2 failed).
# (an executable, not a function: the probe runs it under `timeout`)
mkdir -p "$T/bin"; DOCKER_LOG="$T/docker.log"; : > "$DOCKER_LOG"; export DOCKER_LOG PROBE_FILE="$T/probe"
cat > "$T/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$DOCKER_LOG"
[ "$1" = exec ] || exit 1
case "$(cat "$PROBE_FILE")" in
    0) echo OK ;;
    1) echo 'Error 402, Message: Your prepayment credits are depleted.'; exit 1 ;;
    *) echo boom; exit 1 ;;
esac
STUB
chmod +x "$T/bin/docker"; export PATH="$T/bin:$PATH"
setprobe() { PROBE="$1"; echo "$1" > "$PROBE_FILE"; }
setprobe 1

LINE='agent executor error: generating and executing: Error 402, Message: Your prepayment credits are depleted.'
notes() { find "$COORD_INBOX_DIR" -maxdepth 1 -name "*-$1-*.md" 2>/dev/null | wc -l | tr -d ' '; }
rings() { grep -c "^$1\$" "$RINGS" || true; }

# ── detection from a sample log line ─────────────────────────────────────────
check "sample line counts as one hit" "1" "$(printf 'INFO ok\n%s\nINFO more\n' "$LINE" | agy_credit_count_lines)"
check "other HTTP errors are not credit errors" "0" "$(printf 'Error 429, Message: rate limited\nError 500 server\n' | agy_credit_count_lines)"
check "402 without the depleted message is ignored" "0" "$(printf 'Error 402, Message: something else\n' | agy_credit_count_lines)"
check "empty log counts zero" "0" "$(printf '' | agy_credit_count_lines)"

# ── healthy swarm: nothing happens ───────────────────────────────────────────
printf 'INFO fine\n' > "$LOGDIR/11"; printf 'INFO fine\n' > "$LOGDIR/12"   # 13 has no log: not an agy worker
agy_credit_pass
check "no errors: no note" "0" "$(notes agy_credit_depleted)"
check "no errors: no pause" "no" "$([ -f "$AGY_CREDIT_PAUSE_FILE" ] && echo yes || echo no)"

# ── three workers hit 402 within seconds: ONE note, pause written ────────────
printf 'INFO fine\n%s\n' "$LINE" > "$LOGDIR/11"; printf '%s\n' "$LINE" > "$LOGDIR/12"
agy_credit_pass
check "two workers hit: exactly one inbox note" "1" "$(notes agy_credit_depleted)"
grep -q 'Affected issue(s): 11,12' "$COORD_INBOX_DIR"/*-agy_credit_depleted-*.md && got=yes || got=no
check "note names both affected issues" "yes" "$got"
grep -q 'prepayment credits are depleted' "$COORD_INBOX_DIR"/*-agy_credit_depleted-*.md && got=yes || got=no
check "note names the cause" "yes" "$got"
grep -q 'kill-worktree' "$COORD_INBOX_DIR"/*-agy_credit_depleted-*.md && got=yes || got=no
check "note says how to resume without losing work" "yes" "$got"
check "doorbell rung once" "1" "$(rings agy_credit_depleted)"
dispatch_pause_active && got=yes || got=no
check "dispatch pause is active" "yes" "$got"
grep -q ' agy-credit: ' "$AGY_CREDIT_PAUSE_FILE" && got=yes || got=no
check "pause reason is tagged agy-credit" "yes" "$got"
check "the host-wide dispatch-paused file is NOT written" "no" "$([ -f "$DISPATCH_PAUSE_FILE" ] && echo yes || echo no)"
WORKER_CMD=claude; dispatch_pause_active && got=yes || got=no; WORKER_CMD=agy
check "a claude swarm does not see the agy pause" "no" "$got"
grep -q 'requeue.sh N <brief-file>' "$COORD_INBOX_DIR"/*-agy_credit_depleted-*.md && got=yes || got=no
check "note gives the real requeue.sh form" "yes" "$got"

# ── a later hit in the same episode: still one note ──────────────────────────
printf '%s\n%s\n' "$LINE" "$LINE" > "$LOGDIR/11"      # count grew
agy_credit_pass
check "same episode, more hits: still one note" "1" "$(notes agy_credit_depleted)"
printf '%s\n' "$LINE" > "$LOGDIR/13"                    # third worker, same episode
agy_credit_pass
check "third worker joins the episode: still one note" "1" "$(notes agy_credit_depleted)"
grep -q '11,12,13' "$PROJECT_DIR/.swarm/agy-credit.episode" && got=yes || got=no
check "episode tracks all three issues" "yes" "$got"

# ── probe: runs inside the workers' container; still depleted keeps the pause; success lifts it once
echo "$(( $(date +%s) + 5 )) agy-credit: Gemini prepayment credits depleted (HTTP 402)" > "$AGY_CREDIT_PAUSE_FILE"
: > "$DOCKER_LOG"
setprobe 1; agy_credit_pass
left=$(( $(cut -d' ' -f1 "$AGY_CREDIT_PAUSE_FILE") - $(date +%s) ))
check "probe says still depleted: pause refreshed" "yes" "$([ "$left" -gt 1000 ] && echo yes || echo no)"
grep -q '^exec swarm-llm-proj-iss-11 ' "$DOCKER_LOG" && got=yes || got=no
check "probe ran via docker exec in an affected worker's container" "yes" "$got"
dispatch_pause_wake_pass   # records that a pause was seen
setprobe 0; agy_credit_pass
check "probe succeeds: pause file removed" "no" "$([ -f "$AGY_CREDIT_PAUSE_FILE" ] && echo yes || echo no)"
check "episode closed" "no" "$([ -f "$PROJECT_DIR/.swarm/agy-credit.episode" ] && echo yes || echo no)"
dispatch_pause_wake_pass
check "dispatch_pause_lifted fires once" "1" "$(notes dispatch_pause_lifted)"
dispatch_pause_wake_pass
check "dispatch_pause_lifted not repeated" "1" "$(notes dispatch_pause_lifted)"
grep -q 'GEMINI' "$DOCKER_LOG" "$EV" "$COORD_INBOX_DIR"/*.md && got=yes || got=no
check "no key material in docker args, events or notes" "no" "$got"

# ── stale log line after top-up does not re-trigger ──────────────────────────
agy_credit_pass
check "old 402 lines still in the logs: no new note" "1" "$(notes agy_credit_depleted)"
check "old 402 lines: no new pause" "no" "$([ -f "$AGY_CREDIT_PAUSE_FILE" ] && echo yes || echo no)"

# ── a fresh 402 after recovery starts a new episode ──────────────────────────
printf '%s\n%s\n%s\n' "$LINE" "$LINE" "$LINE" > "$LOGDIR/12"
agy_credit_pass
check "fresh 402 after recovery: second note" "2" "$(notes agy_credit_depleted)"

# state = what the logs hold now, so only a deliberate change counts as a new hit
snapshot_state() {
    local i; : > "$PROJECT_DIR/.swarm/agy-credit.state"
    for i in 11 12 13; do [ -f "$LOGDIR/$i" ] && echo "$i cid-$i-a $(agy_credit_count_lines < "$LOGDIR/$i")" >> "$PROJECT_DIR/.swarm/agy-credit.state"; done
    return 0
}
# ── no running container: no probe, pause left to expire ─────────────────────
echo "$(( $(date +%s) + 5 )) agy-credit: x" > "$AGY_CREDIT_PAUSE_FILE"
snapshot_state; echo "$(date +%s) 12" > "$PROJECT_DIR/.swarm/agy-credit.episode"
mv "$LOGDIR/12" "$LOGDIR/12.gone"; : > "$DOCKER_LOG"
setprobe 0; agy_credit_pass
check "no container for the episode issue: no docker exec" "0" "$(grep -c '^exec' "$DOCKER_LOG" || true)"
left=$(( $(cut -d' ' -f1 "$AGY_CREDIT_PAUSE_FILE") - $(date +%s) ))
check "no container: pause left to expire" "yes" "$([ "$left" -le 5 ] && echo yes || echo no)"
mv "$LOGDIR/12.gone" "$LOGDIR/12"

# ── inconclusive probe never refreshes ────────────────────────────────────────
setprobe 2; echo "$(( $(date +%s) + 5 )) agy-credit: x" > "$AGY_CREDIT_PAUSE_FILE"
snapshot_state; echo "$(date +%s) 12" > "$PROJECT_DIR/.swarm/agy-credit.episode"
agy_credit_pass
left=$(( $(cut -d' ' -f1 "$AGY_CREDIT_PAUSE_FILE") - $(date +%s) ))
check "inconclusive probe: pause left to expire" "yes" "$([ "$left" -le 5 ] && echo yes || echo no)"

# ── a nightly pause is independent of the agy marker ─────────────────────────
rm -rf "$PROJECT_DIR/.swarm/agy-credit.episode" "$PROJECT_DIR/.swarm/agy-credit.state" "$PROJECT_DIR/.swarm/agy-credit.probe.last"; rm -f "$AGY_CREDIT_PAUSE_FILE"
echo "$(( $(date +%s) + 600 )) nightly full-test run" > "$DISPATCH_PAUSE_FILE"
agy_credit_pass   # logs hold old 402 lines; state empty -> a hit
grep -q 'nightly full-test run' "$DISPATCH_PAUSE_FILE" && got=yes || got=no
check "nightly pause file untouched" "yes" "$got"
rm -f "$DISPATCH_PAUSE_FILE"

# ── replaced container: its log restarts at zero, one new 402 is a hit ───────
rm -rf "$PROJECT_DIR/.swarm/agy-credit.episode" "$PROJECT_DIR/.swarm/agy-credit.state" "$PROJECT_DIR/.swarm/agy-credit.probe.last"; rm -f "$AGY_CREDIT_PAUSE_FILE"
for i in 11 12 13; do printf 'INFO fine\n' > "$LOGDIR/$i"; done
printf '%s\n' "$LINE" > "$LOGDIR/11"; GEN=a agy_credit_pass     # count 1 remembered for cid-11-a
rm -f "$AGY_CREDIT_PAUSE_FILE" "$PROJECT_DIR/.swarm/agy-credit.episode"
before="$(notes agy_credit_depleted)"
GEN=a agy_credit_pass
check "same container, same count 1: not a new hit" "$before" "$(notes agy_credit_depleted)"
GEN=b agy_credit_pass     # container replaced; its log holds exactly one 402
check "replaced container with one 402 is a hit" "$((before + 1))" "$(notes agy_credit_depleted)"

# ── DRY_RUN writes nothing (no marker, no inbox note) ────────────────────────
rm -rf "$PROJECT_DIR/.swarm/agy-credit.episode" "$PROJECT_DIR/.swarm/agy-credit.state" "$PROJECT_DIR/.swarm/agy-credit.probe.last"; rm -f "$AGY_CREDIT_PAUSE_FILE"
before="$(notes agy_credit_depleted)"
DRY_RUN=1 agy_credit_pass >/dev/null
check "DRY_RUN: no pause marker" "no" "$([ -f "$AGY_CREDIT_PAUSE_FILE" ] && echo yes || echo no)"
check "DRY_RUN: no inbox note" "$before" "$(notes agy_credit_depleted)"
check "DRY_RUN: no state file" "no" "$([ -f "$PROJECT_DIR/.swarm/agy-credit.state" ] && echo yes || echo no)"
check "DRY_RUN: no episode file" "no" "$([ -f "$PROJECT_DIR/.swarm/agy-credit.episode" ] && echo yes || echo no)"
check "DRY_RUN: no probe stamp" "no" "$([ -f "$PROJECT_DIR/.swarm/agy-credit.probe.last" ] && echo yes || echo no)"
GEN=a agy_credit_pass
check "after a dry run, a real pass writes the note" "$((before + 1))" "$(notes agy_credit_depleted)"
check "after a dry run, a real pass writes the pause" "yes" "$([ -f "$AGY_CREDIT_PAUSE_FILE" ] && echo yes || echo no)"
rm -rf "$PROJECT_DIR/.swarm/agy-credit.episode" "$PROJECT_DIR/.swarm/agy-credit.state" "$PROJECT_DIR/.swarm/agy-credit.probe.last"; rm -f "$AGY_CREDIT_PAUSE_FILE"
echo "$(( $(date +%s) + 600 )) agy-credit: x" > "$AGY_CREDIT_PAUSE_FILE"
DRY_RUN=1 agy_credit_pause_clear >/dev/null
check "DRY_RUN: pause not cleared" "yes" "$([ -f "$AGY_CREDIT_PAUSE_FILE" ] && echo yes || echo no)"
rm -f "$AGY_CREDIT_PAUSE_FILE"

# ── a claude swarm: the whole pass is skipped, no docker exec ────────────────
rm -rf "$PROJECT_DIR/.swarm/agy-credit.episode" "$PROJECT_DIR/.swarm/agy-credit.state"; : > "$DOCKER_LOG"
before="$(notes agy_credit_depleted)"
WORKER_CMD=claude agy_credit_pass
check "claude swarm: no note" "$before" "$(notes agy_credit_depleted)"
check "claude swarm: no docker call at all" "0" "$(wc -l < "$DOCKER_LOG" | tr -d ' ')"
echo "$(( $(date +%s) + 600 )) agy-credit: x" > "$AGY_CREDIT_PAUSE_FILE"
WORKER_CMD=claude dispatch_pause_active && got=yes || got=no
check "claude swarm: agy marker is not a pause" "no" "$got"
dispatch_pause_active && got=yes || got=no
check "agy swarm: agy marker is a pause" "yes" "$got"
rm -f "$AGY_CREDIT_PAUSE_FILE"

# ── off switch ───────────────────────────────────────────────────────────────
rm -rf "$PROJECT_DIR/.swarm/agy-credit.episode" "$PROJECT_DIR/.swarm/agy-credit.state"
before="$(notes agy_credit_depleted)"
WATCH_AGY_CREDIT=0 agy_credit_pass
check "WATCH_AGY_CREDIT=0 does nothing" "$before" "$(notes agy_credit_depleted)"
echo "all agy-credit checks passed"
