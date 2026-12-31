#!/usr/bin/env bash
#
# test-shape-sideline.sh — shape tests for issue #622: sidelining idle
# workers to free their slots, and waking them when a new brief arrives.
#
# Part 1: scripts/sideline-worker.sh against stub tmux/docker (refuses with
#         a queued brief; otherwise saves scrollback, moves the claimed
#         brief aside, writes the marker, kills window + container, logs).
# Part 2: provision-worker.sh --wake against the stub harness from
#         test-shape-host-admission.sh (no issue fetch, no new brief, caps
#         still apply, a refusal keeps brief + marker, success clears the
#         marker and logs worker.start wake=1 + worker.wake).
# Part 3: coordinator-watch.sh's sideline_idle_pass / sideline_wake_pass and
#         the stranded-brief skip, extracted verbatim (sed) as in
#         test-shape-stranded-brief-sweep.sh, with tmux as a shell function
#         and stub SIDELINE_WORKER / PROVISION_WORKER scripts.
# Part 3 sets globals the eval'd watcher functions read.
# shellcheck disable=SC2034
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"  # #1130

export SWARM_WORKTREE_GROUPING=flat

green()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()     { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
heading() { printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$SCRIPT_DIR/.."
WATCH="$REPO/scripts/coordinator-watch.sh"

TEST_DIR=$(mktemp -d -t shape-sideline-XXXXXX)
trap '[ "${KEEP:-0}" = 1 ] || rm -rf "$TEST_DIR"' EXIT
mkdir -p "$TEST_DIR/bin" "$TEST_DIR/host-state"

PROJECT_DIR="$TEST_DIR/proj"
mkdir -p "$PROJECT_DIR/.swarm"
git -C "$PROJECT_DIR" init -q -b master
git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git clone -q --bare "$PROJECT_DIR" "$TEST_DIR/origin.git"
git -C "$PROJECT_DIR" remote add origin "$TEST_DIR/origin.git"
git -C "$PROJECT_DIR" fetch -q origin
git -C "$PROJECT_DIR" worktree add -q -b fix/issue-5 "$TEST_DIR/wt-issue-5" master
WT="$TEST_DIR/wt-issue-5"
mkdir -p "$WT"/.swarm/tasks/{inbox,processing,done,status,outbox}
EVENTS="$PROJECT_DIR/.swarm/events.log"

cat > "$TEST_DIR/bin/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$TEST_DIR/gh.log"
[ "\${1:-}" = issue ] && [ "\${2:-}" = view ] && { echo "FAKE issue body"; exit 0; }
exit 1
STUB
cat > "$TEST_DIR/bin/tmux" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$TEST_DIR/tmux.log"
case "\${1:-}" in
    has-session)  exit 0 ;;
    list-windows) cat "$TEST_DIR/windows.txt" 2>/dev/null ;;
    capture-pane) echo "worker scrollback line" ;;
esac
exit 0
STUB
cat > "$TEST_DIR/bin/docker" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$TEST_DIR/docker.log"
exit 0
STUB
chmod +x "$TEST_DIR"/bin/*
export PATH="$TEST_DIR/bin:$PATH"
export HOST_STATE_DIR="$TEST_DIR/host-state"
export LLM_SWARM_DIR="$TEST_DIR/sandbox"
mkdir -p "$LLM_SWARM_DIR/scripts"
: > "$LLM_SWARM_DIR/.env.example"
cp "$REPO/sandbox.sh" "$LLM_SWARM_DIR/"
for s in _load-env.sh _window-flags.sh _swarm-dir.sh provision-worker.sh sideline-worker.sh lint-brief.sh; do
    cp "$REPO/scripts/$s" "$LLM_SWARM_DIR/scripts/" 2>/dev/null || true
done
SIDELINE="$LLM_SWARM_DIR/scripts/sideline-worker.sh"
PROVISION="$LLM_SWARM_DIR/scripts/provision-worker.sh"
printf 'coordinator\nutil\niss-5\n' > "$TEST_DIR/windows.txt"

# ============================================================================
heading "Part 1: sideline-worker.sh"
# ============================================================================
echo "queued" > "$WT/.swarm/tasks/inbox/q.md"
set +e; ( cd "$PROJECT_DIR" && "$SIDELINE" 5 ) >/dev/null 2>&1; rc=$?; set -e
[ "$rc" -eq 3 ] || red "queued brief should refuse with exit 3, got $rc"
[ ! -e "$WT/.swarm/sidelined" ] || red "refusal must not write the marker"
grep -q kill-window "$TEST_DIR/tmux.log" 2>/dev/null && red "refusal must not kill the window"
rm "$WT/.swarm/tasks/inbox/q.md"
green "a queued brief refuses (exit 3), nothing touched"

echo "claimed task" > "$WT/.swarm/tasks/processing/t1.md"
( cd "$PROJECT_DIR" && "$SIDELINE" 5 --reason stalled ) >/dev/null
[ -f "$WT/.swarm/sidelined" ] || red "marker missing"
grep -q '^reason=stalled$' "$WT/.swarm/sidelined" || red "marker reason: $(cat "$WT/.swarm/sidelined")"
[ -f "$WT/.swarm/tasks/sidelined/t1.md" ] || red "claimed brief not moved to tasks/sidelined/"
[ -z "$(ls "$WT/.swarm/tasks/processing")" ] || red "processing/ should be empty"
capture="$(sed -n 's/^capture=//p' "$WT/.swarm/sidelined")"
grep -q "worker scrollback line" "$capture" || red "scrollback not saved at '$capture'"
grep -q "kill-window -t llm-proj:iss-5" "$TEST_DIR/tmux.log" || red "window not killed: $(cat "$TEST_DIR/tmux.log")"
grep -q "stop -t 10 swarm-llm-proj-iss-5" "$TEST_DIR/docker.log" || red "container not stopped: $(cat "$TEST_DIR/docker.log")"
grep -q "worker.sideline .*issue=5 reason=stalled briefs=1" "$EVENTS" || red "worker.sideline not logged: $(cat "$EVENTS")"
[ -d "$WT/.git" ] || [ -f "$WT/.git" ] || red "worktree must be kept"
green "sidelined: scrollback saved, brief moved aside, marker written, window + container stopped, worktree kept"

# ============================================================================
heading "Part 2: provision-worker.sh --wake"
# ============================================================================
printf 'coordinator\nutil\n' > "$TEST_DIR/windows.txt"   # window is gone now
off=(HOST_MAX_LOAD1=0 HOST_MIN_MEM_AVAIL_MB=0 HOST_SPAWN_STAGGER_SECS=0 PROVISION_SPAWN_CHECK_SECS=0)
run_wake() {  # env assignments...; prints rc
    set +e
    ( cd "$PROJECT_DIR" && env "${off[@]}" "$@" bash "$PROVISION" --wake 5 > "$TEST_DIR/wake.log" 2>&1 )
    local rc=$?
    set -e
    echo "$rc"
}

rc=$(run_wake)
[ "$rc" -eq 2 ] || red "--wake with an empty inbox should exit 2, got $rc: $(cat "$TEST_DIR/wake.log")"
green "--wake with nothing queued exits 2"

echo "answer: go ahead" > "$WT/.swarm/tasks/inbox/20261012-120000-5.md"
: > "$TEST_DIR/gh.log"; : > "$TEST_DIR/tmux.log"
rc=$(run_wake MAX_WORKERS=0)
[ "$rc" -eq 3 ] || red "MAX_WORKERS=0 should refuse with exit 3, got $rc: $(cat "$TEST_DIR/wake.log")"
[ -f "$WT/.swarm/tasks/inbox/20261012-120000-5.md" ] || red "cap refusal must keep the queued brief"
[ -f "$WT/.swarm/sidelined" ] || red "cap refusal must keep the marker"
green "a cap refusal keeps the brief and the marker (retried next tick)"

: > "$TEST_DIR/gh.log"; : > "$TEST_DIR/tmux.log"
rc=$(run_wake)
[ "$rc" -eq 0 ] || red "--wake should succeed, got $rc: $(cat "$TEST_DIR/wake.log")"
grep -q "issue view" "$TEST_DIR/gh.log" && red "--wake must not fetch the issue"
[ "$(find "$WT/.swarm/tasks/inbox" -name '*.md' | wc -l)" -eq 1 ] || red "--wake must not write a second brief: $(ls "$WT/.swarm/tasks/inbox")"
grep -q "new-window -d -t llm-proj -n iss-5" "$TEST_DIR/tmux.log" || red "window not spawned: $(cat "$TEST_DIR/tmux.log")"
[ ! -e "$WT/.swarm/sidelined" ] || red "marker should be cleared once the worker is up"
grep -q "worker.start .*issue=5 task_id=20261012-120000-5 .* wake=1" "$EVENTS" || red "worker.start wake=1 missing: $(tail -3 "$EVENTS")"
grep -q "worker.wake .*issue=5 task_id=20261012-120000-5" "$EVENTS" || red "worker.wake missing"
green "--wake spawns for the queued brief, no issue fetch, no new brief, marker cleared, events logged"

# ============================================================================
heading "Part 2b: provision-worker.sh plain (non-wake) re-provision of a sidelined issue (issue #578 self-review finding)"
# ============================================================================
# A plain re-provision of a sidelined issue is its own supported path (see
# provision-worker.sh's "A live worker is not sidelined, however it got
# here" comment), separate from --wake. Issue #578's no_window salvage
# branch could not tell this apart from a window removed outright, and
# would have swept away a requeue.sh answer sitting in inbox/ — exactly
# the queued, not-yet-claimed brief this whole feature exists to protect.
rm -f "$WT/.swarm/tasks/inbox"/*.md
printf 'reason=manual\n' > "$WT/.swarm/sidelined"
echo "answer: proceed" > "$WT/.swarm/tasks/inbox/20200101-000000-5.md"
: > "$TEST_DIR/gh.log"; : > "$TEST_DIR/tmux.log"
( cd "$PROJECT_DIR" && env "${off[@]}" bash "$PROVISION" 5 > "$TEST_DIR/plain-reprovision.log" 2>&1 ) \
    || red "plain re-provision of a sidelined issue should succeed: $(cat "$TEST_DIR/plain-reprovision.log")"
[ -f "$WT/.swarm/tasks/inbox/20200101-000000-5.md" ] || red "sidelined answer brief must not be salvaged away"
grep -q 'answer: proceed' "$WT/.swarm/tasks/inbox/20200101-000000-5.md" || red "answer brief content changed"
[ ! -d "$PROJECT_DIR/.swarm/salvaged/iss-5" ] || red "nothing should have been salvaged: $(find "$PROJECT_DIR/.swarm/salvaged" -type f)"
[ "$(find "$WT/.swarm/tasks/inbox" -name '*.md' | wc -l)" -eq 2 ] || red "expected the answer brief plus a freshly-fetched issue brief, got: $(ls "$WT/.swarm/tasks/inbox")"
grep -q "issue view" "$TEST_DIR/gh.log" || red "a plain re-provision still fetches the issue (unlike --wake)"
grep -q "new-window -d -t llm-proj -n iss-5" "$TEST_DIR/tmux.log" || red "window not spawned: $(cat "$TEST_DIR/tmux.log")"
[ ! -e "$WT/.swarm/sidelined" ] || red "marker should be cleared once the worker is up"
green "sidelined answer brief survives a plain re-provision untouched; a fresh issue brief queues alongside it, not instead of it"

# ============================================================================
heading "Part 3: watcher passes (sideline_idle_pass / sideline_wake_pass)"
# ============================================================================
rm -rf "$WT/.swarm/tasks/inbox"/* "$WT/.swarm/tasks/sidelined"
# shellcheck source=/dev/null
. "$REPO/scripts/_load-env.sh" "$PROJECT_DIR" >/dev/null 2>&1
WORKSPACE="$TEST_DIR"
EVENTS_LOG="$TEST_DIR/watch-events.log"; : > "$EVENTS_LOG"
COORD_INBOX_DIR="$PROJECT_DIR/.swarm/coord-inbox"
COORD_INBOX_PROCESSED_DIR="$COORD_INBOX_DIR/processed"
COORD_INBOX_SELF_DIR="$COORD_INBOX_DIR/.self"
DRY_RUN=0
SESSION_NAME=llm-proj
log_event() { local c="$1"; shift; printf '%s  %-15s %s\n' "$(date -u +%FT%TZ)" "$c" "$*" >> "$EVENTS_LOG"; }
extract_fn() { sed -n "/^${1}() {/,/^}/p" "$WATCH"; }
for fn in coord_inbox_write mtime_epoch is_own_worktree_dir own_worktree_dirs_for_scan \
          has_live_window_draining_brief worker_inbox_brief sideline_reason sidelined_worker_body \
          sideline_idle_pass sideline_wake_write_failed sideline_wake_slow_check sideline_wake_windows_sig sideline_wake_pass stranded_brief_queue_lines stranded_brief_body \
          stranded_brief_sweep_pass; do
    body="$(extract_fn "$fn")"
    [ -n "$body" ] || red "could not extract '$fn' from $WATCH — renamed?"
    eval "$body"
done
declare -A SIDELINE_WAKE_FAIL_LOGGED=() SIDELINE_WAKE_SLOW=() SIDELINE_WAKE_SLOW_OUT=() SIDELINE_WAKE_REFUSED=() STRANDED_BRIEF_LOGGED=()

# tmux as a function: one live iss-5 window with a settable activity time.
LIVE=1; ACTIVITY=0; OTHER=0
tmux() {
    case "$1" in
        list-windows) [ "$LIVE" = 1 ] && echo "iss-5"; [ "$OTHER" = 1 ] && echo "iss-9"; echo coordinator ;;
        list-panes)   echo 0 ;;
        display-message) echo "$ACTIVITY" ;;
    esac
}
BUSY=0
worker_pane_busy() { [ "$BUSY" = 1 ]; }
TRUST=0
worker_pane_trust_dialog() { [ "$TRUST" = 1 ]; }

cat > "$TEST_DIR/sideline-stub" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$TEST_DIR/sideline-stub.log"
touch "$WT/.swarm/sidelined"
STUB
cat > "$TEST_DIR/provision-stub" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$TEST_DIR/provision-stub.log"
[ -e "$TEST_DIR/provision-out" ] && cat "$TEST_DIR/provision-out" >&2
exit "\$(cat "$TEST_DIR/provision-rc")"
STUB
chmod +x "$TEST_DIR/sideline-stub" "$TEST_DIR/provision-stub"
SIDELINE_WORKER="$TEST_DIR/sideline-stub"
PROVISION_WORKER="$TEST_DIR/provision-stub"
WATCH_SIDELINE_SWEEP_SECS=60
inbox_notes() { find "$COORD_INBOX_DIR" -maxdepth 1 -name '*.md' 2>/dev/null | wc -l | tr -d ' '; }

WATCH_SIDELINE_SECS=0; ACTIVITY=1
sideline_idle_pass
[ ! -e "$TEST_DIR/sideline-stub.log" ] || red "WATCH_SIDELINE_SECS=0 must never sideline"
green "off by default (WATCH_SIDELINE_SECS=0)"

WATCH_SIDELINE_SECS=3600; ACTIVITY=$(( $(date +%s) - 600 ))
sideline_idle_pass
[ ! -e "$TEST_DIR/sideline-stub.log" ] || red "10 idle minutes is under the 60-minute threshold"
ACTIVITY=$(( $(date +%s) - 4000 )); BUSY=1
sideline_idle_pass
[ ! -e "$TEST_DIR/sideline-stub.log" ] || red "a mid-turn pane must not be sidelined"
BUSY=0; echo q > "$WT/.swarm/tasks/inbox/q.md"
sideline_idle_pass
[ ! -e "$TEST_DIR/sideline-stub.log" ] || red "a queued brief must block sidelining"
rm "$WT/.swarm/tasks/inbox/q.md"
green "not sidelined: under threshold, mid-turn, or brief queued"

sideline_idle_pass
grep -q "^5 $PROJECT_DIR --reason finished$" "$TEST_DIR/sideline-stub.log" || red "expected finished sideline: $(cat "$TEST_DIR/sideline-stub.log" 2>/dev/null)"
grep -q "watch.sideline .*issue=5 reason=finished" "$EVENTS_LOG" || red "watch.sideline not logged"
[ "$(inbox_notes)" -eq 0 ] || red "a finished worker needs no coordinator note"
green "idle 60+ min, nothing claimed -> sidelined as finished, no coordinator note"

rm -f "$WT/.swarm/sidelined" "$TEST_DIR/sideline-stub.log"
echo t > "$WT/.swarm/tasks/processing/t2.md"
printf -- '---\nkind: decision-needed\n---\nwhich way?\n' > "$WT/.swarm/tasks/outbox/m.md"
sideline_idle_pass
grep -q -- "--reason waiting$" "$TEST_DIR/sideline-stub.log" || red "expected waiting: $(cat "$TEST_DIR/sideline-stub.log")"
[ "$(inbox_notes)" -eq 1 ] || red "a mid-task sideline must write one coordinator note"
grep -q "requeue.sh 5" "$(find "$COORD_INBOX_DIR" -maxdepth 1 -name '*.md' | head -1)" || red "note should say how to resume"
rm -f "$WT/.swarm/tasks/outbox/m.md" "$WT/.swarm/tasks/processing/t2.md" "$COORD_INBOX_DIR"/*.md
green "mid-task with a decision-needed message -> waiting, coordinator note says how to resume"

# issue #950: a pane parked on the trust dialog is reported by name, not stalled.
rm -f "$WT/.swarm/sidelined" "$TEST_DIR/sideline-stub.log"
echo t > "$WT/.swarm/tasks/processing/t3.md"
TRUST=1
sideline_idle_pass
grep -q -- "--reason trust_dialog$" "$TEST_DIR/sideline-stub.log" || red "expected trust_dialog: $(cat "$TEST_DIR/sideline-stub.log")"
grep -q "watch.sideline .*issue=5 reason=trust_dialog" "$EVENTS_LOG" || red "watch.sideline reason=trust_dialog not logged"
[ "$(inbox_notes)" -eq 1 ] || red "a trust-dialog sideline must write one coordinator note"
grep -qi "trust this folder" "$(find "$COORD_INBOX_DIR" -maxdepth 1 -name '*.md' | head -1)" || red "note must name the trust dialog"
TRUST=0; rm -f "$WT/.swarm/tasks/processing/t3.md" "$COORD_INBOX_DIR"/*.md   # marker stays, as after the waiting case
green "pane on the trust dialog -> reason=trust_dialog, coordinator note names the dialog (#950)"

# Wake pass: marker present, window gone.
LIVE=0; : > "$EVENTS_LOG"
echo 0 > "$TEST_DIR/provision-rc"
sideline_wake_pass
[ ! -e "$TEST_DIR/provision-stub.log" ] || red "no queued brief -> no wake"
echo "fix the review nit" > "$WT/.swarm/tasks/inbox/20261012-130000-5.md"
backdate() { touch -d "@$(( $(date +%s) - 200 ))" "$1"; }
backdate "$WT/.swarm/tasks/inbox/20261012-130000-5.md"
stranded_brief_sweep_pass
[ "$(inbox_notes)" -eq 0 ] || red "stranded sweep must leave a sidelined worktree to the wake pass"
green "sidelined + queued brief is not reported as stranded"

echo 3 > "$TEST_DIR/provision-rc"
wakes() { grep -c -- "--wake 5 $PROJECT_DIR" "$TEST_DIR/provision-stub.log"; }
sideline_wake_pass; sideline_wake_pass; sideline_wake_pass
[ "$(wakes)" -eq 1 ] || red "cap refusal must back off, not retry each tick (#664): got $(wakes) attempts"
[ "$(inbox_notes)" -eq 0 ] || red "cap refusal is not worth a coordinator note"
green "cap refusal (exit 3): one attempt, quiet, no per-tick retry (#664)"

# Window set changed (a slot may have freed) -> retry immediately.
OTHER=1; sideline_wake_pass
[ "$(wakes)" -eq 2 ] || red "a changed iss-* window set must retry the wake, got $(wakes)"
green "window set changed -> retried"

# Backoff elapsed with no window change (host cap / stagger) -> retry.
OTHER=0; sideline_wake_pass
[ "$(wakes)" -eq 3 ] || red "window set going back is again a change, got $(wakes)"
sideline_wake_pass
[ "$(wakes)" -eq 3 ] || red "no change within backoff must not retry, got $(wakes)"
SIDELINE_WAKE_REFUSED[5]="$(( $(date +%s) - 1000 )) ${SIDELINE_WAKE_REFUSED[5]#* }"
sideline_wake_pass
[ "$(wakes)" -eq 4 ] || red "elapsed WATCH_WAKE_BACKOFF_SECS must retry, got $(wakes)"
green "backoff elapsed -> retried"
unset "SIDELINE_WAKE_REFUSED[5]"

# #758: short refusals (stagger/load) retry every tick, no backoff.
before="$(wakes)"
echo "cap.refused reason=spawn_stagger" > "$TEST_DIR/provision-out"
sideline_wake_pass; sideline_wake_pass
[ "$(wakes)" -eq $(( before + 2 )) ] || red "spawn_stagger must retry each tick, got $(( $(wakes) - before ))"
[ -z "${SIDELINE_WAKE_REFUSED[5]:-}" ] || red "spawn_stagger must not record a backoff"
echo "cap.refused reason=host_load" > "$TEST_DIR/provision-out"
sideline_wake_pass
[ "$(wakes)" -eq $(( before + 3 )) ] || red "host_load must retry each tick"
rm -f "$TEST_DIR/provision-out"
green "spawn_stagger / host_load refusals: retried next tick (#758)"

# #758: backoff state clears on a successful wake...
echo 3 > "$TEST_DIR/provision-rc"; echo "cap.refused reason=max_workers" > "$TEST_DIR/provision-out"
sideline_wake_pass
[ -n "${SIDELINE_WAKE_REFUSED[5]:-}" ] || red "max_workers refusal must record a backoff"
echo 0 > "$TEST_DIR/provision-rc"; rm -f "$TEST_DIR/provision-out"
SIDELINE_WAKE_REFUSED[5]="$(( $(date +%s) - 1000 )) ${SIDELINE_WAKE_REFUSED[5]#* }"
sideline_wake_pass
[ -z "${SIDELINE_WAKE_REFUSED[5]:-}" ] || red "successful wake must clear the backoff state"
green "backoff state cleared on successful wake (#758)"

# ...and when the sideline marker disappears.
echo 3 > "$TEST_DIR/provision-rc"; echo "cap.refused reason=max_workers" > "$TEST_DIR/provision-out"
sideline_wake_pass
[ -n "${SIDELINE_WAKE_REFUSED[5]:-}" ] || red "max_workers refusal must record a backoff"
mv "$WT/.swarm/sidelined" "$WT/.swarm/sidelined.off"
sideline_wake_pass
[ -z "${SIDELINE_WAKE_REFUSED[5]:-}" ] || red "marker removal must clear the backoff state"
mv "$WT/.swarm/sidelined.off" "$WT/.swarm/sidelined"
rm -f "$TEST_DIR/provision-out"
green "backoff state cleared on marker removal (#758)"
unset "SIDELINE_WAKE_REFUSED[5]"

echo 4 > "$TEST_DIR/provision-rc"
sideline_wake_pass; sideline_wake_pass
[ "$(inbox_notes)" -eq 1 ] || red "a real wake failure writes exactly one note, got $(inbox_notes)"
grep -q "watch.wake.error .*issue=5 rc=4" "$EVENTS_LOG" || red "watch.wake.error not logged"
rm -f "$COORD_INBOX_DIR"/*.md
green "other wake failures: one coordinator note per issue, deduped"

# issue #1304: exit 6 (slow start, pane alive) is not a failure.
LIVE=0; has_live_window_draining_brief() { [ "$LIVE" = 1 ]; }   # no window yet: the wake runs
BRIEF_Q="$(worker_inbox_brief "$WT")"; [ -n "$BRIEF_Q" ] || red "test needs a queued brief"
unset "SIDELINE_WAKE_FAIL_LOGGED[5]"
echo 6 > "$TEST_DIR/provision-rc"
sideline_wake_pass
[ "$(inbox_notes)" -eq 0 ] || red "rc=6 must not write a note at once"
grep -q "watch.wake.slow .*issue=5" "$EVENTS_LOG" || red "watch.wake.slow not logged"
LIVE=1   # the slow-starting window now exists
sideline_wake_pass   # brief still queued, within grace, pane alive
[ "$(inbox_notes)" -eq 0 ] || red "rc=6 inside the grace period must stay quiet"
mv "$BRIEF_Q" "$WT/.swarm/tasks/processing/"   # worker claims the brief
sideline_wake_pass
[ "$(inbox_notes)" -eq 0 ] || red "claimed brief must write no note"
[ -z "${SIDELINE_WAKE_SLOW[5]:-}" ] || red "claimed brief must clear the slow state"
green "rc=6 then claimed within grace: no note (#1304)"
[ ! -e "$WT/.swarm/sidelined" ] || red "claimed slow start with a live window must remove the sidelined marker"
green "claimed slow start clears the sidelined marker (#1304)"
mv "$WT/.swarm/tasks/processing/$(basename "$BRIEF_Q")" "$BRIEF_Q"; touch "$WT/.swarm/sidelined"
LIVE=0; sideline_wake_pass   # rc=6 again
LIVE=1; sideline_wake_pass   # alive, within grace
LIVE=0; sideline_wake_pass; sideline_wake_pass
[ "$(inbox_notes)" -eq 1 ] || red "rc=6 then pane death writes exactly one note, got $(inbox_notes)"
[ -e "$WT/.swarm/sidelined" ] || red "pane death must leave the sidelined marker for the wake retry"
rm -f "$COORD_INBOX_DIR"/*.md; unset "SIDELINE_WAKE_FAIL_LOGGED[5]"
green "rc=6 then pane dead: exactly one note, marker kept (#1304)"
LIVE=0; echo 6 > "$TEST_DIR/provision-rc"
sideline_wake_pass; LIVE=1
SIDELINE_WAKE_SLOW[5]="$(( $(date +%s) - 700 ))"$'\t'"${SIDELINE_WAKE_SLOW[5]#*$'\t'}"
sideline_wake_pass; sideline_wake_pass
[ "$(inbox_notes)" -eq 1 ] || red "rc=6 past the grace period writes exactly one note, got $(inbox_notes)"
[ -e "$WT/.swarm/sidelined" ] || red "grace expiry must leave the sidelined marker"
rm -f "$COORD_INBOX_DIR"/*.md; unset "SIDELINE_WAKE_FAIL_LOGGED[5]" "SIDELINE_WAKE_SLOW[5]"
green "rc=6 then grace expired: exactly one note, marker kept (#1304)"

# claimed, then the pane died: the brief is stranded in processing/ (one note); in done/ the worker finished (no note)
reset_slow() { rm -f "$COORD_INBOX_DIR"/*.md; unset "SIDELINE_WAKE_FAIL_LOGGED[5]" "SIDELINE_WAKE_SLOW[5]"; touch "$WT/.swarm/sidelined"
    for d in processing done; do [ ! -e "$WT/.swarm/tasks/$d/$(basename "$BRIEF_Q")" ] || mv "$WT/.swarm/tasks/$d/$(basename "$BRIEF_Q")" "$BRIEF_Q"; done; }
mkdir -p "$WT/.swarm/tasks/done"; echo 6 > "$TEST_DIR/provision-rc"
reset_slow; LIVE=0; sideline_wake_pass; LIVE=1; mv "$BRIEF_Q" "$WT/.swarm/tasks/processing/"
LIVE=0; sideline_wake_pass; sideline_wake_pass
[ "$(inbox_notes)" -eq 1 ] || red "claimed then pane dead, brief in processing/: exactly one note, got $(inbox_notes)"
grep -q "tasks/processing/" "$COORD_INBOX_DIR"/*.md || red "the note must say the brief is in processing/"
! grep -q "still in .*inbox/" "$COORD_INBOX_DIR"/*.md || red "the note must not claim the brief is in inbox/"
[ -e "$WT/.swarm/sidelined" ] || red "stranded brief: marker kept"
green "claimed then pane dead, brief in processing/: one note (#1304)"
reset_slow; LIVE=0; sideline_wake_pass; LIVE=1; mv "$BRIEF_Q" "$WT/.swarm/tasks/done/"
LIVE=0; sideline_wake_pass; sideline_wake_pass
[ "$(inbox_notes)" -eq 0 ] || red "claimed and finished (brief in done/): no note, got $(inbox_notes)"
[ -z "${SIDELINE_WAKE_SLOW[5]:-}" ] || red "finished brief must clear the slow state"
green "claimed and finished, brief in done/: no note (#1304)"

# a note already written, the retry exits 6, then the worker claims: marker gone, no second note, dedup cleared
reset_slow; echo 4 > "$TEST_DIR/provision-rc"; LIVE=0; sideline_wake_pass
[ "$(inbox_notes)" -eq 1 ] || red "setup: rc=4 writes one note, got $(inbox_notes)"
echo 6 > "$TEST_DIR/provision-rc"; sideline_wake_pass
[ -n "${SIDELINE_WAKE_SLOW[5]:-}" ] || red "rc=6 after a note must still be tracked"
LIVE=1; mv "$BRIEF_Q" "$WT/.swarm/tasks/processing/"; sideline_wake_pass
[ "$(inbox_notes)" -eq 1 ] || red "no second note for the same brief, got $(inbox_notes)"
[ ! -e "$WT/.swarm/sidelined" ] || red "claim after a note must remove the sidelined marker"
[ -z "${SIDELINE_WAKE_FAIL_LOGGED[5]:-}" ] || red "claim with a live window must clear the failure dedup"
green "note, retry exits 6, then claimed: marker gone, one note, dedup cleared (#1304)"

# claim arriving after the grace expired also clears the marker
reset_slow; LIVE=0; sideline_wake_pass; LIVE=1
SIDELINE_WAKE_SLOW[5]="$(( $(date +%s) - 700 ))"$'\t'"${SIDELINE_WAKE_SLOW[5]#*$'\t'}"
sideline_wake_pass; sideline_wake_pass
[ "$(inbox_notes)" -eq 1 ] || red "grace expiry: one note, got $(inbox_notes)"
mv "$BRIEF_Q" "$WT/.swarm/tasks/processing/"; sideline_wake_pass
[ ! -e "$WT/.swarm/sidelined" ] || red "late claim must remove the sidelined marker"
[ "$(inbox_notes)" -eq 1 ] || red "late claim writes no second note"
reset_slow; rm -f "$COORD_INBOX_DIR"/*.md
green "claim after grace expiry clears the marker (#1304)"

# two queued briefs: the worker claims the first (the one that triggered the wake) while the second waits
BRIEF_B="$WT/.swarm/tasks/inbox/zz second brief.md"; : > "$BRIEF_B"
echo 6 > "$TEST_DIR/provision-rc"; echo "slow-start-output" > "$TEST_DIR/provision-out"
LIVE=0; sideline_wake_pass; LIVE=1
mv "$BRIEF_Q" "$WT/.swarm/tasks/processing/"
SIDELINE_WAKE_SLOW[5]="$(( $(date +%s) - 700 ))"$'\t'"${SIDELINE_WAKE_SLOW[5]#*$'\t'}"
sideline_wake_pass; sideline_wake_pass
[ "$(inbox_notes)" -eq 0 ] || red "first brief claimed, second queued: no note expected, got $(inbox_notes)"
[ ! -e "$WT/.swarm/sidelined" ] || red "two-brief claimed start must remove the marker"
mv "$WT/.swarm/tasks/processing/$(basename "$BRIEF_Q")" "$BRIEF_Q"; rm -f "$BRIEF_B" "$TEST_DIR/provision-out"
green "two queued briefs, first claimed: no false note after grace (#1304)"

# the note keeps the wake output (and omits the section when there is none)
touch "$WT/.swarm/sidelined"; LIVE=0; echo "slow-start-output" > "$TEST_DIR/provision-out"
sideline_wake_pass; LIVE=0; sideline_wake_pass
grep -q "slow-start-output" "$COORD_INBOX_DIR"/*.md || red "note must carry the wake's last output"
rm -f "$COORD_INBOX_DIR"/*.md "$TEST_DIR/provision-out"; unset "SIDELINE_WAKE_FAIL_LOGGED[5]" "SIDELINE_WAKE_SLOW[5]"
sideline_wake_pass; LIVE=0; sideline_wake_pass
! grep -q "Last output" "$COORD_INBOX_DIR"/*.md || red "empty output must drop the Last output section"
rm -f "$COORD_INBOX_DIR"/*.md; unset "SIDELINE_WAKE_FAIL_LOGGED[5]" "SIDELINE_WAKE_SLOW[5]"
green "note carries wake output, section omitted when empty (#1304)"
eval "$(extract_fn has_live_window_draining_brief)"

echo 0 > "$TEST_DIR/provision-rc"
sideline_wake_pass
grep -q "watch.wake .*issue=5 result=ok" "$EVENTS_LOG" || red "successful wake not logged"
[ -z "${SIDELINE_WAKE_FAIL_LOGGED[5]:-}" ] || red "success should clear the failure dedup"
green "successful wake logged, failure dedup cleared"
