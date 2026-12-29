#!/usr/bin/env bash
#
# test-check-slot.sh — issue #1160: host-wide cap on concurrent check-on-done
# runs (scripts/check-slot.sh) plus the "timed out, not a test failure" wording.
# With a cap of 2, a third check waits instead of starting; a freed slot lets it
# in; queueing keeps the reap-side claim dir fresh; the runner takes its slot
# BEFORE the timeout clock starts.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"  # #1130

green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$ROOT/scripts/check-slot.sh"
command -v flock >/dev/null || { echo "skip: flock missing"; exit 0; }

T=$(mktemp -d -t check-slot-XXXXXX)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
SLOTS="$T/slots"

# holder <secs>: a "check" that takes a slot (cap 2) and holds it.
holder() {
    ( . "$LIB"; check_slot_acquire "$SLOTS" 2 0 1 || exit 9
      echo "$CHECK_SLOT_INDEX" >> "$T/held"; sleep "$1" 9>&- ) &
}
holder 6; h1=$!
holder 6; h2=$!
for _ in $(seq 1 50); do [ "$(cat "$T/held" 2>/dev/null | wc -l)" -ge 2 ] && break; sleep 0.1; done
[ "$(sort -u "$T/held" | wc -l)" -eq 2 ] || red "two holders should hold two different slots: $(cat "$T/held" 2>/dev/null)"
green "two checks take slots 1 and 2"

# Third check, cap 2: must NOT get a slot within 2s, and must touch the claim dir while queued.
mkdir "$T/claim"; touch -d '1 hour ago' "$T/claim"
( . "$LIB"; check_slot_acquire "$SLOTS" 2 2 1 "$T/claim"; echo $? > "$T/third.rc"; echo "${CHECK_SLOT_WAITED}" > "$T/third.waited" ) 2>"$T/third.err"
[ "$(cat "$T/third.rc")" = 1 ] || red "third check should be refused a slot while 2 are held (rc=$(cat "$T/third.rc"))"
[ "$(cat "$T/third.waited")" -ge 2 ] || red "third check should have waited the full 2s"
grep -q "queued" "$T/third.err" || red "queued notice missing"
[ "$(( $(date +%s) - $(stat -c %Y "$T/claim") ))" -lt 30 ] || red "claim dir not refreshed while queued (reap TTL would expire)"
green "third check waits with the cap at 2 (and keeps its claim fresh)"

# Abort while queued (Ctrl-C in the pane) ends the wait promptly with rc 3.
( . "$LIB"; me=$BASHPID; ( sleep 1; kill -USR1 $me ) & trap 'check_slot_abort=1' USR1
  s=$(date +%s); check_slot_acquire "$SLOTS" 2 0 30; rc=$?
  [ "$rc" = 3 ] && [ $(( $(date +%s) - s )) -lt 10 ] ) || red "abort while queued should return 3 within a few seconds"
green "interrupt while queued aborts the wait"
# A freed slot lets the queued check in, having waited.
( . "$LIB"; check_slot_acquire "$SLOTS" 2 20 1 || exit 9; echo "${CHECK_SLOT_WAITED}" > "$T/fourth.waited" ) \
    || red "queued check never got the slot freed by a finished holder"
[ "$(cat "$T/fourth.waited")" -ge 1 ] || red "expected a non-zero wait before the slot freed"
green "queued check starts once a holder finishes"

kill "$h1" "$h2" 2>/dev/null; wait 2>/dev/null

# Bad args fail loudly, not open.
( . "$LIB"; check_slot_acquire "$SLOTS" 0 ) ; [ $? -eq 2 ] || red "slots=0 should return 2"
green "bad slot count rejected"

# Runner script: slot is taken before the timeout clock starts, and released afterwards.
W="$ROOT/scripts/coordinator-watch.sh"
acq=$(grep -n 'check_slot_acquire "\$SLOT_DIR"' "$W" | cut -d: -f1 | head -1)
tmo=$(grep -n "^timeout -k 30 \"\$TIMEOUT_SECS\"" "$W" | cut -d: -f1 | head -1)
rel=$(grep -n '^exec 9>&-' "$W" | cut -d: -f1 | head -1)
[ -n "$acq" ] && [ -n "$tmo" ] && [ -n "$rel" ] || red "runner is missing acquire/timeout/release lines ($acq $tmo $rel)"
[ "$acq" -lt "$tmo" ] && [ "$tmo" -lt "$rel" ] || red "order must be acquire($acq) < timeout($tmo) < release($rel)"
grep -q '"\$TIMEOUT_SECS" bash -c "\$CHECK_CMD" 9>&-' "$W" || red "check must run with the slot fd closed (9>&-)"
green "runner: acquire slot, then start timeout clock, then release"

# Wording: a timeout is reported as timed out, not failed.
L="$ROOT/scripts/worker-listener.sh"
grep -q 'Acceptance check TIMED OUT' "$L" && grep -q 'not a test failure' "$L" || red "listener does not say TIMED OUT / not a test failure"
grep -q 'check TIMED OUT (exit \$rc, \$reason) — not a test failure' "$W" || red "pane message for a timeout still says FAILED"
( eval "$(sed -n '/^check_timed_out()/p' "$L")"; check_timed_out 124 && check_timed_out 137 && ! check_timed_out 1 && ! check_timed_out 0 ) \
    || red "check_timed_out must match 124/137 only"
green "exit 124/137 reported as timed out, not failed"

# Default cap is 1 (issue #1160 measurement: timeouts 12% / 39% / 76% at 1 / 2 / 3+ running).
grep -q 'WORKER_CHECK_MAX_CONCURRENT:-1}' "$W" || red "watcher default for WORKER_CHECK_MAX_CONCURRENT must be 1"
grep -q '^# WORKER_CHECK_MAX_CONCURRENT=1$' "$ROOT/.env.example" || red ".env.example must show default 1"
green "default cap is 1"
