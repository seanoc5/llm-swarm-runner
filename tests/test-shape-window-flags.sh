#!/usr/bin/env bash
#
# test-shape-window-flags.sh — shape tests for issue #594's per-window tmux
# status flags (📬/👀/✋ on worker windows, 🔔 on the coordinator window).
#
# Covers:
#   - scripts/_window-flags.sh's own rank/ownership contract (set never
#     downgrades, clear only acts when it currently owns the slot), and the
#     WATCH_WINDOW_FLAGS=0 kill switch, sourced and called directly.
#   - on_outcome's 📬 set/clear from an outcome JSON's task_state (through
#     the real coordinator-watch.sh, background, same convention as
#     test-watcher-autoclose.sh).
#   - pr_poll_pass's 👀/✅/❌ set/clear from gh pr list's state/isDraft and CI
#     rollup (issue #618), gated on
#     the worker pane being idle, with the PR body's risk-glyph suffix.
#   - window_flags_sweep_pass's ✋ set/clear from an outbox decision-needed
#     message appearing/disappearing.
#   - coord_approval_flag_pass's 🔔 set/clear from the coordinator's own
#     transcript.
#
# Strategy: a stub tmux that is a REAL per-window @swarm_flag store (a
# directory of one file per "session:window" key, value = file contents) so
# set/show/unset round-trip exactly like real tmux user options would —
# unlike test-watcher-autoclose.sh's argv-logging stubs, the priority/rank
# tests here need genuine current-value readback.
set -euo pipefail

export SWARM_WORKTREE_GROUPING=flat

green()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()     { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
yellow()  { printf '\033[33m%s\033[0m\n' "$*"; }
heading() { printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WATCH="$SCRIPT_DIR/../scripts/coordinator-watch.sh"
WINDOW_FLAGS_LIB="$SCRIPT_DIR/../scripts/_window-flags.sh"
[ -x "$WATCH" ] || red "coordinator-watch.sh not executable: $WATCH"
[ -f "$WINDOW_FLAGS_LIB" ] || red "_window-flags.sh not found: $WINDOW_FLAGS_LIB"

TEST_DIR=$(mktemp -d -t shape-window-flags-XXXXXX)
export HOST_STATE_DIR="$TEST_DIR/host-state" HOST_MAX_LOAD1=0 HOST_MIN_MEM_AVAIL_MB=0 HOST_SPAWN_STAGGER_SECS=0
cleanup() {
    [ -n "${WATCH_PID:-}" ] && kill "$WATCH_PID" 2>/dev/null || true
    if [ "${KEEP:-0}" = "1" ]; then
        yellow "KEEP=1: leaving $TEST_DIR for inspection"
    else
        rm -rf "$TEST_DIR"
    fi
}
trap cleanup EXIT

mkdir -p "$TEST_DIR/bin"

# ───────────────────── Stub tmux: a real @swarm_flag store ─────────────────
#
# FLAG_DIR holds one file per "session:window" key (':' sanitized to '_' so
# it's a safe filename); file content is the flag glyph, file ABSENT means
# unset — matches real tmux's "no such user option" exactly as far as
# _window_flag_current's `2>/dev/null` capture cares (stdout empty either
# way). list-windows/has-session back the few other tmux calls
# coordinator-watch.sh's non-flag code paths (has_live_window,
# coord_human_present-adjacent checks) make along the way.
FLAG_DIR="$TEST_DIR/flag-store"
PANE_DIR="$TEST_DIR/pane-store"
export FLAG_DIR PANE_DIR
mkdir -p "$FLAG_DIR" "$PANE_DIR"
TMUX_WINDOWS_FILE="$TEST_DIR/tmux-windows.txt"
: > "$TMUX_WINDOWS_FILE"
FAKE_TMUX="$TEST_DIR/bin/tmux"
cat > "$FAKE_TMUX" <<'STUB'
#!/usr/bin/env bash
key_file() { printf '%s/%s\n' "$FLAG_DIR" "$(printf '%s' "$1" | tr ':/' '__')"; }
case "${1:-}" in
    show-window-options)
        shift
        target=""
        while [ $# -gt 0 ]; do
            case "$1" in
                -t) target="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        kf="$(key_file "$target")"
        [ -f "$kf" ] && cat "$kf"
        exit 0
        ;;
    set-window-option)
        shift
        target="" do_unset=0
        rest=()
        while [ $# -gt 0 ]; do
            case "$1" in
                -t) target="$2"; shift 2 ;;
                -u) do_unset=1; shift ;;
                *) rest+=("$1"); shift ;;
            esac
        done
        kf="$(key_file "$target")"
        if [ "$do_unset" = "1" ]; then
            rm -f "$kf"
        else
            # rest is ("@swarm_flag" "VALUE") — harvest VALUE as the last one.
            val=""
            for a in "${rest[@]}"; do val="$a"; done
            printf '%s' "$val" > "$kf"
        fi
        exit 0
        ;;
    capture-pane)
        # PANE_DIR/<session:window> (sanitized) holds the rendered pane
        # text; absent = empty pane = idle for worker_pane_busy.
        shift
        target=""
        while [ $# -gt 0 ]; do
            case "$1" in
                -t) target="${2%.0}"; shift 2 ;;
                *) shift ;;
            esac
        done
        pf="$PANE_DIR/$(printf '%s' "$target" | tr ':/' '__')"
        [ -f "$pf" ] && cat "$pf"
        exit 0
        ;;
    list-windows) cat "$TMUX_WINDOWS_FILE" ;;
    has-session)  exit 1 ;;
    *)            exit 0 ;;
esac
STUB
chmod +x "$FAKE_TMUX"
export PATH="$TEST_DIR/bin:$PATH"

flag_of() {  # flag_of <session:window>
    local kf="$FLAG_DIR/$(printf '%s' "$1" | tr ':/' '__')"
    [ -f "$kf" ] && cat "$kf" || true
}

# ============================================================================
heading "Part A: _window-flags.sh sourced directly — rank/ownership contract"
# ============================================================================
SESSION_NAME="llm-testproj"
EVENTS_SEEN="$TEST_DIR/events-seen.log"
log_event() { printf '%s %s\n' "$1" "$2" >> "$EVENTS_SEEN"; }
# shellcheck source=../scripts/_window-flags.sh
. "$WINDOW_FLAGS_LIB"

: > "$EVENTS_SEEN"
set_window_flag "iss-1" "📬" "test_a1"
[ "$(flag_of "$SESSION_NAME:iss-1")" = "📬" ] || red "expected 📬 set on iss-1"
green "set_window_flag sets an empty slot"
grep -q 'watch.flag window=iss-1 flag=📬' "$EVENTS_SEEN" || red "expected a watch.flag log_event call"
green "set_window_flag calls the caller's log_event when present"

# 👀 (rank 2) must overwrite 📬 (rank 1) — higher priority wins.
set_window_flag "iss-1" "👀" "test_a2"
[ "$(flag_of "$SESSION_NAME:iss-1")" = "👀" ] || red "expected 👀 to overwrite 📬 (higher rank)"
green "set_window_flag lets a higher-rank flag overwrite a lower one"

# 📬 (rank 1) must NOT overwrite 👀 (rank 2) — lower priority loses.
set_window_flag "iss-1" "📬" "test_a3"
[ "$(flag_of "$SESSION_NAME:iss-1")" = "👀" ] || red "lower-rank 📬 incorrectly overwrote 👀"
green "set_window_flag refuses to let a lower-rank flag overwrite a higher one"

# clear_window_flag for a flag that is NOT the current owner is a no-op.
clear_window_flag "iss-1" "📬" "test_a4"
[ "$(flag_of "$SESSION_NAME:iss-1")" = "👀" ] || red "clear_window_flag cleared a flag it didn't own"
green "clear_window_flag is a no-op when it doesn't currently own the slot"

# clear_window_flag for the actual current flag clears it.
clear_window_flag "iss-1" "👀" "test_a5"
[ -z "$(flag_of "$SESSION_NAME:iss-1")" ] || red "clear_window_flag did not clear the flag it owns"
green "clear_window_flag clears the flag it currently owns"

# ✋ (rank 3, highest) set, then a 👀 set attempt must not downgrade it.
set_window_flag "iss-2" "✋" "test_a6"
set_window_flag "iss-2" "👀" "test_a7"
[ "$(flag_of "$SESSION_NAME:iss-2")" = "✋" ] || red "👀 incorrectly downgraded ✋ (highest rank)"
green "✋ (highest rank) survives a later lower-rank set attempt"

# Re-setting the SAME flag that's already current is a cheap no-op (no
# redundant tmux call / log_event) — verify via the events log line count.
: > "$EVENTS_SEEN"
set_window_flag "iss-2" "✋" "test_a8_noop"
[ ! -s "$EVENTS_SEEN" ] || red "re-setting an already-current flag should not log an event; got: $(cat "$EVENTS_SEEN")"
green "set_window_flag is a true no-op when the flag is already current"

# Kill switch: WATCH_WINDOW_FLAGS=0 turns every set/clear into a no-op.
set_window_flag "iss-3" "✋" "test_a9"
[ "$(flag_of "$SESSION_NAME:iss-3")" = "✋" ] || red "setup failed: iss-3 should have ✋ before testing the kill switch"
WATCH_WINDOW_FLAGS=0 set_window_flag "iss-3" "📬" "test_a10"
[ "$(flag_of "$SESSION_NAME:iss-3")" = "✋" ] || red "WATCH_WINDOW_FLAGS=0 should have no-op'd the set"
WATCH_WINDOW_FLAGS=0 clear_window_flag "iss-3" "✋" "test_a11"
[ "$(flag_of "$SESSION_NAME:iss-3")" = "✋" ] || red "WATCH_WINDOW_FLAGS=0 should have no-op'd the clear"
green "WATCH_WINDOW_FLAGS=0 kill switch disables both set and clear"

# Risk-suffixed 👀 variants: same rank as bare 👀 (so a changed rating
# overwrites), still outranked by ✋, and owned by a bare "👀" clear.
set_window_flag "iss-4" "👀🟢" "test_a12"
set_window_flag "iss-4" "👀🔴" "test_a13"
[ "$(flag_of "$SESSION_NAME:iss-4")" = "👀🔴" ] || red "a re-rated 👀🔴 should overwrite 👀🟢 (equal rank)"
set_window_flag "iss-4" "📬" "test_a14"
[ "$(flag_of "$SESSION_NAME:iss-4")" = "👀🔴" ] || red "lower-rank 📬 incorrectly overwrote 👀🔴"
clear_window_flag "iss-4" "👀" "test_a15"
[ -z "$(flag_of "$SESSION_NAME:iss-4")" ] || red "a bare 👀 clear should own the suffixed 👀🔴"
set_window_flag "iss-5" "✋" "test_a16"
set_window_flag "iss-5" "👀🟢" "test_a17"
[ "$(flag_of "$SESSION_NAME:iss-5")" = "✋" ] || red "👀🟢 incorrectly downgraded ✋"
green "risk-suffixed 👀 ranks and clears as one family with bare 👀"

# issue #618 ladder: ✋ > ❌ > 💤 > ✅ > 👀 > 📬.
set_window_flag "iss-6" "👀🟢" "test_a18"
set_window_flag "iss-6" "✅🟢" "test_a19"
[ "$(flag_of "$SESSION_NAME:iss-6")" = "✅🟢" ] || red "✅ should outrank 👀"
set_window_flag "iss-6" "👀🟢" "test_a20"
[ "$(flag_of "$SESSION_NAME:iss-6")" = "✅🟢" ] || red "👀 incorrectly downgraded ✅"
set_window_flag "iss-6" "💤" "test_a21"
[ "$(flag_of "$SESSION_NAME:iss-6")" = "💤" ] || red "💤 should outrank ✅"
set_window_flag "iss-6" "❌" "test_a22"
[ "$(flag_of "$SESSION_NAME:iss-6")" = "❌" ] || red "❌ should outrank 💤"
set_window_flag "iss-6" "✋" "test_a23"
[ "$(flag_of "$SESSION_NAME:iss-6")" = "✋" ] || red "✋ should outrank ❌"
set_window_flag "iss-6" "❌" "test_a24"
[ "$(flag_of "$SESSION_NAME:iss-6")" = "✋" ] || red "❌ incorrectly downgraded ✋"
green "✋ > ❌ > 💤 > ✅ > 👀 rank ladder holds (issue #618)"

unset SESSION_NAME
rm -rf "$FLAG_DIR"/*

# ============================================================================
heading "Part B: integration — real coordinator-watch.sh drives all four flags"
# ============================================================================
PROJECT_DIR="$TEST_DIR/myproject"
mkdir -p "$PROJECT_DIR/.swarm"
SESSION_NAME="llm-$(basename "$PROJECT_DIR")"

# Stubs the watcher's non-flag code paths need so a background run doesn't
# error out or hang — same roster as test-watcher-autoclose.sh.
KILL_LOG="$TEST_DIR/kill.log"
FAKE_KILL="$TEST_DIR/fake-kill-finished-workers.sh"
cat > "$FAKE_KILL" <<EOF
#!/usr/bin/env bash
printf '%s  KILL: %s\n' "\$(date +%s%N)" "\$*" >> "$KILL_LOG"
echo "Done. Closed 0 window(s)."
exit 0
EOF
chmod +x "$FAKE_KILL"

REAP_ORPHAN_LOG="$TEST_DIR/reap-orphan.log"
FAKE_REAP_ORPHAN="$TEST_DIR/fake-reap-orphan-worktrees.sh"
cat > "$FAKE_REAP_ORPHAN" <<EOF
#!/usr/bin/env bash
printf '%s  REAP: %s\n' "\$(date +%s%N)" "\$*" >> "$REAP_ORPHAN_LOG"
echo "Done. Reaped 0 worktree(s) (skipped 0 of 0 scanned)."
exit 0
EOF
chmod +x "$FAKE_REAP_ORPHAN"

WAKE_LOG="$TEST_DIR/wake.log"
FAKE_LLM_START="$TEST_DIR/fake-llm-start.sh"
cat > "$FAKE_LLM_START" <<EOF
#!/usr/bin/env bash
printf '%s  WAKE: %s\n' "\$(date +%s%N)" "\$*" >> "$WAKE_LOG"
exit 0
EOF
chmod +x "$FAKE_LLM_START"

# Tick marker (#823). ready_sweep_pass runs after pr_poll_pass and the window
# sweeps within the same timer tick, so each call here proves everything
# earlier in that tick has finished. wait_for_polls counts these calls, which
# lets "flag stays clear" assertions wait on a condition, not a fixed sleep.
GH_POLL_LOG="$TEST_DIR/tick.log"
FAKE_READY_SWEEP="$TEST_DIR/fake-ready-sweep.sh"
cat > "$FAKE_READY_SWEEP" <<EOF2
#!/usr/bin/env bash
echo x >> "$GH_POLL_LOG"
exit 0
EOF2
chmod +x "$FAKE_READY_SWEEP"

# gh stub: pr list reads a 5-column TSV fixture (branch/state/number/
# createdAt/isDraft, matching pr_poll_pass's --jq projection exactly), or —
# for pr_open_details_load's open-PR lookup — a number/risk/ci fixture
# (ci column optional; absent reads as "none", i.e. no CI checks; issue
# #656 appends optional mergeable/headRefOid/baseRefName columns).
GH_PR_LIST_FILE="$TEST_DIR/gh-pr-list.tsv"
GH_PR_RISK_FILE="$TEST_DIR/gh-pr-risk.tsv"
GH_PR_COMMENTS_FILE="$TEST_DIR/gh-pr-comments.json"
echo '{"comments":[]}' > "$GH_PR_COMMENTS_FILE"
: > "$GH_PR_LIST_FILE"
: > "$GH_PR_RISK_FILE"
# issue #1209: the watcher reads ONE open-PR snapshot (JSON, --json ...statusCheckRollup...)
# plus, only when a live worktree has no open PR, a per-branch `--head` lookup (--jq TSV). Both are
# rebuilt here from the TSV fixtures above so each test keeps writing the old shapes.
SNAP_SH="$TEST_DIR/snap.sh"
cat > "$SNAP_SH" <<'SNAPEOF'
#!/usr/bin/env bash
LIST="$1"; RISK="$2"
jq -n --rawfile list "$LIST" --rawfile risk "$RISK" '
  def rows($t): $t | split("\n") | map(select(length > 0) | split("\t"));
  def roll($ci): if $ci == "pass" then [{"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SUCCESS","completedAt":"2026-01-01T00:00:00Z"}]
    elif $ci == "fail" then [{"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"FAILURE","completedAt":"2026-01-01T00:00:00Z"}]
    elif $ci == "pending" then [{"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"IN_PROGRESS","conclusion":null,"startedAt":"2026-01-01T00:00:00Z"}]
    else [] end;
  rows($list) as $L | rows($risk) as $R
  | [ $R[] as $r | ($L | map(select(.[2] == $r[0])) | first // null) as $l
      | select($l == null or $l[1] == "OPEN")
      | {number: ($r[0] | tonumber), headRefName: ($l[0] // ""), isDraft: (($l[4] // "false") == "true"),
         createdAt: ($l[3] // ""), updatedAt: "",
         body: ((if ($r[1] // "-") == "hold" then "> ⛔ **COORDINATOR HOLD** x\n" else "" end) + ($r[2] // "")),
         statusCheckRollup: roll($r[3] // "none"), mergeable: ($r[4] // ""), headRefOid: ($r[5] // ""), baseRefName: ($r[6] // "")} ]
    + [ $L[] | select(.[1] == "OPEN") | select(. as $l | ($R | map(.[0]) | index($l[2])) == null)
        | {number: (.[2] | tonumber), headRefName: .[0], isDraft: (.[4] == "true"), createdAt: .[3], updatedAt: "",
           body: "", statusCheckRollup: [], mergeable: "", headRefOid: "", baseRefName: ""} ]'
SNAPEOF
chmod +x "$SNAP_SH"
FAKE_GH="$TEST_DIR/bin/gh"
cat > "$FAKE_GH" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "pr" ] && [ "\$2" = "list" ]; then
    case " \$* " in
        *statusCheckRollup*) "$SNAP_SH" "$GH_PR_LIST_FILE" "$GH_PR_RISK_FILE" ;;
        *)                   awk -F'\t' '\$2 != "OPEN"' "$GH_PR_LIST_FILE" ;;
    esac
    exit 0
fi
# issue #757: "pr view N --json comments --jq FILTER" answers from GH_PR_COMMENTS_FILE (the real filter runs)
if [ "\$1" = "pr" ] && [ "\$2" = "view" ] && [ "\$4" = "--json" ] && [ "\$5" = "comments" ]; then
    jq -r "\$7" < "$GH_PR_COMMENTS_FILE"
    exit 0
fi
exit 0
EOF
chmod +x "$FAKE_GH"

start_watcher() {
    local autoclose="$1" logfile="$2"
    : > "$GH_POLL_LOG"
    WATCHER_AUTOCLOSE="$autoclose" \
        KILL_FINISHED="$FAKE_KILL" \
        REAP_ORPHAN="${REAP_ORPHAN:-$FAKE_REAP_ORPHAN}" \
        LLM_START="$FAKE_LLM_START" \
        WORKSPACE="$TEST_DIR" \
        WATCH_PR_POLL_SECS="${WATCH_PR_POLL_SECS:-0}" \
        WATCH_ORPHAN_SWEEP_SECS=0 \
        READY_SWEEP="$FAKE_READY_SWEEP" WATCH_READY_SWEEP_SECS=1 \
        WATCH_TIMER_TICK_SECS="${WATCH_TIMER_TICK_SECS:-0.2}" \
        WATCH_CHECK_ON_DONE=0 \
        WATCH_WINDOW_FLAGS="${WATCH_WINDOW_FLAGS:-1}" \
        WATCH_WINDOW_FLAGS_SWEEP_SECS="${WATCH_WINDOW_FLAGS_SWEEP_SECS:-0}" \
        HOME="${FAKE_HOME:-$TEST_DIR/home}" \
        DRY_RUN=0 ONCE="${ONCE:-1}" POLL_SECS=1 DEBOUNCE_SECS=0 \
        "$WATCH" "$PROJECT_DIR" > "$logfile" 2>&1 &
    WATCH_PID=$!
    if [ "${ONCE:-1}" = "1" ]; then
        # One-shot mode only reacts to outcome files that land after its
        # startup scan, and the banner prints before that scan, so there is no
        # file/log signal to poll for; keep the settle sleep for these few.
        sleep 1.5
        return 0
    fi
    # Timer-loop mode re-reads state every tick, so the boot banner is enough
    # (#823): the first pass happens on its own after that.
    local i
    for ((i=0; i<200; i++)); do
        grep -q '^poll interval:' "$logfile" 2>/dev/null && break
        sleep 0.05
    done
}
stop_watcher() {
    [ -n "${WATCH_PID:-}" ] || return 0
    kill "$WATCH_PID" 2>/dev/null || true
    wait "$WATCH_PID" 2>/dev/null || true
    unset WATCH_PID
}
# wait_for_flag <session:window> <want> [max_secs=30]
# Poll until the flag file holds <want> ("" = cleared). Asserts on a condition
# instead of a fixed sleep: the 💤 flag needs two sweeps >= WATCH_STALL_FLAG_SECS
# apart, and watcher startup time on a loaded CI runner is not bounded (#722).
wait_for_flag() {
    local win="$1" want="$2" max="${3:-30}" i
    for ((i=0; i<max*4; i++)); do
        [ "$(flag_of "$win")" = "$want" ] && return 0
        sleep 0.25
    done
    return 0
}

# wait_for_polls <n> [max_secs=30]
# Poll until the fake ready-sweep tick marker has fired <n> times since start_watcher.
# Each call comes after that tick's window sweeps and pr_poll_pass (see the
# tick marker above), so the <n>th call proves <n> full ticks of them are done.
wait_for_polls() {
    local want="$1" max="${2:-30}" i
    for ((i=0; i<max*20; i++)); do
        [ "$(wc -l < "$GH_POLL_LOG" 2>/dev/null || echo 0)" -ge "$want" ] && return 0
        sleep 0.05
    done
    red "wait_for_polls: tick marker fired $(wc -l < "$GH_POLL_LOG" 2>/dev/null || echo 0) of $want times in ${max}s (a timeout here would make every \"stays clear\" check pass vacuously)"
}
# wait_for_more_polls <n>: n further polls beyond the current count.
wait_for_more_polls() {
    wait_for_polls $(( $(wc -l < "$GH_POLL_LOG" 2>/dev/null || echo 0) + $1 ))
}

# briefs_for_pr90: how many conflict briefs for PR 190 sit in iss-90's inbox.
briefs_for_pr90() {
    { grep -l 'swarm-merge:conflict-brief pr=190 ' "$WT90"/.swarm/tasks/inbox/*.md 2>/dev/null || true; } | wc -l
}
# wait_for_brief [max_secs=30]: poll until the PR-190 conflict brief is queued.
wait_for_brief() {
    local max="${1:-30}" i
    for ((i=0; i<max*20; i++)); do
        [ "$(briefs_for_pr90)" -ge 1 ] && return 0
        sleep 0.05
    done
    red "wait_for_brief: no PR-190 conflict brief queued within ${max}s"
}

wait_for_watcher_exit() {
    local i
    for ((i=0; i<20; i++)); do
        if ! kill -0 "$WATCH_PID" 2>/dev/null; then break; fi
        sleep 0.5
    done
    # Never block forever on a watcher that missed its trigger: the assertion that follows reports it.
    kill "$WATCH_PID" 2>/dev/null || true
    wait "$WATCH_PID" 2>/dev/null || true
    unset WATCH_PID
}

# ---------------------------------------------------------------------------
heading "Test B1: on_outcome sets 📬 for task_state=done-no-pr"
# ---------------------------------------------------------------------------
mkdir -p "$TEST_DIR/wt-issue-42/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"

start_watcher 0 "$TEST_DIR/watch-b1.log"
echo '{"task_id":"t42","outcome":"ok","task_state":"done-no-pr"}' \
    > "$TEST_DIR/wt-issue-42/.swarm/tasks/done/t42.ok.json"
wait_for_watcher_exit

[ "$(flag_of "$SESSION_NAME:iss-42")" = "📬" ] \
    || red "expected 📬 on iss-42 after a done-no-pr outcome. Watch log:
$(cat "$TEST_DIR/watch-b1.log")"
green "on_outcome set 📬 for task_state=done-no-pr"

grep -qE 'watch\.flag[[:space:]]+window=iss-42 flag=📬' "$PROJECT_DIR/.swarm/events.log" \
    || red "expected a watch.flag event in events.log"
green "events.log recorded the watch.flag transition"

# ---------------------------------------------------------------------------
heading "Test B2: on_outcome does NOT set 📬 for task_state=ready-for-review"
# ---------------------------------------------------------------------------
mkdir -p "$TEST_DIR/wt-issue-43/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"

start_watcher 0 "$TEST_DIR/watch-b2.log"
echo '{"task_id":"t43","outcome":"ok","task_state":"ready-for-review"}' \
    > "$TEST_DIR/wt-issue-43/.swarm/tasks/done/t43.ok.json"
wait_for_watcher_exit

[ -z "$(flag_of "$SESSION_NAME:iss-43")" ] \
    || red "expected NO flag on iss-43 for a ready-for-review outcome; got: $(flag_of "$SESSION_NAME:iss-43")"
green "on_outcome leaves ready-for-review alone (no 📬)"

# ---------------------------------------------------------------------------
heading "Test B3: on_outcome's 📬 is cleared by a LATER correction to a different state"
# ---------------------------------------------------------------------------
mkdir -p "$TEST_DIR/wt-issue-44/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"

start_watcher 0 "$TEST_DIR/watch-b3a.log"
echo '{"task_id":"t44","outcome":"ok","task_state":"done-no-pr"}' \
    > "$TEST_DIR/wt-issue-44/.swarm/tasks/done/t44.ok.json"
wait_for_watcher_exit
[ "$(flag_of "$SESSION_NAME:iss-44")" = "📬" ] || red "setup: expected 📬 before the correction"

start_watcher 0 "$TEST_DIR/watch-b3b.log"
echo '{"task_id":"t44b","outcome":"ok","task_state":"ready-for-review"}' \
    > "$TEST_DIR/wt-issue-44/.swarm/tasks/done/t44b.ok.json"
wait_for_watcher_exit

[ -z "$(flag_of "$SESSION_NAME:iss-44")" ] \
    || red "a later outcome with a different task_state should clear the stale 📬; got: $(flag_of "$SESSION_NAME:iss-44")"
green "a later outcome correction clears a stale 📬"

# ---------------------------------------------------------------------------
heading "Test B4: pr_poll_pass sets 👀 for an OPEN, non-draft PR"
# ---------------------------------------------------------------------------
mkdir -p "$TEST_DIR/wt-issue-50/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"
printf 'fix/issue-50\tOPEN\t101\t2026-01-01T00:00:00Z\tfalse\n' > "$GH_PR_LIST_FILE"

ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b4.log"
wait_for_polls 1
stop_watcher

[ "$(flag_of "$SESSION_NAME:iss-50")" = "👀" ] \
    || red "expected 👀 on iss-50 for an OPEN non-draft PR. Watch log:
$(cat "$TEST_DIR/watch-b4.log")"
green "pr_poll_pass set 👀 for an OPEN, non-draft PR"

# ---------------------------------------------------------------------------
heading "Test B4b: pr_poll_pass suffixes 👀 with the PR body's risk rating"
# ---------------------------------------------------------------------------
mkdir -p "$TEST_DIR/wt-issue-55/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"
printf 'fix/issue-55\tOPEN\t105\t2026-01-01T00:00:00Z\tfalse\n' > "$GH_PR_LIST_FILE"
printf '105\t-\t🟢\n' > "$GH_PR_RISK_FILE"

ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b4b.log"
wait_for_polls 1
stop_watcher

[ "$(flag_of "$SESSION_NAME:iss-55")" = "👀🟢" ] \
    || red "expected 👀🟢 on iss-55 for a 🟢-rated ready PR; got: $(flag_of "$SESSION_NAME:iss-55"). Watch log:
$(cat "$TEST_DIR/watch-b4b.log")"
green "pr_poll_pass suffixes 👀 with the risk rating (👀🟢)"

rm -rf "$FLAG_DIR"/*
WATCH_WINDOW_FLAG_RISK=0 ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b4b2.log"
wait_for_polls 1
stop_watcher
[ "$(flag_of "$SESSION_NAME:iss-55")" = "👀" ] \
    || red "WATCH_WINDOW_FLAG_RISK=0 should show a bare 👀; got: $(flag_of "$SESSION_NAME:iss-55")"
green "WATCH_WINDOW_FLAG_RISK=0 drops the risk suffix"
: > "$GH_PR_RISK_FILE"

# ---------------------------------------------------------------------------
heading "Test B4c: pr_poll_pass withholds 👀 while the worker pane is busy, and clears one already set"
# ---------------------------------------------------------------------------
# The iss-1140 case: pr-ready.sh readied the PR on a first caveated
# self-review round, and the worker kept working.
mkdir -p "$TEST_DIR/wt-issue-56/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"
printf '👀🟡' > "$FLAG_DIR/${SESSION_NAME}_iss-56"
printf '✶ Blanching… (2h 7m 37s · ↓ 48.1k tokens)\n  esc to interrupt\n' > "$PANE_DIR/${SESSION_NAME}_iss-56"
printf 'fix/issue-56\tOPEN\t106\t2026-01-01T00:00:00Z\tfalse\n' > "$GH_PR_LIST_FILE"

ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b4c.log"
wait_for_polls 1
stop_watcher

[ -z "$(flag_of "$SESSION_NAME:iss-56")" ] \
    || red "expected no flag on a busy worker's window; got: $(flag_of "$SESSION_NAME:iss-56"). Watch log:
$(cat "$TEST_DIR/watch-b4c.log")"
green "pr_poll_pass clears/withholds 👀 while the worker is mid-turn"

rm -f "$PANE_DIR/${SESSION_NAME}_iss-56"
ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b4c2.log"
wait_for_polls 1
stop_watcher
[ "$(flag_of "$SESSION_NAME:iss-56")" = "👀" ] \
    || red "expected 👀 once the worker pane went idle; got: $(flag_of "$SESSION_NAME:iss-56")"
green "pr_poll_pass sets 👀 once the worker goes idle"

# ---------------------------------------------------------------------------
heading "Test B4d: pr_poll_pass migrates a legacy bare 🟡 flag"
# ---------------------------------------------------------------------------
mkdir -p "$TEST_DIR/wt-issue-57/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"
printf '🟡' > "$FLAG_DIR/${SESSION_NAME}_iss-57"
printf 'busy · ↓ 3.2k tokens\n' > "$PANE_DIR/${SESSION_NAME}_iss-57"
printf 'fix/issue-57\tOPEN\t107\t2026-01-01T00:00:00Z\tfalse\n' > "$GH_PR_LIST_FILE"

ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b4d.log"
wait_for_polls 1
stop_watcher
rm -f "$PANE_DIR/${SESSION_NAME}_iss-57"

[ -z "$(flag_of "$SESSION_NAME:iss-57")" ] \
    || red "a legacy 🟡 on a busy worker should be cleared; got: $(flag_of "$SESSION_NAME:iss-57")"
green "pr_poll_pass clears a legacy 🟡 left by the pre-👀 watcher"

# ---------------------------------------------------------------------------
heading "Test B5: pr_poll_pass withholds 👀 for a draft PR, and clears one already set"
# ---------------------------------------------------------------------------
mkdir -p "$TEST_DIR/wt-issue-51/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"
# Pre-seed 👀 directly, as if a prior ready PR had set it.
mkdir -p "$FLAG_DIR"
printf '👀' > "$FLAG_DIR/${SESSION_NAME}_iss-51"
printf 'fix/issue-51\tOPEN\t102\t2026-01-01T00:00:00Z\ttrue\n' > "$GH_PR_LIST_FILE"

ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b5.log"
wait_for_polls 1
stop_watcher

[ -z "$(flag_of "$SESSION_NAME:iss-51")" ] \
    || red "expected 👀 to be cleared once the PR went back to draft; got: $(flag_of "$SESSION_NAME:iss-51"). Watch log:
$(cat "$TEST_DIR/watch-b5.log")"
green "pr_poll_pass clears 👀 when the PR is a draft"

# ---------------------------------------------------------------------------
heading "Test B6: pr_poll_pass clears 👀 on MERGED/CLOSED"
# ---------------------------------------------------------------------------
mkdir -p "$TEST_DIR/wt-issue-52/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"
mkdir -p "$FLAG_DIR"
printf '👀' > "$FLAG_DIR/${SESSION_NAME}_iss-52"
# issue #185 pr_predates_worktree guard (added for the B6b hazard below)
# compares this PR's createdAt against the worktree dir's own mtime, which
# is "now" since it was just mkdir'd above — createdAt must be NOW-or-later
# for this to read as "belongs to this worktree" and actually clear.
NOW_ISO="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
printf 'fix/issue-52\tMERGED\t103\t%s\tfalse\n' "$NOW_ISO" > "$GH_PR_LIST_FILE"

ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b6.log"
wait_for_polls 1
stop_watcher

[ -z "$(flag_of "$SESSION_NAME:iss-52")" ] \
    || red "expected 👀 to be cleared on MERGED; got: $(flag_of "$SESSION_NAME:iss-52")"
green "pr_poll_pass clears 👀 on MERGED"

# ---------------------------------------------------------------------------
heading "Test B6b: pr_poll_pass's 👀 survives an OLD terminal PR on a reused branch name (issue #594 self-review, round 2 / issue #185 hazard)"
# ---------------------------------------------------------------------------
mkdir -p "$TEST_DIR/wt-issue-54/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"
# gh pr list --state all returns every PR that ever existed for a branch
# name — a reused branch name has a NEW open PR for the live worktree AND
# an old terminal PR from that branch name's previous life. Without the
# pr_predates_worktree guard, whichever row pr_poll_pass's while-loop
# reaches second would win regardless of state, so this fixture puts the
# OPEN row first and the stale CLOSED row second to catch exactly that
# ordering. The CLOSED row's createdAt (2020) predates the worktree dir's
# mtime (just mkdir'd, i.e. "now"), so it must be skipped, not clear the 👀
# the OPEN row just set.
printf 'fix/issue-54\tOPEN\t201\t2026-01-01T00:00:00Z\tfalse\nfix/issue-54\tCLOSED\t150\t2020-01-01T00:00:00Z\tfalse\n' \
    > "$GH_PR_LIST_FILE"

ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b6b.log"
wait_for_polls 1
stop_watcher

[ "$(flag_of "$SESSION_NAME:iss-54")" = "👀" ] \
    || red "an old terminal PR from a reused branch name clobbered the 👀 a new OPEN PR just set; got: $(flag_of "$SESSION_NAME:iss-54"). Watch log:
$(cat "$TEST_DIR/watch-b6b.log")"
green "👀 survives an old terminal PR on a reused branch name (issue #185 hazard)"

# ---------------------------------------------------------------------------
heading "Test B7: pr_poll_pass's 👀 never clobbers a higher-rank ✋"
# ---------------------------------------------------------------------------
mkdir -p "$TEST_DIR/wt-issue-53/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"
mkdir -p "$FLAG_DIR"
printf '✋' > "$FLAG_DIR/${SESSION_NAME}_iss-53"
printf 'fix/issue-53\tOPEN\t104\t2026-01-01T00:00:00Z\tfalse\n' > "$GH_PR_LIST_FILE"

ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b7.log"
wait_for_polls 1
stop_watcher

[ "$(flag_of "$SESSION_NAME:iss-53")" = "✋" ] \
    || red "a ready PR's 👀 incorrectly clobbered the higher-rank ✋; got: $(flag_of "$SESSION_NAME:iss-53")"
green "👀 never overwrites a higher-rank ✋ already on the window"

# ---------------------------------------------------------------------------
heading "Test B8: window_flags_sweep_pass sets ✋ for an unprocessed decision-needed message"
# ---------------------------------------------------------------------------
WT60="$TEST_DIR/wt-issue-60"
mkdir -p "$WT60/.swarm/tasks/outbox" "$WT60/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"
: > "$GH_PR_LIST_FILE"
cat > "$WT60/.swarm/tasks/outbox/20260101T000000Z-need-call.md" <<'EOF'
---
kind: decision-needed
task_id: t60
ts: 2026-01-01T00:00:00Z
---
Which way should we go?
EOF

ONCE=0 WATCH_WINDOW_FLAGS_SWEEP_SECS=2 start_watcher 0 "$TEST_DIR/watch-b8.log"
wait_for_polls 1
stop_watcher

[ "$(flag_of "$SESSION_NAME:iss-60")" = "✋" ] \
    || red "expected ✋ on iss-60 for an unprocessed decision-needed outbox message. Watch log:
$(cat "$TEST_DIR/watch-b8.log")"
green "window_flags_sweep_pass set ✋ for a live decision-needed message"

# ---------------------------------------------------------------------------
heading "Test B9: window_flags_sweep_pass clears ✋ once the message is archived"
# ---------------------------------------------------------------------------
mkdir -p "$WT60/.swarm/tasks/outbox/processed"
mv "$WT60/.swarm/tasks/outbox/20260101T000000Z-need-call.md" "$WT60/.swarm/tasks/outbox/processed/"

ONCE=0 WATCH_WINDOW_FLAGS_SWEEP_SECS=2 start_watcher 0 "$TEST_DIR/watch-b9.log"
wait_for_polls 1
stop_watcher

[ -z "$(flag_of "$SESSION_NAME:iss-60")" ] \
    || red "expected ✋ to clear once the message moved to outbox/processed/; got: $(flag_of "$SESSION_NAME:iss-60")"
green "window_flags_sweep_pass clears ✋ once the message is archived (self-healing)"

# ---------------------------------------------------------------------------
heading "Test B10: window_flags_sweep_pass ignores a non-decision (fyi) outbox message"
# ---------------------------------------------------------------------------
WT61="$TEST_DIR/wt-issue-61"
mkdir -p "$WT61/.swarm/tasks/outbox" "$WT61/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
cat > "$WT61/.swarm/tasks/outbox/20260101T000000Z-fyi.md" <<'EOF'
---
kind: fyi
task_id: t61
ts: 2026-01-01T00:00:00Z
---
Just a heads up.
EOF

ONCE=0 WATCH_WINDOW_FLAGS_SWEEP_SECS=2 start_watcher 0 "$TEST_DIR/watch-b10.log"
wait_for_polls 1
stop_watcher

[ -z "$(flag_of "$SESSION_NAME:iss-61")" ] \
    || red "an fyi-only outbox message should never raise ✋; got: $(flag_of "$SESSION_NAME:iss-61")"
green "window_flags_sweep_pass ignores non-decision-needed outbox messages"

# ---------------------------------------------------------------------------
heading "Test B11: coord_approval_flag_pass sets 🔔 when the coordinator's last turn is pending approval"
# ---------------------------------------------------------------------------
# transcript_dir_for() maps $PROJECT_DIR to ~/.claude/projects/<slug> under
# the HOME this watcher run sees — point HOME at a throwaway fixture so we
# control exactly what transcript it finds.
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"
FAKE_HOME="$TEST_DIR/home-b11"
SLUG="$(printf '%s' "$PROJECT_DIR" | tr '/' '-')"
TRANSCRIPT_DIR="$FAKE_HOME/.claude/projects/$SLUG"
mkdir -p "$TRANSCRIPT_DIR"
cat > "$TRANSCRIPT_DIR/session.jsonl" <<'EOF'
{"timestamp":"2026-01-01T00:00:00Z","message":{"role":"user","content":"kick off the work"},"promptSource":"typed"}
{"timestamp":"2026-01-01T00:05:00Z","message":{"role":"assistant","content":[{"type":"text","text":"Pending your approval: merge PR #99 (yes/no)"}]}}
EOF

ONCE=0 WATCH_WINDOW_FLAGS_SWEEP_SECS=2 FAKE_HOME="$FAKE_HOME" start_watcher 0 "$TEST_DIR/watch-b11.log"
wait_for_polls 1
stop_watcher

[ "$(flag_of "$SESSION_NAME:coordinator")" = "🔔" ] \
    || red "expected 🔔 on the coordinator window when its last turn is pending approval and no human has replied. Watch log:
$(cat "$TEST_DIR/watch-b11.log")"
green "coord_approval_flag_pass set 🔔 for a pending-approval last turn"

# ---------------------------------------------------------------------------
heading "Test B12: coord_approval_flag_pass clears 🔔 once the operator replies"
# ---------------------------------------------------------------------------
cat >> "$TRANSCRIPT_DIR/session.jsonl" <<'EOF'
{"timestamp":"2026-01-01T00:06:00Z","message":{"role":"user","content":"yes, go ahead"},"promptSource":"typed"}
EOF

ONCE=0 WATCH_WINDOW_FLAGS_SWEEP_SECS=2 FAKE_HOME="$FAKE_HOME" start_watcher 0 "$TEST_DIR/watch-b12.log"
wait_for_polls 1
stop_watcher

[ -z "$(flag_of "$SESSION_NAME:coordinator")" ] \
    || red "expected 🔔 to clear once a human-typed reply landed; got: $(flag_of "$SESSION_NAME:coordinator")"
green "coord_approval_flag_pass clears 🔔 once the operator replies"

# ---------------------------------------------------------------------------
heading "Test B13: coord_approval_flag_pass stays clear when the last turn isn't an approval ask"
# ---------------------------------------------------------------------------
rm -rf "$FLAG_DIR"/*
FAKE_HOME_B13="$TEST_DIR/home-b13"
SLUG_B13="$(printf '%s' "$PROJECT_DIR" | tr '/' '-')"
TRANSCRIPT_DIR_B13="$FAKE_HOME_B13/.claude/projects/$SLUG_B13"
mkdir -p "$TRANSCRIPT_DIR_B13"
cat > "$TRANSCRIPT_DIR_B13/session.jsonl" <<'EOF'
{"timestamp":"2026-01-01T00:00:00Z","message":{"role":"user","content":"status?"},"promptSource":"typed"}
{"timestamp":"2026-01-01T00:05:00Z","message":{"role":"assistant","content":[{"type":"text","text":"Nothing needed from you right now."}]}}
EOF

ONCE=0 WATCH_WINDOW_FLAGS_SWEEP_SECS=2 FAKE_HOME="$FAKE_HOME_B13" start_watcher 0 "$TEST_DIR/watch-b13.log"
wait_for_polls 1
stop_watcher

[ -z "$(flag_of "$SESSION_NAME:coordinator")" ] \
    || red "expected no 🔔 when the last turn isn't an approval ask; got: $(flag_of "$SESSION_NAME:coordinator")"
green "coord_approval_flag_pass raises no 🔔 for a non-approval last turn"

# ---------------------------------------------------------------------------
heading "Test B15: pr_poll_pass sets ✅ for ready + CI green + brief declared done + idle (issue #618)"
# ---------------------------------------------------------------------------
WT80="$TEST_DIR/wt-issue-80"
mkdir -p "$WT80/.swarm/tasks/done" "$WT80/.swarm/tasks/processing"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"
printf 'fix/issue-80\tOPEN\t180\t2026-01-01T00:00:00Z\tfalse\n' > "$GH_PR_LIST_FILE"
printf '180\t-\t🟡\tpass\n' > "$GH_PR_RISK_FILE"

ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b15.log"
wait_for_polls 1
stop_watcher
[ "$(flag_of "$SESSION_NAME:iss-80")" = "✅🟡" ] \
    || red "expected ✅🟡 on iss-80; got: $(flag_of "$SESSION_NAME:iss-80"). Watch log:
$(cat "$TEST_DIR/watch-b15.log")"
green "pr_poll_pass set ✅ (risk-suffixed) for a done, green, idle worker"

# ---------------------------------------------------------------------------
heading "Test B16: ✅ drops back to 👀 when CI restarts (new push)"
# ---------------------------------------------------------------------------
printf '180\t-\t🟡\tpending\n' > "$GH_PR_RISK_FILE"
ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b16.log"
wait_for_polls 1
stop_watcher
[ "$(flag_of "$SESSION_NAME:iss-80")" = "👀🟡" ] \
    || red "expected ✅ to drop to 👀🟡 while CI is pending; got: $(flag_of "$SESSION_NAME:iss-80")"
green "pending CI shows 👀, not ✅ (the PR 1244 case)"

printf '180\t-\t🟡\n' > "$GH_PR_RISK_FILE"
ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b16b.log"
wait_for_polls 1
stop_watcher
[ "$(flag_of "$SESSION_NAME:iss-80")" = "👀🟡" ] \
    || red "a PR with no CI checks reported should stay 👀; got: $(flag_of "$SESSION_NAME:iss-80")"
green "no CI checks reported shows 👀, not ✅"

# ---------------------------------------------------------------------------
heading "Test B17: green CI but the brief is still in processing/ → 👀, not ✅"
# ---------------------------------------------------------------------------
rm -rf "$FLAG_DIR"/*
printf '180\t-\t🟡\tpass\n' > "$GH_PR_RISK_FILE"
echo "brief" > "$WT80/.swarm/tasks/processing/t80.md"
ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b17.log"
wait_for_polls 1
stop_watcher
[ "$(flag_of "$SESSION_NAME:iss-80")" = "👀🟡" ] \
    || red "a worker that hasn't run task-done.sh should not get ✅; got: $(flag_of "$SESSION_NAME:iss-80")"
green "undeclared brief keeps 👀"
rm -f "$WT80/.swarm/tasks/processing/t80.md"

# ---------------------------------------------------------------------------
heading "Test B18: ❌ for failed CI on an idle worker (even a draft), cleared once it's busy"
# ---------------------------------------------------------------------------
mkdir -p "$TEST_DIR/wt-issue-81/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
printf 'fix/issue-81\tOPEN\t181\t2026-01-01T00:00:00Z\ttrue\n' > "$GH_PR_LIST_FILE"
printf '181\t-\t🟢\tfail\n' > "$GH_PR_RISK_FILE"
ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b18.log"
wait_for_polls 1
stop_watcher
[ "$(flag_of "$SESSION_NAME:iss-81")" = "❌" ] \
    || red "expected ❌ on iss-81; got: $(flag_of "$SESSION_NAME:iss-81"). Watch log:
$(cat "$TEST_DIR/watch-b18.log")"
green "pr_poll_pass set ❌ for an idle worker's red draft PR"

printf 'busy · ↓ 3.2k tokens\n' > "$PANE_DIR/${SESSION_NAME}_iss-81"
ONCE=0 WATCH_PR_POLL_SECS=2 start_watcher 0 "$TEST_DIR/watch-b18b.log"
wait_for_polls 1
stop_watcher
rm -f "$PANE_DIR/${SESSION_NAME}_iss-81"
[ -z "$(flag_of "$SESSION_NAME:iss-81")" ] \
    || red "❌ should clear once the worker is busy fixing it; got: $(flag_of "$SESSION_NAME:iss-81")"
green "❌ clears while the worker is busy"
: > "$GH_PR_RISK_FILE"
: > "$GH_PR_LIST_FILE"

# ---------------------------------------------------------------------------
heading "Test B19: window_flags_sweep_pass sets 💤 for a claimed brief on an idle pane, clears it on task-done"
# ---------------------------------------------------------------------------
WT82="$TEST_DIR/wt-issue-82"
mkdir -p "$WT82/.swarm/tasks/processing" "$WT82/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
echo "brief" > "$WT82/.swarm/tasks/processing/t82.md"
WATCH_STALL_FLAG_SECS=1 ONCE=0 WATCH_WINDOW_FLAGS_SWEEP_SECS=1 start_watcher 0 "$TEST_DIR/watch-b19.log"
wait_for_flag "$SESSION_NAME:iss-82" "💤"
stop_watcher
[ "$(flag_of "$SESSION_NAME:iss-82")" = "💤" ] \
    || red "expected 💤 on iss-82; got: $(flag_of "$SESSION_NAME:iss-82"). Watch log:
$(cat "$TEST_DIR/watch-b19.log")"
green "window_flags_sweep_pass set 💤 for an idle worker still holding a brief"

mv "$WT82/.swarm/tasks/processing/t82.md" "$WT82/.swarm/tasks/done/"
WATCH_STALL_FLAG_SECS=1 ONCE=0 WATCH_WINDOW_FLAGS_SWEEP_SECS=1 start_watcher 0 "$TEST_DIR/watch-b19b.log"
wait_for_flag "$SESSION_NAME:iss-82" ""
stop_watcher
[ -z "$(flag_of "$SESSION_NAME:iss-82")" ] \
    || red "💤 should clear once the brief leaves processing/; got: $(flag_of "$SESSION_NAME:iss-82")"
green "💤 clears once the worker declares done"

# ---------------------------------------------------------------------------
heading "Test B20: a ready PR that turns CONFLICTING gets the resolve-conflicts brief, once per head (issue #656)"
# ---------------------------------------------------------------------------
WT90="$TEST_DIR/wt-issue-90"
mkdir -p "$WT90/.swarm/tasks/inbox" "$WT90/.swarm/tasks/done"
rm -f "$PROJECT_DIR/.swarm/events.log"
printf 'fix/issue-90\tOPEN\t190\t2026-01-01T00:00:00Z\tfalse\n' > "$GH_PR_LIST_FILE"
printf '190\t-\t🟡\tpass\tCONFLICTING\tabc12345def\tmaster\n' > "$GH_PR_RISK_FILE"
ONCE=0 WATCH_PR_POLL_SECS=1 start_watcher 0 "$TEST_DIR/watch-b20.log"
wait_for_polls 1
wait_for_brief
n90=$(briefs_for_pr90)
[ "$n90" = 1 ] || { stop_watcher; red "expected 1 conflict brief in iss-90's inbox, got $n90. Watch log:
$(cat "$TEST_DIR/watch-b20.log")"; }
grep -q 'origin/master' "$WT90"/.swarm/tasks/inbox/*.md || { stop_watcher; red "brief should name origin/master"; }
# Worker finishes the brief but the PR still conflicts on the same head:
# no second brief for that head.
mv "$WT90"/.swarm/tasks/inbox/*.md "$WT90/.swarm/tasks/done/"
wait_for_more_polls 2
stop_watcher
n90=$(find "$WT90/.swarm/tasks/inbox" -name '*.md' | wc -l)
[ "$n90" = 0 ] || red "same head should not be briefed twice; inbox has $n90"
grep -qE 'watch\.conflict_brief +issue=90 pr=190 head=abc12345 action=brief-queued' "$PROJECT_DIR/.swarm/events.log" \
    || red "expected a watch.conflict_brief brief-queued event"
green "CONFLICTING ready PR → one brief per head commit"

rm -f "$WT90"/.swarm/tasks/done/*.md
for case in "mergeable:false:MERGEABLE:1" "unknown:false:UNKNOWN:1" "knob-off:false:CONFLICTING:0"; do
    IFS=: read -r label draft merge knob <<< "$case"
    printf 'fix/issue-90\tOPEN\t190\t2026-01-01T00:00:00Z\t%s\n' "$draft" > "$GH_PR_LIST_FILE"
    printf '190\t-\t🟡\tpass\t%s\tabc12345def\tmaster\n' "$merge" > "$GH_PR_RISK_FILE"
    WATCH_CONFLICT_BRIEF="$knob" ONCE=0 WATCH_PR_POLL_SECS=1 start_watcher 0 "$TEST_DIR/watch-b20-$label.log"
    wait_for_polls 1
    stop_watcher
    n90=$(find "$WT90/.swarm/tasks/inbox" -name '*.md' | wc -l)
    [ "$n90" = 0 ] || red "$label: expected no conflict brief, inbox has $n90"
done
green "no brief for a mergeable or still-computing PR, or with WATCH_CONFLICT_BRIEF=0"

# issue #757: a parked draft that turns CONFLICTING is briefed once per head;
# a coordinator-held draft (hold banner) is left alone.
printf 'fix/issue-90\tOPEN\t190\t2026-01-01T00:00:00Z\ttrue\n' > "$GH_PR_LIST_FILE"
printf '190\thold\t🟡\tpass\tCONFLICTING\tabc12345def\tmaster\n' > "$GH_PR_RISK_FILE"
ONCE=0 WATCH_PR_POLL_SECS=1 start_watcher 0 "$TEST_DIR/watch-b20-held.log"
wait_for_polls 1
stop_watcher
n90=$(find "$WT90/.swarm/tasks/inbox" -name '*.md' | wc -l)
[ "$n90" = 0 ] || red "held draft: expected no conflict brief, inbox has $n90"
printf '190\t-\t🟡\tpass\tCONFLICTING\tabc12345def\tmaster\n' > "$GH_PR_RISK_FILE"
ONCE=0 WATCH_PR_POLL_SECS=1 start_watcher 0 "$TEST_DIR/watch-b20-draft.log"
wait_for_polls 1
wait_for_brief
n90=$(briefs_for_pr90)
[ "$n90" = 1 ] || { stop_watcher; red "banner-less conflicting draft: expected 1 brief, got $n90"; }
mv "$WT90"/.swarm/tasks/inbox/*.md "$WT90/.swarm/tasks/done/"
wait_for_more_polls 2
stop_watcher
n90=$(find "$WT90/.swarm/tasks/inbox" -name '*.md' | wc -l)
[ "$n90" = 0 ] || red "draft: same head should not be briefed twice; inbox has $n90"
green "conflicting draft briefed once per head; coordinator-held draft left alone"

# issue #757 review fix: a comment-only hold (no body banner) also keeps the
# brief away, and a later lift lets it through on the next tick.
rm -f "$WT90"/.swarm/tasks/done/*.md
echo '{"comments":[{"body":"holding\n<!-- SWARM_COORDINATOR_HOLD -->"}]}' > "$GH_PR_COMMENTS_FILE"
ONCE=0 WATCH_PR_POLL_SECS=1 start_watcher 0 "$TEST_DIR/watch-b20-chold.log"
wait_for_polls 1
n90=$(find "$WT90/.swarm/tasks/inbox" -name '*.md' | wc -l)
[ "$n90" = 0 ] || { stop_watcher; red "comment-held draft: expected no conflict brief, inbox has $n90"; }
echo '{"comments":[{"body":"<!-- SWARM_COORDINATOR_HOLD -->"},{"body":"<!-- SWARM_COORDINATOR_HOLD_LIFTED -->"}]}' > "$GH_PR_COMMENTS_FILE"
wait_for_brief
stop_watcher
n90=$(briefs_for_pr90)
[ "$n90" = 1 ] || red "lifted comment hold: expected 1 brief, got $n90"
echo '{"comments":[]}' > "$GH_PR_COMMENTS_FILE"
green "comment-only hold keeps the conflict brief away; lifting it releases it"

# issue #1081 (reverses #757's skip): a sidelined worktree (marker present) IS
# briefed, so sideline_wake_pass can deliver the brief; still once per head.
rm -f "$WT90"/.swarm/tasks/inbox/*.md "$WT90"/.swarm/tasks/done/*.md
touch "$WT90/.swarm/sidelined"
ONCE=0 WATCH_PR_POLL_SECS=1 start_watcher 0 "$TEST_DIR/watch-b20-sideline.log"
wait_for_polls 1
wait_for_brief
mv "$WT90"/.swarm/tasks/inbox/*.md "$WT90/.swarm/tasks/done/" 2>/dev/null || true
wait_for_more_polls 2
stop_watcher
n90=$(find "$WT90/.swarm/tasks/inbox" -name '*.md' | wc -l)
[ "$n90" = 0 ] || red "sidelined worktree: same head should not be briefed twice; inbox has $n90"
green "sidelined worktree gets the conflict brief, once per head"

# issue #1081: a ready PR with red CI on a sidelined worker's branch gets ONE
# ci_failing coord-inbox note per head sha; none for a draft or a live worker.
ci_notes() { { grep -l 'worker iss-90, sidelined' "$PROJECT_DIR"/.swarm/coord-inbox/*.md "$PROJECT_DIR"/.swarm/coord-inbox/processed/*.md 2>/dev/null || true; } | wc -l; }
wait_for_ci_notes() {
    local want="$1" i
    for ((i=0; i<600; i++)); do [ "$(ci_notes)" -ge "$want" ] && return 0; sleep 0.05; done
    red "wait_for_ci_notes: expected $want sidelined ci_failing note(s), got $(ci_notes)"
}
rm -f "$PROJECT_DIR"/.swarm/coord-inbox/*.md "$PROJECT_DIR"/.swarm/coord-inbox/processed/*.md "$WT90"/.swarm/tasks/done/*.md
printf 'fix/issue-90\tOPEN\t190\t2026-01-01T00:00:00Z\tfalse\n' > "$GH_PR_LIST_FILE"
printf '190\t-\t🟡\tfail\tMERGEABLE\tabc12345def\tmaster\n' > "$GH_PR_RISK_FILE"
touch "$WT90/.swarm/sidelined"
ONCE=0 WATCH_PR_POLL_SECS=1 start_watcher 0 "$TEST_DIR/watch-b20-sideci.log"
wait_for_polls 1
wait_for_ci_notes 1
wait_for_more_polls 2
n=$(ci_notes)
[ "$n" = 1 ] || { stop_watcher; red "sidelined red PR: same head should note once, got $n"; }
grep -q 'abc1234' $(grep -l 'worker iss-90, sidelined' "$PROJECT_DIR"/.swarm/coord-inbox/*.md "$PROJECT_DIR"/.swarm/coord-inbox/processed/*.md 2>/dev/null | head -1) \
    || { stop_watcher; red "note should name the head sha"; }
printf '190\t-\t🟡\tfail\tMERGEABLE\t999aaa8888\tmaster\n' > "$GH_PR_RISK_FILE"
wait_for_ci_notes 2
stop_watcher
green "sidelined ready PR with red CI → one ci_failing note per head sha"

rm -f "$PROJECT_DIR"/.swarm/coord-inbox/*.md "$PROJECT_DIR"/.swarm/coord-inbox/processed/*.md
printf 'fix/issue-90\tOPEN\t190\t2026-01-01T00:00:00Z\ttrue\n' > "$GH_PR_LIST_FILE"
ONCE=0 WATCH_PR_POLL_SECS=1 start_watcher 0 "$TEST_DIR/watch-b20-sideci-draft.log"
wait_for_polls 1
wait_for_more_polls 2
[ "$(ci_notes)" = 0 ] || { stop_watcher; red "sidelined draft: expected no ci_failing note from the PR sweep"; }
stop_watcher
rm -f "$WT90/.swarm/sidelined"
printf 'fix/issue-90\tOPEN\t190\t2026-01-01T00:00:00Z\tfalse\n' > "$GH_PR_LIST_FILE"
ONCE=0 WATCH_PR_POLL_SECS=1 start_watcher 0 "$TEST_DIR/watch-b20-livectl.log"
wait_for_polls 1
wait_for_more_polls 2
[ "$(ci_notes)" = 0 ] || { stop_watcher; red "non-sidelined worker: expected no sidelined ci_failing note"; }
stop_watcher
green "no sidelined ci_failing note for a draft or for a worker that is not sidelined"
rm -rf "$WT90"
: > "$GH_PR_RISK_FILE"
: > "$GH_PR_LIST_FILE"

# ---------------------------------------------------------------------------
heading "Test B14: WATCH_WINDOW_FLAGS=0 suppresses every flag, end to end"
# ---------------------------------------------------------------------------
mkdir -p "$TEST_DIR/wt-issue-70/.swarm/tasks/done"
rm -rf "$FLAG_DIR"/*
rm -f "$PROJECT_DIR/.swarm/events.log"

WATCH_WINDOW_FLAGS=0 start_watcher 0 "$TEST_DIR/watch-b14.log"
echo '{"task_id":"t70","outcome":"ok","task_state":"done-no-pr"}' \
    > "$TEST_DIR/wt-issue-70/.swarm/tasks/done/t70.ok.json"
wait_for_watcher_exit

[ -z "$(flag_of "$SESSION_NAME:iss-70")" ] \
    || red "WATCH_WINDOW_FLAGS=0 should have suppressed 📬; got: $(flag_of "$SESSION_NAME:iss-70")"
if [ -f "$PROJECT_DIR/.swarm/events.log" ] && grep -q 'watch\.flag ' "$PROJECT_DIR/.swarm/events.log"; then
    red "WATCH_WINDOW_FLAGS=0 should produce zero watch.flag events; got:
$(cat "$PROJECT_DIR/.swarm/events.log")"
fi
green "WATCH_WINDOW_FLAGS=0 suppresses flags end to end (on_outcome path)"

heading "All window-flags shape tests passed"
