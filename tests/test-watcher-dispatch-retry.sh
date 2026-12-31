#!/usr/bin/env bash
# test-watcher-dispatch-retry.sh — issue #1156 D5: provision-worker.sh queues a
# spawn_stagger / host_load refusal (.swarm/dispatch-retry/<issue>) and
# coordinator-watch.sh's dispatch_retry_pass re-runs the dispatch once the wait
# clears. No tmux, no gh, no claude: refuse_cap and the pass are extracted and stubbed.
set -euo pipefail
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d -t dispatch-retry-XXXXXX)"
trap 'rm -rf "$T"' EXIT

# ── provision-worker.sh side: refuse_cap leaves the marker ───────────────────
eval "$(sed -n '/^refuse_cap() {/,/^}/p' "$ROOT/scripts/provision-worker.sh")"
discard_fresh_worktree() { :; }
log_event() { :; }
PROJECT_DIR="$T/proj"; mkdir -p "$PROJECT_DIR/.swarm"; ISSUE=77; WAKE=0
M="$PROJECT_DIR/.swarm/dispatch-retry/77"
refuse() { ( refuse_cap "$@" ) >/dev/null 2>&1 || true; }

refuse spawn_stagger "m" "" since=5
check "spawn_stagger refusal queues a marker" "spawn_stagger" "$(cut -d' ' -f2 "$M")"
first="$(cut -d' ' -f1 "$M")"
echo "$((first - 500)) spawn_stagger" > "$M"
refuse spawn_stagger "m" "" since=5
check "a second refusal keeps the first timestamp (TTL counts from the first)" "$((first - 500))" "$(cut -d' ' -f1 "$M")"
rm -rf "$PROJECT_DIR/.swarm/dispatch-retry"
refuse host_load "m" "" load1=9
check "host_load refusal queues a marker" "host_load" "$(cut -d' ' -f2 "$M")"
rm -rf "$PROJECT_DIR/.swarm/dispatch-retry"
refuse dispatch_paused "m" "" left=100s
check "dispatch_paused refusal queues a marker (#1213)" "dispatch_paused" "$(cut -d' ' -f2 "$M")"
# a marker queued before the pause (any reason) is restamped by a dispatch_paused refusal
echo "$((first - 5000)) host_load" > "$M"
refuse dispatch_paused "m" "" left=100s
check "dispatch_paused refusal restamps an older host_load marker" "dispatch_paused:0" "$(cut -d' ' -f2 "$M"):$(( $(date +%s) - $(cut -d' ' -f1 "$M") > 5 ))"
rm -rf "$PROJECT_DIR/.swarm/dispatch-retry"
refuse max_workers "m" "" alive=5
check "max_workers refusal is not queued" "no" "$([ -e "$M" ] && echo yes || echo no)"
refuse host_mem "m" "" avail_mb=1
check "host_mem refusal is not queued" "no" "$([ -e "$M" ] && echo yes || echo no)"
WAKE=1; refuse spawn_stagger "m" "" since=5; WAKE=0
check "--wake refusal is not queued (sideline_wake_pass owns it)" "no" "$([ -e "$M" ] && echo yes || echo no)"
grep -q 'rm -f -- "\$PROJECT_DIR/.swarm/dispatch-retry/\$ISSUE"' "$ROOT/scripts/provision-worker.sh" \
    && got=yes || got=no
check "an admitted spawn clears its marker" "yes" "$got"

# ── watcher side: dispatch_retry_pass ────────────────────────────────────────
eval "$(sed -n '/^dispatch_retry_pass() {/,/^}/p' "$ROOT/scripts/coordinator-watch.sh")"
declare -F dispatch_retry_pass >/dev/null || red "could not extract dispatch_retry_pass"
DISPATCH_RETRY_DIR="$PROJECT_DIR/.swarm/dispatch-retry"
WATCH_DISPATCH_RETRY_TTL_SECS=1200; WATCH_DISPATCH_RETRY_LOAD_GAP_SECS=300; WATCH_DISPATCH_RETRY_GH_TTL_SECS=5400
SWARM_PARKED_FILE="$PROJECT_DIR/.swarm/parked"; SESSION_NAME=llm-proj; DRY_RUN=0
EV="$T/events"; : > "$EV"; log_event() { echo "$*" >> "$EV"; }
dispatch_pause_active() { return 1; }
SLOTS=2; capacity_free_slots() { echo "$SLOTS"; }
WINDOWS="coordinator
util"
tmux() { [ "$1" = list-windows ] || return 1; printf '%s\n' "$WINDOWS"; }
CALLS="$T/calls"; RC=0; OUT=""
PROVISION_WORKER="$T/provision"
printf '#!/bin/sh\necho "$1" >> "%s"\necho "$FAKE_OUT"\nexit "$FAKE_RC"\n' "$CALLS" > "$PROVISION_WORKER"; chmod +x "$PROVISION_WORKER"
GH_OUT="OPEN"; GH_RC=0; GH_CALLS="$T/ghcalls"
gh() { echo "$*" >> "$GH_CALLS"; echo "$GH_OUT"; return "$GH_RC"; }
run_pass() { : > "$CALLS"; FAKE_RC="$RC" FAKE_OUT="$OUT" dispatch_retry_pass; }
calls() { wc -l < "$CALLS" | tr -d ' '; }
marker() { mkdir -p "$DISPATCH_RETRY_DIR"; echo "${3:-$(date +%s)} $2" > "$DISPATCH_RETRY_DIR/$1"; }
has() { [ -e "$DISPATCH_RETRY_DIR/$1" ] && echo yes || echo no; }
reset() { GH_OUT="OPEN"; GH_RC=0; : > "$GH_CALLS"; rm -rf "$DISPATCH_RETRY_DIR" "$SWARM_PARKED_FILE"; : > "$EV"; RC=0; OUT=""; SLOTS=2; }

reset; marker 77 spawn_stagger; RC=0; run_pass
check "spawn_stagger marker: dispatch retried once" "1" "$(calls)"
check "started (exit 0): marker removed" "no" "$(has 77)"
reset; marker 77 spawn_stagger; RC=5; run_pass
check "already running (exit 5): marker removed" "no" "$(has 77)"
reset; marker 77 spawn_stagger; RC=3; OUT="cap.refused reason=spawn_stagger"; run_pass
check "still staggered (exit 3): marker kept" "yes" "$(has 77)"
reset; marker 77 spawn_stagger; RC=3; OUT="cap.refused reason=host_load"; run_pass
check "stagger then load refusal: marker reason follows, so the load gap applies" "host_load" "$(cut -d" " -f2 "$DISPATCH_RETRY_DIR/77")"
run_pass
check "...and the next tick waits" "0" "$(calls)"
reset; marker 77 spawn_stagger; RC=3; OUT="cap.refused reason=max_workers"; run_pass
check "a different cap (exit 3): marker dropped, idle_capacity takes over" "no" "$(has 77)"
for r in host_max_workers host_mem; do
    reset; marker 77 dispatch_paused "$(( $(date +%s) - 900 ))"; RC=3; OUT="cap.refused reason=$r"; run_pass
    check "$r refusal on retry: marker kept with new reason, TTL restamped" "yes:$r:0" "$(has 77):$(cut -d' ' -f2 "$DISPATCH_RETRY_DIR/77"):$(( $(date +%s) - $(cut -d' ' -f1 "$DISPATCH_RETRY_DIR/77") > 5 ))"
    run_pass
    check "$r: next tick waits for the load gap" "0:yes" "$(calls):$(has 77)"
    echo "$(date +%s) $r $(( $(date +%s) - 400 ))" > "$DISPATCH_RETRY_DIR/77"; RC=0; run_pass
    check "$r: after the gap it is retried and starts" "1:no" "$(calls):$(has 77)"
done
reset; marker 77 spawn_stagger; RC=2; OUT="ERROR: gh issue view 77 failed
gh.unavailable reason=rate_limit"; run_pass
check "rate-limited gh (exit 2 + gh.unavailable): marker kept, reason gh_unavailable" "yes:gh_unavailable" "$(has 77):$(cut -d" " -f2 "$DISPATCH_RETRY_DIR/77")"
run_pass
check "...and the next tick waits for the gap" "0" "$(calls)"
RC=0; OUT=""; echo "$(cut -d' ' -f1 "$DISPATCH_RETRY_DIR/77") gh_unavailable $(( $(date +%s) - 400 ))" > "$DISPATCH_RETRY_DIR/77"; run_pass
check "...after the gap gh works: worker started, marker removed" "1:no" "$(calls):$(has 77)"
# #1323: a gh_unavailable marker outlives the short TTL (the API limit resets hourly), up to the GH TTL from first queue
reset; marker 77 gh_unavailable "$(( $(date +%s) - 1300 ))"; RC=2; OUT="gh.unavailable reason=rate_limit"; run_pass
check "gh_unavailable at 1300s (past the short TTL): retried and kept" "1:yes" "$(calls):$(has 77)"
T0=$(( $(date +%s) - 3700 )); reset; marker 77 gh_unavailable "$T0"; RC=2; OUT="gh.unavailable reason=rate_limit"; run_pass
check "gh_unavailable at 3700s (past the hourly reset): retried and kept" "1:yes" "$(calls):$(has 77)"
check "...first-queued time survived the retry" "$T0" "$(cut -d' ' -f1 "$DISPATCH_RETRY_DIR/77")"
reset; marker 77 gh_unavailable "$(( $(date +%s) - 5500 ))"; RC=2; OUT="gh.unavailable reason=rate_limit"; run_pass
check "gh_unavailable past the GH TTL: not retried, marker expired" "0:no" "$(calls):$(has 77)"
reset; marker 77 gh_unavailable "$(( $(date +%s) - 1300 ))"; WATCH_DISPATCH_RETRY_GH_TTL_SECS=0; RC=2; OUT="gh.unavailable reason=rate_limit"; run_pass; WATCH_DISPATCH_RETRY_GH_TTL_SECS=5400
check "GH TTL 0: gh_unavailable falls back to the short TTL" "0:no" "$(calls):$(has 77)"
T0=$(( $(date +%s) - 1190 )); reset; marker 77 spawn_stagger "$T0"; RC=2; OUT="gh.unavailable reason=rate_limit"; run_pass
check "late first retry (spawn_stagger, 1190s old): becomes gh_unavailable, kept" "yes:gh_unavailable" "$(has 77):$(cut -d" " -f2 "$DISPATCH_RETRY_DIR/77")"
check "...with the original first-queued time" "$T0" "$(cut -d' ' -f1 "$DISPATCH_RETRY_DIR/77")"
echo "$(( T0 - 110 )) gh_unavailable $(( $(date +%s) - 400 ))" > "$DISPATCH_RETRY_DIR/77"
RC=2; run_pass
check "...and still retried at 1300s total age" "1:yes" "$(calls):$(has 77)"
reset; marker 77 spawn_stagger "$(( $(date +%s) - 1300 ))"; RC=2; OUT="gh.unavailable reason=rate_limit"; run_pass
check "a spawn_stagger marker past the short TTL still expires (no gh_unavailable yet)" "0:no" "$(calls):$(has 77)"
# #1323 review: gh_unavailable -> spawn_stagger/host_load restarts the normal window; overall limit; old formats
for R in spawn_stagger host_load; do
    T0=$(( $(date +%s) - 3700 )); reset; marker 77 gh_unavailable "$T0"; RC=3; OUT="cap.refused reason=$R"; run_pass
    check "3700s gh_unavailable + exit 3 ($R): kept, reason follows" "1:yes:$R" "$(calls):$(has 77):$(cut -d" " -f2 "$DISPATCH_RETRY_DIR/77")"
    check "...first-queued restarted at now, original time kept" "yes:$T0" "$([ $(( $(date +%s) - $(cut -d' ' -f1 "$DISPATCH_RETRY_DIR/77") )) -lt 10 ] && echo yes || echo no):$(cut -d' ' -f4 "$DISPATCH_RETRY_DIR/77")"
    echo "$(cut -d' ' -f1 "$DISPATCH_RETRY_DIR/77") $R $(( $(date +%s) - 400 )) $T0" > "$DISPATCH_RETRY_DIR/77"
    run_pass
    check "...and retried again on a later tick ($R)" "1:yes" "$(calls):$(has 77)"
done
T0=$(( $(date +%s) - 6700 )); reset; mkdir -p "$DISPATCH_RETRY_DIR"
echo "$(( $(date +%s) - 100 )) spawn_stagger $(( $(date +%s) - 400 )) $T0" > "$DISPATCH_RETRY_DIR/77"; RC=3; OUT="cap.refused reason=spawn_stagger"; run_pass
check "alternating marker past GH TTL + TTL overall: dropped untried" "0:no" "$(calls):$(has 77)"
T0=$(( $(date +%s) - 6000 )); reset; mkdir -p "$DISPATCH_RETRY_DIR"
echo "$(( $(date +%s) - 100 )) spawn_stagger $(( $(date +%s) - 400 )) $T0" > "$DISPATCH_RETRY_DIR/77"; RC=3; OUT="cap.refused reason=spawn_stagger"; run_pass
check "alternating marker inside the overall limit: still retried" "1:yes" "$(calls):$(has 77)"
reset; mkdir -p "$DISPATCH_RETRY_DIR"; echo "$(( $(date +%s) - 3700 )) gh_unavailable" > "$DISPATCH_RETRY_DIR/77"; RC=2; OUT="gh.unavailable reason=rate_limit"; run_pass
check "two-field marker: read correctly, retried, gains an original-time field" "1:yes:4" "$(calls):$(has 77):$(wc -w < "$DISPATCH_RETRY_DIR/77" | tr -d ' ')"
reset; marker 77 spawn_stagger; RC=2; OUT="GraphQL: Could not resolve to an Issue with the number of 77."; run_pass
check "issue not found (exit 2, no gh.unavailable): marker dropped" "no" "$(has 77)"
reset; marker 77 spawn_stagger; RC=2; run_pass
check "setup failure (exit 2): marker dropped and logged" "no:1" "$(has 77):$(grep -c 'dispatch.retry_dropped issue=77 reason=exit_2' "$EV")"
reset; marker 77 spawn_stagger "$(( $(date +%s) - 1300 ))"; run_pass
check "older than the TTL: not retried, marker expired" "0:no" "$(calls):$(has 77)"
reset; marker 77 spawn_stagger; WINDOWS="coordinator
iss-77"; run_pass; WINDOWS="coordinator
util"
check "a live iss-77 window: not retried, marker dropped" "0:no" "$(calls):$(has 77)"
reset; marker 77 spawn_stagger; SLOTS=0; run_pass
check "no free slot: not retried, marker kept" "0:yes" "$(calls):$(has 77)"
reset; marker 77 spawn_stagger; : > "$SWARM_PARKED_FILE"; run_pass
check "parked: not retried, marker kept" "0:yes" "$(calls):$(has 77)"
reset; marker 77 spawn_stagger; dispatch_pause_active() { return 0; }; run_pass; dispatch_pause_active() { return 1; }
check "dispatch paused: not retried, marker kept" "0:yes" "$(calls):$(has 77)"
reset; marker 77 dispatch_paused "$(( $(date +%s) - 7200 ))"; dispatch_pause_active() { return 0; }; run_pass; dispatch_pause_active() { return 1; }
check "paused 2h: dispatch_paused marker kept, restamped to now (TTL starts at the lift)" "0:yes:0" "$(calls):$(has 77):$(( $(date +%s) - $(cut -d' ' -f1 "$DISPATCH_RETRY_DIR/77") > 5 ))"
run_pass
check "pause lifted: restamped dispatch_paused marker is retried, not expired" "1" "$(calls)"
reset; marker 77 host_load "$(( $(date +%s) - 7200 ))"; dispatch_pause_active() { return 0; }; run_pass; dispatch_pause_active() { return 1; }
check "paused: a host_load marker older than the TTL is restamped, reason kept" "yes:host_load" "$(has 77):$(cut -d' ' -f2 "$DISPATCH_RETRY_DIR/77")"
RC=0; run_pass
check "pause lifted: that host_load marker is retried, not expired" "1:no" "$(calls):$(has 77)"
reset; marker 77 spawn_stagger "$(( $(date +%s) - 7200 ))"; SLOTS=0; run_pass
check "slot cap full: marker older than the TTL is kept, not retried" "0:yes" "$(calls):$(has 77)"
SLOTS=2; run_pass
check "a slot frees: the marker (TTL held while full) is retried" "1:no" "$(calls):$(has 77)"
reset; marker 77 dispatch_paused; RC=3; OUT="cap.refused reason=dispatch_paused"; run_pass
check "re-paused (exit 3): dispatch_paused marker kept" "yes" "$(has 77)"
reset; marker 77 spawn_stagger; DRY_RUN=1; run_pass; DRY_RUN=0
check "dry run: not retried, marker kept" "0:yes" "$(calls):$(has 77)"
reset; marker 77 host_load; RC=3; OUT="cap.refused reason=host_load"; run_pass
check "host_load: first retry runs" "1" "$(calls)"
run_pass
check "host_load: next retry waits for the load gap" "0" "$(calls)"
reset; marker 77 spawn_stagger; marker 78 spawn_stagger; run_pass
check "two queued issues: both retried" "2" "$(calls)"
WATCH_DISPATCH_RETRY_TTL_SECS=0; reset; marker 77 spawn_stagger; run_pass
check "TTL=0: off" "0" "$(calls)"
# review fixes: pause ticks keep four fields; closed/held issues get no worker
WATCH_DISPATCH_RETRY_TTL_SECS=1200
reset; mkdir -p "$DISPATCH_RETRY_DIR"; echo "$(( $(date +%s) - 900 )) host_load $(( $(date +%s) - 500 )) $(( $(date +%s) - 900 ))" > "$DISPATCH_RETRY_DIR/77"
dispatch_pause_active() { return 0; }; run_pass; run_pass; run_pass; dispatch_pause_active() { return 1; }
check "paused ticks: marker keeps exactly four fields" "4:host_load" "$(wc -w < "$DISPATCH_RETRY_DIR/77" | tr -d ' '):$(cut -d' ' -f2 "$DISPATCH_RETRY_DIR/77")"
reset; marker 77 spawn_stagger; GH_OUT="CLOSED"; run_pass
check "closed issue: marker dropped, no worker" "0:no:1" "$(calls):$(has 77):$(grep -c 'reason=closed' "$EV")"
for lab in blocked deferred awaiting-review; do
    reset; marker 77 spawn_stagger; GH_OUT="OPEN bug $lab"; run_pass
    check "$lab issue: marker dropped, no worker" "0:no" "$(calls):$(has 77)"
done
reset; marker 77 spawn_stagger; GH_OUT="OPEN bug"; run_pass
check "open issue: one gh call, worker started" "1:1" "$(calls):$(wc -l < "$GH_CALLS" | tr -d ' ')"
reset; marker 77 spawn_stagger; GH_RC=1; GH_OUT=""; run_pass
check "unreadable issue: marker kept, no worker" "0:yes:gh_unavailable" "$(calls):$(has 77):$(cut -d' ' -f2 "$DISPATCH_RETRY_DIR/77")"
reset; marker 77 host_load; run_pass; run_pass
check "gap-spaced retry waits before any gh call" "1" "$(wc -l < "$GH_CALLS" | tr -d ' ')"
# pause-lifted note wording follows the retry setting
eval "$(sed -n '/^dispatch_pause_lifted_note() {/,/^}/p' "$ROOT/scripts/coordinator-watch.sh")"
WATCH_DISPATCH_RETRY_TTL_SECS=1200
case "$(dispatch_pause_lifted_note 3)" in *"do not re-dispatch those by hand"*) got=yes;; *) got=no;; esac
check "retries on: note says do not re-dispatch" "yes" "$got"
WATCH_DISPATCH_RETRY_TTL_SECS=0
n="$(dispatch_pause_lifted_note 3)"
case "$n" in *"do not re-dispatch"*) got=no;; *"re-dispatch any issues refused with dispatch_paused yourself"*) got=yes;; *) got=no;; esac
check "retries off (TTL=0): note tells the coordinator to re-dispatch itself" "yes" "$got"

# ── provision-worker.sh: gh_unavailable_line classifies gh stderr ────────────
eval "$(sed -n '/^gh_unavailable_line() {/,/^}/p' "$ROOT/scripts/provision-worker.sh")"
declare -F gh_unavailable_line >/dev/null || red "could not extract gh_unavailable_line"
cls() { printf '%s\n' "$1" > "$T/err"; gh_unavailable_line "$T/err" 2>&1; }
check "rate-limit message -> gh.unavailable rate_limit" "gh.unavailable reason=rate_limit" "$(cls 'GraphQL: API rate limit already exceeded for user ID 1.')"
check "network failure -> gh.unavailable network" "gh.unavailable reason=network" "$(cls 'error connecting to api.github.com')"
check "issue not found -> no line" "" "$(cls 'GraphQL: Could not resolve to an Issue with the number of 9. (repository.issue)')"
green "all dispatch-retry checks passed"
