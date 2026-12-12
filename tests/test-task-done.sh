#!/usr/bin/env bash
#
# test-task-done.sh — Regression test for issue #451.
#
# scripts/task-done.sh is the worker's own mandatory "I'm done" step: it
# atomically empties .swarm/tasks/processing/<id>.md into done/ and writes
# the single authoritative done/<id>.{ok,err}.json. This suite covers:
#   1. Happy path: standalone invocation does both moves correctly.
#   2. Duplicate suppression: a second call (or a reconciler re-checking)
#      for the same task_id never overwrites the first record.
#   3. Interactive-worker flow: end-to-end through the REAL
#      worker-listener.sh (like test-shape-noop-detect.sh), with a stub
#      `claude` binary that calls task-done.sh itself mid-"session" before
#      exiting — proving the listener's own exit-triggered write becomes a
#      no-op once the worker already recorded the outcome, and that
#      processing/ is empty (the false-alarm half of #450 finding 3) well
#      before the dispatched process ever returns.
#   4. Check-correction: a provisional "ok" gets corrected to "err" when
#      an executed check later disagrees.
#   5. SWARM_WORKTREE_DIR precedence over cwd-dependent git rev-parse.
#   6. Honest-err preservation (issue #468): an explicit worker err must
#      never be silently upgraded to ok, whether no check is configured
#      (Test 7b) or a configured check PASSES (Test 7c).
#   7. Foreign/no-brief refusal (issue #484): task-done.sh refuses to
#      record an outcome for a task_id with no matching processing/
#      entry unless --force is given (Test 4, Test 9) — but NOT when
#      done/<id>.md proves this queue already claimed it, e.g. a
#      worker-listener.sh check-retry re-call (Test 10).
set -euo pipefail

# issue #484: this suite calls task-done.sh directly against its own
# fixture repo below, relying on cwd-based `git rev-parse` resolution.
# task-done.sh prefers $SWARM_WORKTREE_DIR unconditionally when set, so
# running this suite from inside a live worker session (which has that
# var exported for the whole session, pointing at the REAL worktree)
# would silently redirect every call below into that real queue instead
# of this fixture — the exact leak issue #484 reports. Don't inherit it.
unset SWARM_WORKTREE_DIR

green()  { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()    { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
heading(){ printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

command -v jq >/dev/null 2>&1 || red "jq required for outcome JSON validation"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TASK_DONE="$SCRIPT_DIR/../scripts/task-done.sh"
LISTENER="$SCRIPT_DIR/../scripts/worker-listener.sh"
[ -x "$TASK_DONE" ] || red "task-done.sh not executable: $TASK_DONE"
[ -x "$LISTENER" ] || red "worker-listener.sh not executable: $LISTENER"

TEST_DIR=$(mktemp -d -t task-done-XXXXXX)
LISTENER_PIDS=()
cleanup() {
    for pid in "${LISTENER_PIDS[@]:-}"; do
        [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
        [ -n "$pid" ] && wait "$pid" 2>/dev/null || true
    done
    if [ "${KEEP:-0}" = "1" ]; then
        yellow "KEEP=1: leaving $TEST_DIR for inspection"
    else
        rm -rf "$TEST_DIR"
    fi
}
trap cleanup EXIT

# issue #508: wait_for's polling budget scales with host contention. Sibling
# swarm worker containers on the same host can starve this suite's 0.5s
# polling past the old fixed 10s window (20 iterations) with nothing wrong
# in task-done.sh or worker-listener.sh themselves — a flaky false failure,
# not a real regression. Recomputed on every call (cheap: one read, one
# nproc, one awk) so it reacts to load that develops mid-suite, not just
# load present at startup. WAIT_FOR_SCALE overrides auto-detection (e.g. to
# force the contended path for manual testing); otherwise it's the 1-minute
# load average divided by CPU count, floored at 1x (identical to the old
# fixed budget on an idle host) and capped at 8x so a genuinely hung
# condition still fails in bounded time rather than hanging the suite.
wait_for_scale() {
    if [ -n "${WAIT_FOR_SCALE:-}" ]; then
        printf '%s' "$WAIT_FOR_SCALE"
        return
    fi
    local load cpus
    load=0
    [ -r /proc/loadavg ] && load=$(cut -d' ' -f1 /proc/loadavg)
    cpus=$(nproc 2>/dev/null) || cpus=1
    awk -v l="$load" -v c="$cpus" 'BEGIN {
        s = (c > 0) ? l / c : 1
        if (s < 1) s = 1
        if (s > 8) s = 8
        printf "%d", (s == int(s)) ? s : int(s) + 1
    }'
}

wait_for() {
    local desc="$1" cmd="$2" base_max=20 scale max
    scale=$(wait_for_scale)
    max=$(( base_max * scale ))
    for ((i=0; i<max; i++)); do
        if eval "$cmd"; then return 0; fi
        sleep 0.5
    done
    red "timeout waiting for: $desc (waited $((max / 2))s at ${scale}x scale)"
}

# ── Fixture: a bare git repo + one worktree, so `git rev-parse
# --show-toplevel` (task-done.sh's queue-root resolution) works. ──────────
cd "$TEST_DIR"
git init -q -b master repo
cd repo
git -c user.email=t@t -c user.name=t commit -q --allow-empty -m "initial"
mkdir -p .swarm/tasks/inbox .swarm/tasks/processing .swarm/tasks/done .swarm/tasks/status
green "fixture ready: $TEST_DIR/repo"

# ============================================================================
heading "Test 1 (happy path): moves the brief and writes the outcome record"
# ============================================================================
echo '## Task

Do something.' > .swarm/tasks/processing/t1.md

"$TASK_DONE" t1 ok >/dev/null

[ ! -e .swarm/tasks/processing/t1.md ] || red "t1: brief was not removed from processing/"
[ -f .swarm/tasks/done/t1.md ] || red "t1: brief was not moved into done/"
[ -f .swarm/tasks/done/t1.ok.json ] || red "t1: outcome record not written"
jq -e '.task_id == "t1" and .outcome == "ok" and .finished != null and .source == "task-done.sh"' \
    .swarm/tasks/done/t1.ok.json >/dev/null \
    || { cat .swarm/tasks/done/t1.ok.json; red "t1: outcome JSON missing expected fields"; }
green "processing/ emptied, brief archived to done/, done/t1.ok.json written with expected fields"

# ============================================================================
heading "Test 2 (duplicate suppression): a second call never overwrites the first"
# ============================================================================
FIRST_MTIME=$(stat -c %Y .swarm/tasks/done/t1.ok.json 2>/dev/null || stat -f %m .swarm/tasks/done/t1.ok.json)
sleep 1.1
"$TASK_DONE" t1 err "pretend failure" >/dev/null

[ ! -e .swarm/tasks/done/t1.err.json ] || red "t1: duplicate call created a second (err) record alongside the first"
SECOND_MTIME=$(stat -c %Y .swarm/tasks/done/t1.ok.json 2>/dev/null || stat -f %m .swarm/tasks/done/t1.ok.json)
[ "$FIRST_MTIME" = "$SECOND_MTIME" ] || red "t1: the existing ok.json was rewritten by a duplicate call"
jq -e '.outcome == "ok"' .swarm/tasks/done/t1.ok.json >/dev/null \
    || red "t1: outcome flipped from ok to err on a duplicate call"
green "second call for the same task_id is a no-op — original ok.json untouched, no err.json created"

# ============================================================================
heading "Test 3 (err outcome + reason): fields recorded correctly"
# ============================================================================
echo '## Task

Do something else.' > .swarm/tasks/processing/t2.md
"$TASK_DONE" t2 err "acceptance check never resolved" >/dev/null

[ ! -e .swarm/tasks/processing/t2.md ] || red "t2: brief was not removed from processing/"
jq -e '.outcome == "err" and .exit_code == 1 and (.reason == "acceptance check never resolved")' \
    .swarm/tasks/done/t2.err.json >/dev/null \
    || { cat .swarm/tasks/done/t2.err.json; red "t2: err outcome/reason not recorded correctly"; }
green "err outcome records exit_code=1 and the given reason"

# A [reason] starting with "-" must not be mistaken for an unknown flag
# (self-review finding on issue #484's own PR): flag parsing only looks at
# LEADING arguments, so this must still succeed once TASK_ID/OUTCOME are
# past.
echo '## Task

Do something else.' > .swarm/tasks/processing/t2b.md
"$TASK_DONE" t2b err "- tests failing: 3 of 12" >/dev/null
jq -e '.outcome == "err" and (.reason == "- tests failing: 3 of 12")' \
    .swarm/tasks/done/t2b.err.json >/dev/null \
    || { cat .swarm/tasks/done/t2b.err.json 2>/dev/null; red "t2b: a reason starting with '-' was mishandled as a flag"; }
green "a [reason] starting with '-' is not mistaken for an unknown flag"

# ============================================================================
heading "Test 4 (missing brief refused without --force, tolerated with it)"
# ============================================================================
"$TASK_DONE" t3 ok >/dev/null 2>&1 && red "t3: should have been refused — no processing/t3.md and no --force" || true
[ ! -e .swarm/tasks/done/t3.ok.json ] || red "t3: a refused call should not have written anything"
green "no processing/<id>.md and no --force: refused, nothing written (issue #484)"

"$TASK_DONE" --force t3 ok >/dev/null
jq -e '.task_id == "t3" and .outcome == "ok"' .swarm/tasks/done/t3.ok.json >/dev/null \
    || red "t3: --force outcome not written despite no processing/t3.md ever existing"
green "--force: no processing/<id>.md to move (already gone, or never existed) does not block the outcome write"

# ============================================================================
heading "Test 5 (usage errors): bad args exit non-zero without touching the queue"
# ============================================================================
"$TASK_DONE" >/dev/null 2>&1 && red "no args should fail" || true
"$TASK_DONE" t4 maybe >/dev/null 2>&1 && red "invalid outcome word should fail" || true
[ ! -e .swarm/tasks/done/t4.ok.json ] && [ ! -e .swarm/tasks/done/t4.err.json ] \
    || red "t4: a rejected invocation should not have written anything"
green "missing task_id / invalid outcome word both rejected, nothing written"

drop_v2() {
    local dir="$1" task_id="$2" body="$3"
    local tmp
    tmp=$(mktemp -p "$dir/.swarm/tasks/inbox" .tmp.XXXX.md)
    printf '%s\n' "$body" > "$tmp"
    mv "$tmp" "$dir/.swarm/tasks/inbox/$task_id.md"
}

# ============================================================================
heading "Test 6 (interactive-worker flow): worker calls task-done.sh mid-session"
# ============================================================================
# Stub `claude` CLI: on launch, writes a worker status file (the real
# worker.md convention — needed so write_outcome's #287 minimum-interaction
# floor doesn't flag this fixture run as a startup-failure noop, same as a
# real worker's status file always would) and calls task-done.sh itself
# (simulating the worker's own mandatory last step, prompts/worker.md
# § "Task completion"), THEN sleeps briefly before exiting — modeling the
# real gap between an interactive worker finishing its bookkeeping and a
# human eventually typing /quit. While it sleeps, processing/ must already
# be empty and a PROVISIONAL outcome record must already exist — well
# before dispatch_agent returns. Once the stub finally exits,
# worker-listener.sh's write_outcome() must ALWAYS still run and reconcile
# that provisional record into the final one (issue #451 self-review
# finding: skipping write_outcome entirely once a record exists would
# silently disable the executed-check gate and stop populating
# eval-log.jsonl for every future task).
mkdir -p "$TEST_DIR/bin"
cat > "$TEST_DIR/bin/claude" <<STUB
#!/usr/bin/env bash
mkdir -p .swarm/tasks/status
echo '{"task_id":"\$SWARM_TEST_TASK_ID","state":"done-no-pr","pr":null,"ts":"2026-01-01T00:00:00Z","note":"test"}' \\
    > ".swarm/tasks/status/\$SWARM_TEST_TASK_ID.json"
"$TASK_DONE" "\$SWARM_TEST_TASK_ID" ok >/dev/null
sleep 1
exit 0
STUB
chmod +x "$TEST_DIR/bin/claude"

WT="$TEST_DIR/wt-interactive"
git clone -q "$TEST_DIR/repo" "$WT"
mkdir -p "$WT/.swarm/tasks/inbox" "$WT/.swarm/tasks/processing" "$WT/.swarm/tasks/done" "$WT/.swarm/tasks/status" "$WT/home"

(
    cd "$WT" && env PATH="$TEST_DIR/bin:$PATH" WORKER_HEADLESS=1 \
        HOME="$WT/home" SWARM_TEST_TASK_ID=i1 WORKER_CHECK=0 \
        "$LISTENER" claude > listener.log 2>&1
) &
LISTENER_PIDS+=($!)
sleep 0.3

drop_v2 "$WT" "i1" '## Task

Do something.'

# The window this test exists to prove: task-done.sh runs and empties
# processing/ WHILE the stub is still sleeping (i.e. before
# dispatch_agent returns to the listener's main loop).
wait_for "i1 processing/ emptied by task-done.sh" \
    '[ -z "$(find "'"$WT"'/.swarm/tasks/processing" -maxdepth 1 -type f 2>/dev/null)" ]'
wait_for "i1 outcome recorded" '[ -f "'"$WT"'/.swarm/tasks/done/i1.ok.json" ]'
jq -e '.source == "task-done.sh"' "$WT/.swarm/tasks/done/i1.ok.json" >/dev/null \
    || red "i1: outcome record should be task-done.sh's provisional one at this point"
green "processing/ emptied and a provisional outcome recorded before the dispatched process even exited"

# Simulates a POST_OUTCOMES=1 sweep-swarm-outcomes.sh hook having already
# posted the provisional record the instant it appeared (self-review
# finding: it can share the SAME filename as the final record by design,
# unlike pre-#451's differently-named synthesized file — a stale
# `.posted` marker surviving reconciliation would silently prevent the
# real, fuller record from ever being announced).
touch "$WT/.swarm/tasks/done/i1.ok.json.posted"

# Now let the stub finish (it's mid-sleep) and let the listener's own
# post-dispatch write_outcome() run. No check was configured and outcome
# stays ok, so this reconciles the SAME file in place with the full
# listener-produced record (started/agent/model/etc — task-done.sh's
# provisional record never has these) rather than leaving the provisional
# one as final.
sleep 1.5
[ -f "$WT/.swarm/tasks/done/i1.ok.json" ] || red "i1: reconciled outcome missing"
[ ! -f "$WT/.swarm/tasks/done/i1.err.json" ] || red "i1: no err.json should exist — outcome never flipped"
jq -e '.outcome == "ok" and .started != null and .agent == "claude" and .reason == null' \
    "$WT/.swarm/tasks/done/i1.ok.json" >/dev/null \
    || { cat "$WT/.swarm/tasks/done/i1.ok.json"; red "i1: write_outcome should have reconciled the provisional record with full fields"; }
[ -f "$WT/.swarm/tasks/done/i1.md" ] || red "i1: brief was not archived to done/"
green "write_outcome always reconciles afterward — provisional record replaced with the full one, exactly one file"

[ ! -f "$WT/.swarm/tasks/done/i1.ok.json.posted" ] \
    || red "i1: the provisional record's .posted marker must be cleared on reconciliation, even same-level (ok->ok) — otherwise the real record never gets posted"
green ".posted marker cleared on reconciliation — a sweep hook gets a chance to announce the real record"

# ============================================================================
heading "Test 7 (check-correction): a failing check flips a provisional ok to err (issue #451 self-review finding)"
# ============================================================================
# The regression this specifically guards: task-done.sh's provisional "ok"
# must NOT be the final word when an acceptance check is configured and
# later fails. Stub claude calls task-done.sh with ok, same as Test 6; the
# worktree's .swarm/check.sh always fails, and WORKER_CHECK_RETRY=0 so the
# retry-once dispatch doesn't mask this with a second attempt.
WT2="$TEST_DIR/wt-check-correction"
git clone -q "$TEST_DIR/repo" "$WT2"
mkdir -p "$WT2/.swarm/tasks/inbox" "$WT2/.swarm/tasks/processing" "$WT2/.swarm/tasks/done" "$WT2/.swarm/tasks/status" "$WT2/home"
cat > "$WT2/.swarm/check.sh" <<'CHECK'
#!/usr/bin/env bash
echo "simulated acceptance check failure"
exit 1
CHECK
chmod +x "$WT2/.swarm/check.sh"

(
    cd "$WT2" && env PATH="$TEST_DIR/bin:$PATH" WORKER_HEADLESS=1 \
        HOME="$WT2/home" SWARM_TEST_TASK_ID=i2 WORKER_CHECK=1 WORKER_CHECK_RETRY=0 \
        "$LISTENER" claude > listener.log 2>&1
) &
LISTENER_PIDS+=($!)
sleep 0.3

drop_v2 "$WT2" "i2" '## Task

Do something.'

wait_for "i2 provisional ok recorded" '[ -f "'"$WT2"'/.swarm/tasks/done/i2.ok.json" ]'
green "task-done.sh recorded a provisional ok before the check ever ran"

wait_for "i2 corrected to err once the check fails" '[ -f "'"$WT2"'/.swarm/tasks/done/i2.err.json" ]'
[ ! -f "$WT2/.swarm/tasks/done/i2.ok.json" ] \
    || red "i2: the stale provisional ok.json should have been removed once the check corrected the outcome"
jq -e '.outcome == "err" and .check_exit == 1 and (.check_output_tail | test("simulated acceptance check failure"))' \
    "$WT2/.swarm/tasks/done/i2.err.json" >/dev/null \
    || { cat "$WT2/.swarm/tasks/done/i2.err.json"; red "i2: corrected record should carry the real check_exit/check_output_tail"; }
green "a failing executed check corrects a provisional ok to err — exactly one file survives, carrying the real check result"

if [ -f "$WT2/.swarm/eval-log.jsonl" ]; then
    grep -q '"task_id":"i2"' "$WT2/.swarm/eval-log.jsonl" \
        || red "i2: eval-log.jsonl should have gained a row for the reconciled task"
    green "eval-log.jsonl still gains a row (append_eval_log runs as part of the always-on write_outcome pass)"
fi

# ============================================================================
heading "Test 7b (honest err, no check configured): a worker's genuine failure must NOT be silently flipped to ok (self-review BLOCK finding)"
# ============================================================================
# The regression this specifically guards: write_outcome() derived
# TASK_OUTCOME purely from $rc (the dispatched CLI process's own exit
# code) and $CHECK_EXIT — never consulting a pre-existing task-done.sh
# record at all. A claude/gemini/codex process almost always exits 0
# regardless of whether the AGENT itself believes the task failed, so for
# any project with NO acceptance check configured, an honest
# `task-done.sh <id> err "<reason>"` declaration got silently deleted and
# replaced with a wrong "ok" the moment write_outcome's always-on
# reconciliation pass ran — corrupting the record, not just duplicating
# it. Stub claude here calls task-done.sh with err (not ok) and WORKER_CHECK=0.
WT3="$TEST_DIR/wt-honest-err"
git clone -q "$TEST_DIR/repo" "$WT3"
mkdir -p "$WT3/.swarm/tasks/inbox" "$WT3/.swarm/tasks/processing" "$WT3/.swarm/tasks/done" "$WT3/.swarm/tasks/status" "$WT3/home"

cat > "$TEST_DIR/bin/claude-err-stub" <<STUB
#!/usr/bin/env bash
"$TASK_DONE" "\$SWARM_TEST_TASK_ID" err "the task genuinely could not be completed" >/dev/null
sleep 1
exit 0
STUB
chmod +x "$TEST_DIR/bin/claude-err-stub"
ln -sf "$TEST_DIR/bin/claude-err-stub" "$TEST_DIR/bin/claude"

(
    cd "$WT3" && env PATH="$TEST_DIR/bin:$PATH" WORKER_HEADLESS=1 \
        HOME="$WT3/home" SWARM_TEST_TASK_ID=i3 WORKER_CHECK=0 \
        "$LISTENER" claude > listener.log 2>&1
) &
LISTENER_PIDS+=($!)
sleep 0.3

drop_v2 "$WT3" "i3" '## Task

Do something.'

wait_for "i3 provisional err recorded" '[ -f "'"$WT3"'/.swarm/tasks/done/i3.err.json" ]'
green "task-done.sh recorded the worker's honest err declaration"

sleep 1.5
[ -f "$WT3/.swarm/tasks/done/i3.err.json" ] \
    || red "i3: the worker's honest err declaration must survive reconciliation — no check exists to say otherwise"
[ ! -f "$WT3/.swarm/tasks/done/i3.ok.json" ] \
    || red "i3: CORRUPTED — a genuine failure was silently recorded as ok because no check was configured"
jq -e '.outcome == "err" and (.reason | test("the task genuinely could not be completed"))' \
    "$WT3/.swarm/tasks/done/i3.err.json" >/dev/null \
    || { cat "$WT3/.swarm/tasks/done/i3.err.json"; red "i3: reconciled record should stay err and carry the worker's own reason forward"; }
green "no check configured: the worker's own err declaration is trusted, not silently overwritten by the process's bare exit code"

# ============================================================================
heading "Test 7c (honest err, PASSING check configured): a passing check must NOT silently erase an explicit worker err (issue #468, mirrors Test 7b)"
# ============================================================================
# The regression this specifically guards: write_outcome()'s honest-err
# guard used to be gated on "no check configured" ([ -z "${CHECK_EXIT:-}" ]),
# on the theory that an executed check is always the stronger signal. True
# when the check FAILS, but not when it PASSES — a check that exits 0 on a
# tree the worker never actually touched (it gave up before delivering
# anything) proves nothing, yet the old guard let that passing check
# silently flip an explicit `task-done.sh <id> err` into `outcome: ok,
# reason: null`, and the stale-file cleanup deleted the worker's err.json
# with no trace left. Same claude-err-stub as Test 7b (calls task-done.sh
# with err), but WT4's .swarm/check.sh always PASSES and WORKER_CHECK=1 —
# the direction Test 7b's no-check fixture doesn't cover.
WT4="$TEST_DIR/wt-honest-err-passing-check"
git clone -q "$TEST_DIR/repo" "$WT4"
mkdir -p "$WT4/.swarm/tasks/inbox" "$WT4/.swarm/tasks/processing" "$WT4/.swarm/tasks/done" "$WT4/.swarm/tasks/status" "$WT4/home"
cat > "$WT4/.swarm/check.sh" <<'CHECK'
#!/usr/bin/env bash
echo "simulated acceptance check pass (trivial: nothing to verify on an untouched tree)"
exit 0
CHECK
chmod +x "$WT4/.swarm/check.sh"

(
    cd "$WT4" && env PATH="$TEST_DIR/bin:$PATH" WORKER_HEADLESS=1 \
        HOME="$WT4/home" SWARM_TEST_TASK_ID=i4 WORKER_CHECK=1 WORKER_CHECK_RETRY=0 \
        "$LISTENER" claude > listener.log 2>&1
) &
LISTENER_PIDS+=($!)
sleep 0.3

drop_v2 "$WT4" "i4" '## Task

Do something.'

wait_for "i4 provisional err recorded" '[ -f "'"$WT4"'/.swarm/tasks/done/i4.err.json" ]'
green "task-done.sh recorded the worker's honest err declaration"

sleep 1.5
[ -f "$WT4/.swarm/tasks/done/i4.err.json" ] \
    || red "i4: the worker's honest err declaration must survive reconciliation even though the configured check PASSED"
[ ! -f "$WT4/.swarm/tasks/done/i4.ok.json" ] \
    || red "i4: CORRUPTED — a passing check silently erased the worker's explicit err and upgraded it to ok"
jq -e '.outcome == "err" and .check_exit == 0 and (.reason | test("the task genuinely could not be completed"))' \
    "$WT4/.swarm/tasks/done/i4.err.json" >/dev/null \
    || { cat "$WT4/.swarm/tasks/done/i4.err.json"; red "i4: reconciled record should stay err (carrying the worker's own reason) even with check_exit == 0"; }
grep -q "OVERRIDE: acceptance check passed" "$WT4/listener.log" \
    || red "i4: expected a loud OVERRIDE line in the listener's own log when a passing check disagreed with the worker's err"
green "passing check configured: the worker's own err declaration is trusted, not silently overwritten by a check that proves nothing on an untouched tree"

# ============================================================================
heading "Test 8 (SWARM_WORKTREE_DIR): the correct worktree is used even when cwd points elsewhere (self-review finding)"
# ============================================================================
# The regression this guards: task-done.sh's queue-root resolution used to
# be `git rev-parse --show-toplevel` alone — cwd-dependent. A worker that
# `cd`s into a scratch clone mid-task (to inspect a dependency, test
# something, etc.) and calls task-done.sh from there without cd'ing back
# would silently write its completion record into that OTHER repo instead
# of its real worktree — no error, indistinguishable from having simply
# forgotten the call. worker-listener.sh now exports SWARM_WORKTREE_DIR
# (its own cwd, captured once at listener startup, immune to whatever the
# dispatched agent later does with its own cwd) — task-done.sh must prefer
# it over `git rev-parse` whenever it's set.
SCRATCH="$TEST_DIR/scratch-clone"
git clone -q "$TEST_DIR/repo" "$SCRATCH"

( cd "$SCRATCH" && SWARM_WORKTREE_DIR="$TEST_DIR/repo" "$TASK_DONE" --force t5 ok >/dev/null )

[ -f "$TEST_DIR/repo/.swarm/tasks/done/t5.ok.json" ] \
    || red "t5: outcome should have landed in the real worktree named by \$SWARM_WORKTREE_DIR"
[ ! -e "$SCRATCH/.swarm/tasks/done/t5.ok.json" ] \
    || red "t5: outcome should NOT have landed in the scratch clone (cwd) — \$SWARM_WORKTREE_DIR was ignored"
green "SWARM_WORKTREE_DIR set: record lands in the real worktree, not whatever repo cwd happens to point at"

rm -f "$TEST_DIR/repo/.swarm/tasks/done/t5.ok.json"
( cd "$SCRATCH" && "$TASK_DONE" --force t5 ok >/dev/null )
[ -f "$SCRATCH/.swarm/tasks/done/t5.ok.json" ] \
    || red "t5: without \$SWARM_WORKTREE_DIR, should fall back to git rev-parse (cwd's own repo)"
green "SWARM_WORKTREE_DIR unset: falls back to git rev-parse --show-toplevel (cwd) unchanged, for callers not dispatched by worker-listener.sh"

# ============================================================================
heading "Test 9 (wrong task_id self-correction): recovers from a mis-derived id instead of producing a second record (issue #451 self-review finding)"
# ============================================================================
# The regression this guards: a worker that mis-derives its own task_id
# (#370's documented drift — a status file written under one name next to
# a processing/ brief actually claimed under another) would otherwise
# write its completion record under a name nothing else recognizes,
# leaving the REAL brief stuck in processing/ (the SWARM_BRIEF_ORPHANED
# false alarm persists for it) and setting up worker-listener.sh's own
# later, CORRECTLY-id'd write to produce a SECOND completion record for
# the same task — the exact duplicate this whole issue removes.
rm -f .swarm/tasks/processing/*.md .swarm/tasks/done/*.json .swarm/tasks/done/*.md 2>/dev/null || true
echo '## Task

Do something.' > .swarm/tasks/processing/20260906-230823-517.md

"$TASK_DONE" issue-517 ok >/dev/null

[ ! -e .swarm/tasks/processing/20260906-230823-517.md ] \
    || red "issue-517: the real brief should have been recognized and moved despite the wrong task_id argument"
[ -f .swarm/tasks/done/20260906-230823-517.md ] \
    || red "issue-517: the real brief should be archived under ITS OWN (correct) name"
[ -f .swarm/tasks/done/20260906-230823-517.ok.json ] \
    || red "issue-517: outcome should be recorded under the recovered, correct task_id"
[ ! -e .swarm/tasks/done/issue-517.ok.json ] \
    || red "issue-517: no record should exist under the WRONG task_id that was passed in — that's the duplicate this test guards against"
jq -e '.task_id == "20260906-230823-517"' .swarm/tasks/done/20260906-230823-517.ok.json >/dev/null \
    || { cat .swarm/tasks/done/20260906-230823-517.ok.json; red "issue-517: recorded task_id field should be the recovered one, not the wrong argument"; }
green "wrong task_id + exactly one real brief in processing/ -> self-corrects to the real one, exactly one record, no duplicate"

# Ambiguous case (more than one file in processing/, or none at all)
# must NOT guess — no self-correction is possible, and with no brief to
# recover, issue #484's refusal now applies (same gate as Test 4): refused
# without --force, proceeds under the given task_id with it.
rm -f .swarm/tasks/processing/*.md .swarm/tasks/done/*.json .swarm/tasks/done/*.md 2>/dev/null || true
"$TASK_DONE" totally-unrelated-id ok >/dev/null 2>&1 \
    && red "totally-unrelated-id: should have been refused — processing/ empty, nothing to self-correct to, no --force" || true
[ ! -e .swarm/tasks/done/totally-unrelated-id.ok.json ] \
    || red "totally-unrelated-id: a refused call should not have written anything"
green "processing/ genuinely empty (nothing to recover from), no --force -> refused (issue #484)"

"$TASK_DONE" --force totally-unrelated-id ok >/dev/null
[ -f .swarm/tasks/done/totally-unrelated-id.ok.json ] \
    || red "totally-unrelated-id: --force should proceed under the given task_id unchanged (no self-correction possible)"
green "--force: processing/ genuinely empty -> proceeds under the given task_id, same as before this fix"

# ============================================================================
heading "Test 10 (check-retry, no --force): attempt 2's call is not refused just because attempt 1 already moved the brief (self-review BLOCK finding on this PR)"
# ============================================================================
# Mirrors worker-listener.sh's real check-retry path (~line 1037): attempt 1
# calls task-done.sh (moving the brief to done/<id>.md, same as Test 1), the
# check fails, and the listener archives attempt 1's outcome JSON to
# *.attempt1.json specifically so a second call isn't duplicate-suppressed.
# By attempt 2, processing/<id>.md is gone for a legitimate reason (already
# claimed and moved by THIS queue), not a confused caller — issue #484's
# refusal must not fire here without --force.
rm -f .swarm/tasks/processing/*.md .swarm/tasks/done/*.json .swarm/tasks/done/*.md 2>/dev/null || true
echo '## Task

Do something retryable.' > .swarm/tasks/processing/t10.md

"$TASK_DONE" t10 err "attempt 1 failed the check" >/dev/null
[ -f .swarm/tasks/done/t10.md ] || red "t10: attempt 1 should have moved the brief into done/"
mv .swarm/tasks/done/t10.err.json .swarm/tasks/done/t10.err.attempt1.json

"$TASK_DONE" t10 ok >/dev/null \
    || red "t10: attempt 2 was refused even though done/t10.md proves this queue already claimed it — no --force should be needed"
[ -f .swarm/tasks/done/t10.ok.json ] \
    || red "t10: attempt 2's outcome record was not written"
jq -e '.outcome == "ok"' .swarm/tasks/done/t10.ok.json >/dev/null \
    || { cat .swarm/tasks/done/t10.ok.json; red "t10: attempt 2's outcome should be the retry's ok, not attempt 1's archived err"; }
[ -f .swarm/tasks/done/t10.err.attempt1.json ] \
    || red "t10: attempt 1's archived record should be left alone, not touched by attempt 2"
green "a retried check-fail call finds done/<id>.md and proceeds without --force, same as before this fix"

# ============================================================================
heading "Test 11 (issue #1142): started/duration filled from claim time; err without reason gets one"
# ============================================================================
printf '# Fix thing\n' > .swarm/tasks/processing/t11.md
sleep 2.1
"$TASK_DONE" t11 ok >/dev/null
jq -e '.started != null and (.duration_seconds >= 2) and (.duration_seconds < 60) and .reason == null' \
    .swarm/tasks/done/t11.ok.json >/dev/null \
    || { cat .swarm/tasks/done/t11.ok.json; red "t11: started/duration_seconds not filled from the claim time"; }
printf '# Broken\n' > .swarm/tasks/processing/t11b.md
printf '{"state":"blocked","note":"needs a decision"}\n' > .swarm/tasks/status/t11b.json
"$TASK_DONE" t11b err >/dev/null
jq -e '.reason == "needs a decision" and .started != null' .swarm/tasks/done/t11b.err.json >/dev/null \
    || { cat .swarm/tasks/done/t11b.err.json; red "t11b: err without a reason should take the status note"; }
printf '# Broken\n' > .swarm/tasks/processing/t11c.md
"$TASK_DONE" t11c err >/dev/null
jq -e '.reason == "worker reported err without a reason"' .swarm/tasks/done/t11c.err.json >/dev/null \
    || { cat .swarm/tasks/done/t11c.err.json; red "t11c: err with no reason and no status file needs a default reason"; }
green "started/duration from claim time; err reason from status note or default"

# ============================================================================
heading "All task-done.sh tests passed"
# ============================================================================
green "happy path, duplicate suppression, err+reason, missing-brief refusal + --force, usage errors, interactive-worker flow, check-correction, honest-err-no-check preservation, honest-err-passing-check preservation, SWARM_WORKTREE_DIR precedence, wrong-task_id self-correction, check-retry re-call after brief already moved"
echo ""
yellow "Run with KEEP=1 to leave $TEST_DIR for inspection."
