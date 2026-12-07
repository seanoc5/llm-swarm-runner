#!/usr/bin/env bash
# test-cminder-wake-gate.sh — issue #1087: scripts/cminder-wake-gate.sh reads
# corpusminder's wake decisions and tells the watcher ring / wait / record. curl is a
# stub on PATH that serves fixture files (no network). Covers:
#   - CMINDER_WAKE_GATE unset (default): "ring", no call, nothing logged or written
#   - a WAKE decision covering the new item: ring, brief printed (secret lines
#     dropped), coord.wake.gate_wake logged, item marked, cursor stored
#   - RECORD / ASK_OPERATOR: record; skip logs coord.wake.gate_skip and marks the item
#   - no decision yet: wait; past the timeout: ring with reason=timeout
#   - fail open: 503, unreachable, bad JSON, gate reported off, CMINDER_EVENTS=0
#   - skip exits 3 when the answer is no longer "record"
#   - the next poll rewinds the stored cursor and never stores a decision twice
#   - the API key never reaches events.log or any state file
#   - the watcher and llm-start.sh are wired to the gate
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"  # #1130
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }
has()   { grep -qF -- "$2" "$3" 2>/dev/null && green "$1" || red "$1 (no [$2] in $3)"; }
hasnt() { grep -qF -- "$2" "$3" 2>/dev/null && red "$1 ([$2] found in $3)" || green "$1"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GATE="$ROOT/scripts/cminder-wake-gate.sh"
T="$(mktemp -d -t cminder-wake-gate-XXXXXX)"
trap 'rm -rf "$T"' EXIT
[ -n "${KEEP:-}" ] && trap - EXIT

mkdir -p "$T/sandbox" "$T/bin" "$T/home" "$T/srv"
: > "$T/sandbox/.env.example"
export LLM_SWARM_DIR="$T/sandbox" HOME="$T/home"
unset NEEDS_YOU_BACKEND CMINDER_URL CMINDER_API_KEY CMINDER_FORUM_ID CMINDER_EVENTS \
      CMINDER_WAKE_GATE WORKSPACE COORD_INBOX_DIR EVENTS_LOG

# curl stub: logs its args; serves $SRV/decisions.json or $SRV/gate.json with the
# status in $SRV/decisions.code / gate.code ("down" = curl exit 7, no answer).
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
out=""; prev=""; url=""
for a in "$@"; do
    [ "$prev" = "-o" ] && out="$a"
    case "$a" in http*) url="$a" ;; esac
    [ "$prev" = "-K" ] && cat "$a" >> "$CALLS.auth"   # what real curl would read as config
    prev="$a"
done
printf '%s\n' "$*" >> "$CALLS"
[ -f "$SRV/delay" ] && sleep "$(cat "$SRV/delay")"
case "$url" in
    */swarm-wake-decisions) name=decisions ;;
    */swarm-wake-gate) name=gate ;;
    *) name=other ;;
esac
code="$(cat "$SRV/$name.code" 2>/dev/null || echo 404)"
[ "$code" = down ] && exit 7
[ -n "$out" ] && cat "$SRV/$name.json" > "$out" 2>/dev/null
printf '%s' "$code"
exit 0
STUB
chmod +x "$T/bin/curl"
export PATH="$T/bin:$PATH" CALLS="$T/calls.log" SRV="$T/srv"
calls() { [ -f "$CALLS" ] && wc -l < "$CALLS" | tr -d ' ' || echo 0; }
serve() { printf '%s' "$2" > "$SRV/decisions.json"; echo "$1" > "$SRV/decisions.code"; }
gate_state() { printf '%s' "$2" > "$SRV/gate.json"; echo "$1" > "$SRV/gate.code"; }

KEY="cmapi_testkey_0123456789abcdef"
P="$T/proj"; mkdir -p "$P/.swarm/coord-inbox"
LOG="$P/.swarm/events.log"
item() { local f="$P/.swarm/coord-inbox/$1"; echo "note $1" > "$f"; [ -z "${2:-}" ] || touch -d "$2" "$f"; }
# check, ring and skip read the cached poll only (issue #1109); the watcher's detached
# events pass is what polls. run polls first so each scenario sees the served feed;
# NOPOLL=1 runs the bare command.
run() {
    case "${1:-}" in check|ring|skip) [ -n "${NOPOLL:-}" ] || "$GATE" poll --project "$P" ;; esac
    "$GATE" "$@" --project "$P"
}
reset_state() { rm -f "$P"/.swarm/cminder-wake-* "$P"/.swarm/coord-inbox/*.md "$LOG" "$CALLS" "$CALLS.auth"; }
decision() { # id decision key brief
    jq -cn --argjson id "$1" --arg d "$2" --arg k "$3" --arg b "$4" \
        '{id:$id, forumId:7, decision:$d, brief:$b, eventKeys:[$k], cursor:("2026-12-02T10:11:2\($id % 10)Z,\($id)")}'
}

# ── 1. switch off ─────────────────────────────────────────────────────────────
item "20261202T101000Z-outbox-1-1.md"
cat > "$P/.swarm/.env" <<EOF
NEEDS_YOU_BACKEND=corpusminder
CMINDER_EVENTS=1
CMINDER_URL=http://cm.test
CMINDER_API_KEY=$KEY
CMINDER_FORUM_ID=7
EOF
check "off: check says ring" ring "$(run check)"
check "off: ring prints nothing" "" "$(run ring)"
check "off: no curl call" 0 "$(calls)"
[ ! -e "$LOG" ] && [ -z "$(find "$P/.swarm" -maxdepth 1 -name "cminder-wake*" -print -quit)" ] && green "off: nothing logged or written" || red "off: wrote state"

echo "CMINDER_WAKE_GATE=1" >> "$P/.swarm/.env"
gate_state 200 '{"globalEnabled":true,"effective":{"enabled":true}}'

# ── 2. WAKE ───────────────────────────────────────────────────────────────────
reset_state
item "20261202T101000Z-outbox-1-1.md"
serve 200 "[$(decision 41 WAKE 20261202T101000Z-outbox-1-1.md $'- outbox issue #3625: worker asks about the index\nauth token: abc123secretvalue\n- second line')]"
check "WAKE: check says ring" ring "$(run check)"
has "WAKE: the feed is polled with a start cursor" "after=1970-01-01T00:00:00Z,0" "$CALLS"
has "WAKE: the key goes as a Bearer header (via -K config)" "Authorization: Bearer $KEY" "$CALLS.auth"
# issue #1097: the key must never appear in curl's argv (visible in ps / systemctl status)
check "the API key is not in any curl argv" 0 "$(grep -c -e "$KEY" -e Bearer "$CALLS" || true)"
out="$(run ring)"
grep -qF "worker asks about the index" <<<"$out" && green "WAKE: ring prints the brief" || red "WAKE: brief missing: $out"
grep -qF "second line" <<<"$out" && green "WAKE: every brief line kept" || red "WAKE: lines lost: $out"
grep -qF "abc123secretvalue" <<<"$out" && red "WAKE: a secret line reached the brief" || green "WAKE: secret line dropped from the brief"
has "WAKE: logged" "coord.wake.gate_wake decisions=41 items=1" "$LOG"
hasnt "WAKE: ring alone does not mark the item rung" "20261202T101000Z-outbox-1-1.md" "$P/.swarm/cminder-wake-done"
# Delivery failed (llm-start.sh never commits): the WAKE still rings on the next tick.
check "WAKE: delivery failed, check still rings" ring "$(run check)"
out2="$(run ring)"
grep -qF "worker asks about the index" <<<"$out2" && green "WAKE: failed delivery, next ring carries the brief again" || red "WAKE: brief lost after failed delivery: $out2"
# A new RECORD item arriving meanwhile must not swallow the undelivered WAKE.
item "20261202T101050Z-activity-1-1.md"
serve 200 "[$(decision 41 WAKE 20261202T101000Z-outbox-1-1.md '- outbox issue #3625: worker asks about the index'),$(decision 42 RECORD 20261202T101050Z-activity-1-1.md '')]"
run poll
check "WAKE: undelivered WAKE plus new RECORD item still rings" ring "$(run check)"
rm -f "$P/.swarm/coord-inbox/20261202T101050Z-activity-1-1.md"
run ring >/dev/null
run commit
has "WAKE: commit marks the item rung" "20261202T101000Z-outbox-1-1.md" "$P/.swarm/cminder-wake-done"
check "WAKE: nothing pending after commit" "" "$(cat "$P/.swarm/cminder-wake-ringing" 2>/dev/null)"
check "WAKE: cursor stored" "2026-12-02T10:11:22Z,42" "$(cat "$P/.swarm/cminder-wake-cursor")"
check "WAKE: nothing new afterwards, ring" ring "$(run check)"
check "WAKE: a second ring prints nothing" "" "$(run ring)"
check "WAKE: logged per ring (three rings)" 3 "$(grep -c gate_wake "$LOG")"

# ── 3. next poll rewinds and de-dupes ────────────────────────────────────────
: > "$CALLS"
run poll
has "poll: rewinds the stored cursor 10s" "after=2026-12-02T10:11:12Z,0" "$CALLS"
check "poll: a decision seen twice is stored once" 1 "$(grep -c '"id":41' "$P/.swarm/cminder-wake-decisions.jsonl")"

# ── 4. RECORD and ASK_OPERATOR ───────────────────────────────────────────────
reset_state
item "20261202T101100Z-activity-1-1.md"
item "20261202T101101Z-merge_refused-1-1.md"
serve 200 "[$(decision 50 RECORD 20261202T101100Z-activity-1-1.md ''),$(decision 51 ASK_OPERATOR 20261202T101101Z-merge_refused-1-1.md '')]"
check "RECORD+ASK_OPERATOR: check says record" record "$(run check)"
run skip && green "skip: exit 0" || red "skip failed"
has "skip: logged" "coord.wake.gate_skip decisions=50,51 items=2" "$LOG"
check "skip: items marked, check now rings for nothing" ring "$(run check)"
hasnt "skip: no fallback logged" gate_fallback "$LOG"

# ── 5. wait, then timeout ────────────────────────────────────────────────────
reset_state
serve 200 '[]'
item "20261202T101200Z-outcome-1-1.md"
check "no decision yet: wait" wait "$(run check)"
rc=0; run skip || rc=$?
check "skip refuses when the answer is not record" 3 "$rc"
hasnt "skip: nothing logged on refusal" gate_skip "$LOG"
item "20261202T101200Z-outcome-1-1.md" "10 minutes ago"
check "past the timeout: ring" ring "$(run check)"
run ring >/dev/null
has "timeout: fallback logged" "coord.wake.gate_fallback reason=timeout timeout=300s expired=1 items=1" "$LOG"
check "a shorter timeout applies" ring "$(item x-outbox-1-1.md "20 seconds ago"; CMINDER_WAKE_GATE_TIMEOUT_SECS=10 run check)"

# ── 6. fail open ─────────────────────────────────────────────────────────────
fail_case() { # label code body want-reason
    reset_state
    serve "$2" "$3"
    item "20261202T101300Z-outbox-1-1.md"
    check "$1: check says ring at once" ring "$(run check)"
    run ring >/dev/null
    has "$1: fallback logged" "coord.wake.gate_fallback reason=$4 items=1" "$LOG"
}
fail_case "503" 503 'oops' http_503
fail_case "unreachable" down '' unreachable
fail_case "bad JSON" 200 '<html>' bad_json
gate_state 200 '{"globalEnabled":true,"effective":{"enabled":false}}'
fail_case "gate off for the forum" 200 '[]' gate_off
gate_state 404 ''
reset_state; serve 200 '[]'; item "20261202T101400Z-outbox-1-1.md"
check "gate state unknown (non-ADMIN key): the timeout decides" wait "$(run check)"
sed -i 's/^CMINDER_EVENTS=1/CMINDER_EVENTS=0/' "$P/.swarm/.env"
reset_state; : > "$CALLS"; item "20261202T101500Z-outbox-1-1.md"
check "events mirror off: ring" ring "$(run check)"
run ring >/dev/null
has "events mirror off: fallback logged" "reason=events_off" "$LOG"
check "events mirror off: no call" 0 "$(calls)"
sed -i 's/^CMINDER_EVENTS=0/CMINDER_EVENTS=1/' "$P/.swarm/.env"

# ── 6b. a slow corpusminder never stalls the tick (issue #1109) ──────────────
reset_state; serve 200 '[]'; item "20261202T101600Z-outbox-1-1.md"
echo 8 > "$SRV/delay"
lap() { local s=$SECONDS; NOPOLL=1 run "$@" >/dev/null; echo $((SECONDS - s)); }
: > "$CALLS"
t=$(lap check); [ "$t" -lt 5 ] && green "slow corpusminder: check returns in ${t}s (no poll yet)" || red "check took ${t}s"
t=$(lap ring);  [ "$t" -lt 5 ] && green "slow corpusminder: ring returns in ${t}s" || red "ring took ${t}s"
rc=0; t=$(lap skip); [ "$t" -lt 5 ] && green "slow corpusminder: skip returns in ${t}s" || red "skip took ${t}s"
check "slow corpusminder: check/ring/skip made no call" 0 "$(calls)"
check "no poll yet: item waits for its decision" wait "$(NOPOLL=1 run check)"
# The detached poll is what pays for the slow server, and a stale result fails open.
echo "ok $(( $(date +%s) - 600 ))" > "$P/.swarm/cminder-wake-poll"
check "stale poll fails open" ring "$(NOPOLL=1 run check)"
NOPOLL=1 run ring >/dev/null
has "stale poll: fallback logged" "reason=poll_stale" "$LOG"
rm -f "$SRV/delay"

# ── 7. no key in logs or state ───────────────────────────────────────────────
leak="$(grep -rlF "$KEY" "$P/.swarm" --exclude=.env 2>/dev/null || true)"
check "the API key is in no log or state file" "" "$leak"

# ── 8. wiring ────────────────────────────────────────────────────────────────
W="$ROOT/scripts/coordinator-watch.sh"
has "watcher: the hold gate asks the wake gate" 'case "$(coord_wake_gate_verdict)" in' "$W"
has "watcher: a record verdict is dropped through skip" '"$CMINDER_WAKE_GATE_SCRIPT" skip --project' "$W"
has "watcher: the events pass polls after the sweep" '"$CMINDER_WAKE_GATE_SCRIPT" poll --project' "$W"
check "watcher: coord_wake_gate_verdict only runs check (never poll)" 0 "$(sed -n "/^coord_wake_gate_verdict() {/,/^}/p" "$W" | grep -c "WAKE_GATE_SCRIPT\" poll")"
has "watcher: a dirty-composer retry is not re-gated" 'COORD_WAKE_GATE_OFF=1 coord_wake_hold_reason' "$W"
has "llm-start: the doorbell carries the brief" 'cminder-wake-gate.sh" ring --project' "$ROOT/llm-start.sh"
has "llm-start: items are committed only after a delivered doorbell" 'cminder-wake-gate.sh" commit --project' "$ROOT/llm-start.sh"
has "watcher: gate stays off for non-claude/agy, headless, split" 'claude|agy) ;; *) printf' "$W"
echo "all wake-gate tests passed"
