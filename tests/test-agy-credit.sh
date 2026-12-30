#!/usr/bin/env bash
# shellcheck disable=SC2034
# test-agy-credit.sh — issue #1250: agy "prepayment credits are depleted" (HTTP 402)
# detection from cli.log (not pane text), one inbox note per episode, shared dispatch
# pause, recovery via probe, and no re-trigger from a stale log line. No docker, no agy.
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
PROBE=1
agy_credit_probe() { return "$PROBE"; }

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
check "no errors: no pause" "no" "$([ -f "$DISPATCH_PAUSE_FILE" ] && echo yes || echo no)"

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
grep -q ' agy-credit: ' "$DISPATCH_PAUSE_FILE" && got=yes || got=no
check "pause reason is tagged agy-credit" "yes" "$got"

# ── a later hit in the same episode: still one note ──────────────────────────
printf '%s\n%s\n' "$LINE" "$LINE" > "$LOGDIR/11"      # count grew
agy_credit_pass
check "same episode, more hits: still one note" "1" "$(notes agy_credit_depleted)"
printf '%s\n' "$LINE" > "$LOGDIR/13"                    # third worker, same episode
agy_credit_pass
check "third worker joins the episode: still one note" "1" "$(notes agy_credit_depleted)"
grep -q '11,12,13' "$PROJECT_DIR/.swarm/agy-credit.episode" && got=yes || got=no
check "episode tracks all three issues" "yes" "$got"

# ── probe: still depleted keeps the pause; success lifts it once ─────────────
echo "$(( $(date +%s) + 5 )) agy-credit: Gemini prepayment credits depleted (HTTP 402)" > "$DISPATCH_PAUSE_FILE"
PROBE=1; agy_credit_pass
left=$(( $(cut -d' ' -f1 "$DISPATCH_PAUSE_FILE") - $(date +%s) ))
check "probe says still depleted: pause refreshed" "yes" "$([ "$left" -gt 1000 ] && echo yes || echo no)"
dispatch_pause_wake_pass   # records that a pause was seen
PROBE=0; agy_credit_pass
check "probe succeeds: pause file removed" "no" "$([ -f "$DISPATCH_PAUSE_FILE" ] && echo yes || echo no)"
check "episode closed" "no" "$([ -f "$PROJECT_DIR/.swarm/agy-credit.episode" ] && echo yes || echo no)"
dispatch_pause_wake_pass
check "dispatch_pause_lifted fires once" "1" "$(notes dispatch_pause_lifted)"
dispatch_pause_wake_pass
check "dispatch_pause_lifted not repeated" "1" "$(notes dispatch_pause_lifted)"

# ── stale log line after top-up does not re-trigger ──────────────────────────
agy_credit_pass
check "old 402 lines still in the logs: no new note" "1" "$(notes agy_credit_depleted)"
check "old 402 lines: no new pause" "no" "$([ -f "$DISPATCH_PAUSE_FILE" ] && echo yes || echo no)"

# ── a fresh 402 after recovery starts a new episode ──────────────────────────
printf '%s\n%s\n%s\n' "$LINE" "$LINE" "$LINE" > "$LOGDIR/12"
agy_credit_pass
check "fresh 402 after recovery: second note" "2" "$(notes agy_credit_depleted)"

# ── inconclusive probe never refreshes; a foreign (nightly) pause is not overwritten
PROBE=2; echo "$(( $(date +%s) + 5 )) agy-credit: x" > "$DISPATCH_PAUSE_FILE"
agy_credit_pass
left=$(( $(cut -d' ' -f1 "$DISPATCH_PAUSE_FILE") - $(date +%s) ))
check "inconclusive probe: pause left to expire" "yes" "$([ "$left" -le 5 ] && echo yes || echo no)"
rm -rf "$PROJECT_DIR/.swarm/agy-credit.episode" "$PROJECT_DIR/.swarm/agy-credit.state"
echo "$(( $(date +%s) + 600 )) nightly full-test run" > "$DISPATCH_PAUSE_FILE"
agy_credit_pass
grep -q 'nightly full-test run' "$DISPATCH_PAUSE_FILE" && got=yes || got=no
check "nightly pause is not overwritten" "yes" "$got"

# ── off switch ───────────────────────────────────────────────────────────────
rm -rf "$PROJECT_DIR/.swarm/agy-credit.episode" "$PROJECT_DIR/.swarm/agy-credit.state"; rm -f "$DISPATCH_PAUSE_FILE"
before="$(notes agy_credit_depleted)"
WATCH_AGY_CREDIT=0 agy_credit_pass
check "WATCH_AGY_CREDIT=0 does nothing" "$before" "$(notes agy_credit_depleted)"
echo "all agy-credit checks passed"
