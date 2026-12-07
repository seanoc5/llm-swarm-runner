#!/usr/bin/env bash
# test-split-wake-gate.sh — issue #1112: COORD_MODE=split obeys corpusminder's wake gate.
# Unit-level: coord_split_gate is extracted from the watcher and run against a stub
# cminder-wake-gate.sh; the commit-on-ok part runs the real coord-work-run.sh. No tmux,
# no claude, no network.
#   1. gate off (default): run starts, the gate script is never called
#   2. wait: no run, nothing stamped
#   3. record: skip called, last-start stamped, no run
#   4. record but skip exits 3 (verdict changed): the run starts
#   5. ring: the brief is returned; a failing ring or script fails open
#   6. dry run never rings; the brief is part of the run prompt
#   7. coord-work-run.sh commits the rung items after an ok run only
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"  # #1130
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WATCH="$ROOT/scripts/coordinator-watch.sh"
T="$(mktemp -d -t split-wake-gate-XXXXXX)"
trap 'rm -rf "$T"' EXIT

extract_fn() { sed -n "/^${1}() {/,/^}/p" "$WATCH"; }
for fn in coord_split_gate_cmd coord_split_gate coord_split_start_run; do
    body="$(extract_fn "$fn")"
    [ -n "$body" ] || red "could not extract $fn from $WATCH — renamed?"
    eval "$body"
done
PROJECT_DIR="$T/proj"; mkdir -p "$PROJECT_DIR/.swarm"
export COORD_WORK_RUN_DIR="$T/work-run" COORD_INBOX_DIR="$T/inbox" DRY_RUN=0
EVENTS_LOG="$T/events"; : > "$EVENTS_LOG"
mkdir -p "$COORD_WORK_RUN_DIR" "$COORD_INBOX_DIR"
COORD_SPLIT_LOCK_FD=""; COORD_SPLIT_RUN_PID=""
log_event() { echo "$*" >> "$EVENTS_LOG"; }

# Stub gate: logs each subcommand; the check answer and the skip exit come from files.
STUB="$T/gate-stub.sh"; CALLS="$T/gate-calls"; V="$T/verdict"; SKIPRC="$T/skiprc"
write_stub() {
    cat > "$STUB" <<STUBEOF
#!/usr/bin/env bash
echo "\$1" >> "$CALLS"
case "\$1" in
    check) cat "$V" ;;
    skip) exit "\$(cat "$SKIPRC" 2>/dev/null || echo 0)" ;;
    ring) [ -e "$T/ringfail" ] && exit 1; printf 'corpusminder wake brief:\n- the brief\n' ;;
esac
STUBEOF
    chmod +x "$STUB"
}
write_stub
CMINDER_WAKE_GATE_SCRIPT="$STUB"
reset() { : > "$CALLS"; rm -f "$COORD_WORK_RUN_DIR"/last-start* "$T/ringfail" "$SKIPRC"; SPLIT_GATE_BRIEF=x; }
reset

# --- 1. off by default --------------------------------------------------------
unset CMINDER_WAKE_GATE
echo wait > "$V"
coord_split_gate || red "1: gate off must start the run"
[ ! -s "$CALLS" ] || red "1: gate off must not call the script"
[ -z "$SPLIT_GATE_BRIEF" ] || red "1: brief not cleared"
green "1: gate off: run starts, script never called"

export CMINDER_WAKE_GATE=1
# --- 2. wait ------------------------------------------------------------------
reset; echo wait > "$V"
if coord_split_gate; then red "2: wait must hold the run"; fi
[ "$(cat "$CALLS")" = check ] || red "2: only check expected, got: $(cat "$CALLS")"
[ ! -e "$COORD_WORK_RUN_DIR/last-start" ] || red "2: wait must not stamp last-start"
green "2: wait holds the run and changes nothing"

# --- 3. record ----------------------------------------------------------------
reset; echo record > "$V"
if coord_split_gate; then red "3: record must not start a run"; fi
grep -qx skip "$CALLS" || red "3: skip not called"
if grep -qx ring "$CALLS"; then red "3: ring called for a record verdict"; fi
[ -s "$COORD_WORK_RUN_DIR/last-start" ] && [ -e "$COORD_WORK_RUN_DIR/last-start.mark" ] || red "3: last-start not stamped"
now=$(date +%s); ls="$(cat "$COORD_WORK_RUN_DIR/last-start")"
[ $((now - ls)) -le 3 ] && [ $((now - ls)) -ge 1 ] || red "3: last-start not about now-1 ($ls vs $now)"
green "3: record skips the run, marks items done, stamps last-start"

# --- 4. record, but skip says the verdict changed ----------------------------
reset; echo record > "$V"; echo 3 > "$SKIPRC"
coord_split_gate || red "4: skip exit 3 must let the run start"
[ ! -e "$COORD_WORK_RUN_DIR/last-start" ] || red "4: stamped despite skip failing"
grep -qx ring "$CALLS" || red "4: ring expected after a changed verdict"
green "4: a verdict that changed under us runs as usual"

# --- 5. ring + brief, and fail open ------------------------------------------
reset; echo ring > "$V"
coord_split_gate || red "5: ring must start the run"
case "$SPLIT_GATE_BRIEF" in *"- the brief"*) ;; *) red "5: brief missing: $SPLIT_GATE_BRIEF" ;; esac
green "5: ring starts the run with the brief"
reset; echo ring > "$V"; : > "$T/ringfail"
coord_split_gate || red "5b: a failing ring must fail open"
[ -z "$SPLIT_GATE_BRIEF" ] || red "5b: brief should be empty"
printf '#!/usr/bin/env bash\nexit 9\n' > "$STUB"
reset; coord_split_gate || red "5c: a failing script must fail open"
green "5b/5c: ring and check failures fail open"
write_stub

# --- 6. dry run never rings; the brief reaches the run prompt -----------------
reset; echo ring > "$V"; DRY_RUN=1
coord_split_gate || red "6: dry run gate"
if grep -qx ring "$CALLS"; then red "6: dry run must not call ring"; fi
DRY_RUN=0
coord_inbox_count() { echo 2; }; coord_woke_for() { :; }; wake_clock_set() { :; }
coord_split_tick() { :; }   # the exit recheck must not chain another launch
coord_split_clear_inflight() { :; }; coord_split_last_start() { echo 0; }
COORD_INBOX_NUDGE_TEMPLATE="n=%N"; CIB_URGENT=0; CIB_BATCHED=0; COORD_WORK_RUN_MAX_RETRIES=3
PROMPT_OUT="$T/prompt"
printf '#!/usr/bin/env bash\nprintf "%%s" "$2" > "%s"\n' "$PROMPT_OUT" > "$T/fake-run.sh"; chmod +x "$T/fake-run.sh"
COORD_WORK_RUN="$T/fake-run.sh"
reset; SPLIT_GATE_BRIEF=$'corpusminder wake brief:\n- the brief'
coord_split_start_run tick 0
wait "$COORD_SPLIT_RUN_PID" 2>/dev/null || true
grep -qF -- "- the brief" "$PROMPT_OUT" && grep -q '^n=2' "$PROMPT_OUT" || red "6: prompt lacks brief: $(cat "$PROMPT_OUT" 2>/dev/null)"
green "6: dry run never rings; the brief is part of the run prompt"

# --- 7. coord-work-run.sh commits after an ok run only -----------------------
P="$T/p7"; mkdir -p "$P/.swarm/coord-inbox"; export COORD_INBOX_DIR="$P/.swarm/coord-inbox"
mkdir -p "$T/sandbox" "$T/home"; : > "$T/sandbox/.env.example"
export LLM_SWARM_DIR="$T/sandbox" HOME="$T/home"
echo "CMINDER_WAKE_GATE=1" > "$P/.swarm/.env"
echo n > "$P/.swarm/coord-inbox/20261204T100000Z-outbox-1-1.md"
echo 20261204T100000Z-outbox-1-1.md > "$P/.swarm/cminder-wake-ringing"
COORD_WORK_RUN_CMD='exit 3' "$ROOT/scripts/coord-work-run.sh" "$P" p >/dev/null 2>&1 || true
[ ! -s "$P/.swarm/cminder-wake-done" ] || red "7: a failed run committed the items"
[ -s "$P/.swarm/cminder-wake-ringing" ] || red "7: a failed run dropped the ringing file"
COORD_WORK_RUN_CMD='true' "$ROOT/scripts/coord-work-run.sh" "$P" p >/dev/null 2>&1
grep -qx 20261204T100000Z-outbox-1-1.md "$P/.swarm/cminder-wake-done" || red "7: an ok run did not commit"
green "7: items are committed after an ok run, not after a failed one"
echo; green "all split wake-gate tests passed"
