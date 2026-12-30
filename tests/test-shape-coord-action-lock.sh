#!/usr/bin/env bash
#
# test-shape-coord-action-lock.sh — issue #766 (ADR 0006 §3):
#   A. two concurrent swarm-merge.sh runs on one PR merge it exactly once
#      (one gh pr merge call AND one merge.done event)
#   B. a head that moved between the gates and the merge is refused
#   C. a normal single merge still merges (and takes no lock beyond the call)
#   D. provision-worker.sh refuses a duplicate dispatch for a live worker,
#      but still re-provisions after a crash (no window)
#   E. requeue.sh refuses a byte-identical brief that is already pending
#   E2. requeue.sh dispatch-lock timeout exits 7, not the duplicate code 5
#   H. --auto-low/--auto-medium refuse when the action lock is unavailable
#   J. --expect-head refuses a stale SHA (early and under the lock), fails closed
# gh/tmux/docker are stubbed on PATH.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"  # #1130
green()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()     { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
heading() { printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# merge-ci-gate.sh (failed-check gate) is tested in test-merge-ci-gate.sh; this suite's gh stub has no statusCheckRollup.
export SWARM_MERGE_TEST_HOOKS=1 MERGE_CI_GATE_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fixtures/merge-ci-gate-pass.sh"
# issue #731: this test is about other gates — stub the risk floor (Gate 1b) to "rating is fine".
export RISK_FLOOR_SCRIPT="$SCRIPT_DIR/fixtures/risk-floor-ok.sh"
ROOT="$SCRIPT_DIR/.."
TEST_DIR=$(mktemp -d -t shape-coord-action-lock-XXXXXX)
trap '[ "${KEEP:-0}" = 1 ] || rm -rf "$TEST_DIR"' EXIT
mkdir -p "$TEST_DIR/bin"

# ---- stubs ------------------------------------------------------------
cat > "$TEST_DIR/bin/gh" <<STUB
#!/usr/bin/env bash
S="$TEST_DIR/state"; mkdir -p "\$S"
case "\${1:-} \${2:-}" in
  "api repos/{owner}/{repo}/issues/600") echo true; exit 0 ;;
  "pr view")
    if [ -e "\$S/merged" ]; then st=MERGED; else st=OPEN; fi
    head=aaa1111
    if [ -e "\$S/merged-other-head" ]; then st=MERGED; head=bbb2222; fi
    case "\$*" in *"--jq .headRefOid"*) [ -e "\$S/fail-jq-read" ] && exit 1; echo aaa1111; exit 0 ;; esac
    # the re-read under the action lock asks for exactly "state,headRefOid"
    if [ "\$*" = "pr view 600 --json state,headRefOid" ]; then
      [ -e "\$S/fail-reread" ] && exit 1
      if [ -e "\$S/move-head" ]; then head=bbb2222; fi
      if [ -e "\$S/empty-head-reread" ]; then head=""; fi
      if [ -e "\$S/reread-merged-other" ]; then st=MERGED; head=bbb2222; fi
    fi
    body=""; [ -e "\$S/body-low" ] && body="<!-- BLIND_MERGE_RISK: low -->"
    [ -e "\$S/body-coord-banner" ] && body="\\n> ⛔ **COORDINATOR HOLD** x\\nbody"
    [ -e "\$S/body-reason-review" ] && body="<!-- SWARM_DRAFT_REASON: lint-failing sha=aaa1111 -->\\nbody"
    [ -e "\$S/body-reason-stale" ] && body="<!-- SWARM_DRAFT_REASON: ci-pending sha=0ld0000 -->\\nbody"
    [ -e "\$S/body-reason-ci" ] && body="<!-- SWARM_DRAFT_REASON: ci-pending sha=aaa1111 -->\\nbody"
    # issue #612: hold labels. state/hold-label = on the PR from the start;
    # state/late-label = appears only on the labels-only re-read under the lock.
    labels="[]"; [ -e "\$S/hold-label" ] && labels='[{"name":"swarm-hold:ci"}]'
    if [ "\$*" = "pr view 600 --json labels" ] && [ -e "\$S/fail-labels" ]; then exit 1; fi
    if [ "\$*" = "pr view 600 --json labels" ] && [ -e "\$S/late-label" ]; then labels='[{"name":"swarm-hold:coordinator"}]'; fi
    printf '{"state":"%s","mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefName":"fix/issue-600","title":"t","closingIssuesReferences":[],"body":"%s","isDraft":false,"reviewDecision":"","baseRefName":"master","headRefOid":"%s","labels":%s}\n' "\$st" "\$body" "\$head" "\$labels"
    exit 0 ;;
  "pr merge")
    sleep 1
    echo "\$\$" >> "\$S/merge-calls"
    echo "\$*" >> "\$S/merge-args"
    touch "\$S/merged"; exit 0 ;;
  "pr edit")
    echo "\$*" >> "\$S/edit-calls"
    case "\$*" in *--remove-label*) [ -e "\$S/edit-fails" ] && exit 1; rm -f "\$S/hold-label" ;; esac
    exit 0 ;;
  "pr list") echo "[]"; exit 0 ;;
  "issue view")
    case "\$*" in *comments*) echo '{"comments":[]}' ;; *) echo "FAKE issue body" ;; esac; exit 0 ;;
esac
exit 0
STUB
cat > "$TEST_DIR/bin/tmux" <<STUB
#!/usr/bin/env bash
case "\${1:-}" in
  has-session) exit 0 ;;
  list-panes) echo 0 ;;
  new-window) sleep 1; echo "\$6" >> "$TEST_DIR/windows" ;;   # window exists once spawned
  list-windows) cat "$TEST_DIR/windows" 2>/dev/null ;;
esac
exit 0
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_DIR/bin/docker"
chmod +x "$TEST_DIR"/bin/*
export PATH="$TEST_DIR/bin:$PATH"

# ---- merge tests --------------------------------------------------------
REPO="$TEST_DIR/main/proj"; mkdir -p "$REPO"
git -C "$REPO" init -q -b master
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git clone -q --bare "$REPO" "$TEST_DIR/merge-origin.git"
git -C "$REPO" remote add origin "$TEST_DIR/merge-origin.git"
git -C "$REPO" push -q origin master:fix/issue-600
git -C "$REPO" fetch -q origin
export COORD_ACTIONS_LOCK="$TEST_DIR/coord-actions.lock"
MERGE="$ROOT/scripts/swarm-merge.sh"
reset() { rm -rf "$TEST_DIR/state"; rm -f "$REPO/.swarm/events.log"; git -C "$REPO" push -q -f origin master:fix/issue-600; }
merges() { [ -f "$TEST_DIR/state/merge-calls" ] && wc -l < "$TEST_DIR/state/merge-calls" || echo 0; }
done_events() { grep -c "merge\.done" "$REPO/.swarm/events.log" 2>/dev/null || true; }

heading "C: normal merge still merges"
reset
( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/c.log" 2>&1 ) || red "normal merge failed: $(cat "$TEST_DIR/c.log")"
[ "$(merges)" = 1 ] || red "expected 1 merge call, got $(merges)"
green "single merge: one gh pr merge call"

heading "A: two concurrent merges of one PR merge once"
reset
( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/a1.log" 2>&1 ) & p1=$!
( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/a2.log" 2>&1 ) & p2=$!
rc1=0; rc2=0; wait $p1 || rc1=$?; wait $p2 || rc2=$?
[ "$(merges)" = 1 ] || red "expected exactly 1 merge call, got $(merges) (rc $rc1/$rc2)
$(cat "$TEST_DIR/a1.log" "$TEST_DIR/a2.log")"
[ "$(done_events)" = 1 ] || red "expected exactly 1 merge.done event, got $(done_events): $(cat "$REPO/.swarm/events.log" 2>/dev/null)"
green "two concurrent merges -> $(merges) gh pr merge call (rc $rc1/$rc2)"

heading "B: head moved between gates and merge is refused"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/move-head"
rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/b.log" 2>&1 ) || rc=$?
[ "$rc" != 0 ] || red "merge should have been refused"
grep -q 'head moved' "$TEST_DIR/b.log" || red "no head-moved message: $(cat "$TEST_DIR/b.log")"
[ "$(merges)" = 0 ] || red "gh pr merge was called despite the moved head"
green "moved head refused, nothing merged"

heading "J: --expect-head (issue #775)"
reset
rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill --expect-head bbb2222 >"$TEST_DIR/j1.log" 2>&1 ) || rc=$?
[ "$rc" = 1 ] || red "stale --expect-head should exit 1, got $rc: $(cat "$TEST_DIR/j1.log")"
grep -q 'not the approved bbb2222' "$TEST_DIR/j1.log" || red "no stale-head message: $(cat "$TEST_DIR/j1.log")"
[ "$(merges)" = 0 ] || red "merged despite a stale --expect-head"
green "J1: stale --expect-head refused, nothing merged"
reset
( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill --expect-head AAA1111 >"$TEST_DIR/j2.log" 2>&1 ) || red "matching --expect-head (uppercase prefix) failed: $(cat "$TEST_DIR/j2.log")"
[ "$(merges)" = 1 ] || red "matching --expect-head expected 1 merge, got $(merges)"
green "J2: matching --expect-head merges"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/move-head"
rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill --expect-head aaa1111 >"$TEST_DIR/j3.log" 2>&1 ) || rc=$?
[ "$rc" = 1 ] || red "push between the early read and the lock should exit 1, got $rc"
grep -q 'at merge time, not the approved aaa1111' "$TEST_DIR/j3.log" || red "no under-lock message: $(cat "$TEST_DIR/j3.log")"
[ "$(merges)" = 0 ] || red "merged though the head moved after the early check"
green "J3: head moved after approval check, caught under the lock"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/fail-reread"
rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill --expect-head aaa1111 >"$TEST_DIR/j4.log" 2>&1 ) || rc=$?
[ "$rc" = 1 ] && [ "$(merges)" = 0 ] || red "unreadable head under the lock must fail closed (rc $rc): $(cat "$TEST_DIR/j4.log")"
green "J4: unreadable re-read with --expect-head fails closed"
rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill --expect-head zz >"$TEST_DIR/j5.log" 2>&1 ) || rc=$?
[ "$rc" = 2 ] || red "bad --expect-head value should exit 2, got $rc"
green "J5: malformed --expect-head is a usage error"
for bad in "" ; do
  rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill --expect-head "$bad" >"$TEST_DIR/j6.log" 2>&1 ) || rc=$?
  [ "$rc" = 2 ] || red "empty --expect-head must exit 2, got $rc"
done
rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill --expect-head= >"$TEST_DIR/j6.log" 2>&1 ) || rc=$?
[ "$rc" = 2 ] || red "--expect-head= must exit 2, got $rc"
[ "$(merges)" = 0 ] || red "merged with an empty --expect-head"
green "J6: empty --expect-head is a usage error, not a silent no-op"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/merged-other-head"
rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill --expect-head aaa1111 >"$TEST_DIR/j7.log" 2>&1 ) || rc=$?
[ "$rc" = 0 ] || red "already-merged PR at another head should exit 0 (nothing to refuse), got $rc: $(cat "$TEST_DIR/j7.log")"
grep -q "already MERGED, at head bbb2222 rather than the approved aaa1111" "$TEST_DIR/j7.log" || red "no already-merged message: $(cat "$TEST_DIR/j7.log")"
! grep -q "Nothing merged" "$TEST_DIR/j7.log" || red "claimed Nothing merged for an already-merged PR"
[ "$(merges)" = 0 ] || red "called gh pr merge on an already-merged PR"
green "J7: already-merged PR at another head -> one warning, exit 0, no merge call"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/empty-head-reread"
rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill --expect-head aaa1111 >"$TEST_DIR/j8.log" 2>&1 ) || rc=$?
[ "$rc" = 1 ] && [ "$(merges)" = 0 ] || red "empty re-read (rc 0) under the lock must fail closed (rc $rc): $(cat "$TEST_DIR/j8.log")"
grep -q "unreadable at merge time" "$TEST_DIR/j8.log" || red "no unreadable message: $(cat "$TEST_DIR/j8.log")"
green "J8: empty head re-read fails closed"
# The early fallback read (--jq .headRefOid) must FAIL here, else MATCH_SHA is
# already set before the lock and the under-lock pin never runs.
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/fail-jq-read"
( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill --expect-head aaa1111 >"$TEST_DIR/j9.log" 2>&1 ) || red "merge failed: $(cat "$TEST_DIR/j9.log")"
grep -q "could not read PR #600's head commit" "$TEST_DIR/j9.log" || red "J9 did not exercise the failed fallback read: $(cat "$TEST_DIR/j9.log")"
grep -q -- "--match-head-commit aaa1111" "$TEST_DIR/state/merge-args" || red "merge not pinned to the re-read head: $(cat "$TEST_DIR/state/merge-args")"
green "J9: fallback read failed -> merge call pinned to the head re-read under the lock"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/reread-merged-other"
rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill --expect-head aaa1111 >"$TEST_DIR/j10.log" 2>&1 ) || rc=$?
[ "$rc" = 0 ] || red "J10: merged-under-lock at another head should exit 0, got $rc: $(cat "$TEST_DIR/j10.log")"
grep -q "this run merges nothing" "$TEST_DIR/j10.log" || red "J10: no under-lock MERGED warning: $(cat "$TEST_DIR/j10.log")"
[ "$(grep -c "merged by another actor while this merge waited" "$TEST_DIR/j10.log")" = 1 ] || red "J10: expected exactly one under-lock warning: $(cat "$TEST_DIR/j10.log")"
grep -q "it merged at head bbb2222, not the approved aaa1111" "$TEST_DIR/j10.log" || red "J10: no other-head warning: $(cat "$TEST_DIR/j10.log")"
[ "$(merges)" = 0 ] || red "J10: called gh pr merge though the PR merged under the lock"
green "J10: early read OPEN, under-lock read MERGED at another head -> one warning, no merge call"

# --auto-low path: fake ci-wait.sh that, like the real one, follows a head that
# arrives during the wait and reports the NEWEST commit as verified-head.
cat > "$TEST_DIR/ci-wait-stub.sh" <<'STUB'
#!/usr/bin/env bash
echo "verified-head=${FAKE_VERIFIED_HEAD:-aaa1111}"
exit 0
STUB
chmod +x "$TEST_DIR/ci-wait-stub.sh"
auto() { ( cd "$REPO" && SWARM_MERGE_TEST_HOOKS=1 CI_WAIT_SCRIPT="$TEST_DIR/ci-wait-stub.sh" timeout 30 "$MERGE" 600 --no-kill --auto-low "$@" >"$TEST_DIR/auto.log" 2>&1 ); }

heading "B2: --auto-low, head moved during the CI wait (CI verified the new head) is refused"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/body-low" "$TEST_DIR/state/move-head"
rc=0; FAKE_VERIFIED_HEAD=bbb2222 auto || rc=$?
[ "$rc" != 0 ] || red "auto-low merge should have been refused: $(cat "$TEST_DIR/auto.log")"
grep -q 'gates read aaa1111' "$TEST_DIR/auto.log" || red "no moved-since-gates message: $(cat "$TEST_DIR/auto.log")"
[ "$(merges)" = 0 ] || red "gh pr merge was called despite the head moving during the CI wait"
green "auto-low: head that moved during CI wait refused, nothing merged"

heading "B3: --auto-low with a stable head still merges (control for B2)"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/body-low"
auto || red "stable-head auto-low merge failed: $(cat "$TEST_DIR/auto.log")"
[ "$(merges)" = 1 ] || red "expected 1 merge call, got $(merges)"
green "auto-low: stable head merges"

heading "F: re-read under the lock fails: --auto-low refuses, plain merge proceeds"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/body-low" "$TEST_DIR/state/fail-reread"
rc=0; auto || rc=$?
[ "$rc" != 0 ] || red "auto-low should refuse when the re-read fails"
grep -q 're-read under the action lock failed' "$TEST_DIR/auto.log" || red "no reread-failed message: $(cat "$TEST_DIR/auto.log")"
[ "$(merges)" = 0 ] || red "auto-low merged despite a failed re-read"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/fail-reread"
( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/f.log" 2>&1 ) || red "plain merge should proceed on a failed re-read: $(cat "$TEST_DIR/f.log")"
[ "$(merges)" = 1 ] || red "plain merge expected 1 call, got $(merges)"
green "failed re-read: auto-low refused, plain merge continues"

heading "G: lock timeout refuses, names swarm-merge.sh, never says exit 5 / Retry"
reset
( exec 9>"$COORD_ACTIONS_LOCK"; flock 9; sleep 8 ) & holder=$!
sleep 1
rc=0; ( cd "$REPO" && COORD_ACTIONS_LOCK_TIMEOUT_SECS=1 timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/g.log" 2>&1 ) || rc=$?
kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
[ "$rc" = 1 ] || red "lock timeout should exit 1, got $rc: $(cat "$TEST_DIR/g.log")"
grep -q 'not provision-worker.sh' "$TEST_DIR/g.log" || red "timeout message does not name its script: $(cat "$TEST_DIR/g.log")"
grep -q 'Retry' "$TEST_DIR/g.log" && red "timeout message still says Retry"
[ "$(merges)" = 0 ] || red "merged despite the lock timeout"
green "lock timeout: exit 1, script named, nothing merged"

# ---- dispatch tests -----------------------------------------------------
PROJECT_DIR="$TEST_DIR/proj"; mkdir -p "$PROJECT_DIR/.swarm"
git -C "$PROJECT_DIR" init -q -b master
git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git clone -q --bare "$PROJECT_DIR" "$TEST_DIR/origin.git"
git -C "$PROJECT_DIR" remote add origin "$TEST_DIR/origin.git"
git -C "$PROJECT_DIR" fetch -q origin
export HOST_STATE_DIR="$TEST_DIR/host-state" LLM_SWARM_DIR="$TEST_DIR/sandbox"
mkdir -p "$LLM_SWARM_DIR/scripts" "$HOST_STATE_DIR"
cp "$ROOT/sandbox.sh" "$LLM_SWARM_DIR/"
cp "$ROOT"/scripts/{_load-env.sh,_window-flags.sh,_swarm-dir.sh,provision-worker.sh,requeue.sh} "$LLM_SWARM_DIR/scripts/"
off=(HOST_MAX_LOAD1=0 HOST_MIN_MEM_AVAIL_MB=0 HOST_SPAWN_STAGGER_SECS=0 PROVISION_SPAWN_CHECK_SECS=0 BRIEF_LINT=0)
prov() { set +e; ( cd "$PROJECT_DIR" && env "${off[@]}" bash "$LLM_SWARM_DIR/scripts/provision-worker.sh" "$@" >"$TEST_DIR/prov.log" 2>&1 ); local rc=$?; set -e; echo "$rc"; }
inbox_count() { find "$TEST_DIR" -path "*wt-issue-$1/.swarm/tasks/inbox/*.md" | wc -l; }

heading "D: duplicate provision refused for a live worker; crash recovery still works"
[ "$(prov 31)" = 0 ] || red "first provision failed: $(cat "$TEST_DIR/prov.log")"
[ "$(inbox_count 31)" = 1 ] || red "expected 1 brief after first provision"
grep -qx iss-31 "$TEST_DIR/windows" || red "stub tmux should list iss-31 after the spawn"
rc=$(prov 31)
[ "$rc" = 5 ] || red "duplicate provision should exit 5, got $rc: $(cat "$TEST_DIR/prov.log")"
[ "$(inbox_count 31)" = 1 ] || red "duplicate provision queued a second brief"
green "second provision of a live issue: exit 5, still one brief"
rm -f "$TEST_DIR/windows"                       # window gone (crash)
rc=$(prov 31)
[ "$rc" = 0 ] || red "re-provision after crash should still work, rc=$rc: $(cat "$TEST_DIR/prov.log")"
green "no live window: re-provision allowed (stale brief salvaged)"

heading "D2: two simultaneous first provisions of one issue queue one brief"
rm -f "$TEST_DIR/windows"
( set +e; ( cd "$PROJECT_DIR" && env "${off[@]}" bash "$LLM_SWARM_DIR/scripts/provision-worker.sh" 32 >"$TEST_DIR/p1.log" 2>&1 ); echo $? >"$TEST_DIR/p1.rc" ) &
( set +e; ( cd "$PROJECT_DIR" && env "${off[@]}" bash "$LLM_SWARM_DIR/scripts/provision-worker.sh" 32 >"$TEST_DIR/p2.log" 2>&1 ); echo $? >"$TEST_DIR/p2.rc" ) &
wait
rcs="$(sort "$TEST_DIR/p1.rc" "$TEST_DIR/p2.rc" | tr '\n' ' ')"
[ "$rcs" = "0 5 " ] || red "expected one success and one duplicate refusal, got: $rcs
$(cat "$TEST_DIR/p1.log" "$TEST_DIR/p2.log")"
[ "$(inbox_count 32)" = 1 ] || red "expected exactly 1 brief, got $(inbox_count 32)"
[ "$(grep -c iss-32 "$TEST_DIR/windows")" = 1 ] || red "expected exactly one spawned window"
green "concurrent provisions: one spawned, one refused (exit 5), one brief"

heading "D3: dispatch-lock timeout exits 7 (not 5) and says so"
WT33="$(dirname "$(find "$TEST_DIR" -maxdepth 3 -type d -name wt-issue-31 | head -1)")/wt-issue-33"
( exec 9>"$(dirname "$WT33")/.dispatch-wt-issue-33.lock"; flock 9; sleep 6 ) & holder=$!
sleep 1
rc=$(set +e; ( cd "$PROJECT_DIR" && env "${off[@]}" PROVISION_DISPATCH_LOCK_TIMEOUT_SECS=1 bash "$LLM_SWARM_DIR/scripts/provision-worker.sh" 33 >"$TEST_DIR/prov.log" 2>&1 ); echo $?)
kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
[ "$rc" = 7 ] || red "dispatch-lock timeout should exit 7, got $rc: $(cat "$TEST_DIR/prov.log")"
grep -q 'not exit 5' "$TEST_DIR/prov.log" || red "timeout message does not distinguish exit 5"
[ "$(inbox_count 33)" = 0 ] || red "a brief was queued despite the lock timeout"
green "dispatch-lock timeout: exit 7, nothing queued"

heading "E: requeue.sh refuses an identical pending brief"
WT="$(find "$TEST_DIR" -maxdepth 3 -type d -name wt-issue-31 | head -1)"
echo "please also handle X" > "$TEST_DIR/brief.md"
( cd "$PROJECT_DIR" && bash "$LLM_SWARM_DIR/scripts/requeue.sh" "$WT" "$TEST_DIR/brief.md" >/dev/null 2>&1 ) || red "first requeue failed"
n1=$(find "$WT/.swarm/tasks/inbox" -name '*.md' | wc -l)
rc=0; ( cd "$PROJECT_DIR" && bash "$LLM_SWARM_DIR/scripts/requeue.sh" "$WT" "$TEST_DIR/brief.md" >/dev/null 2>&1 ) || rc=$?
[ "$rc" = 5 ] || red "duplicate requeue should exit 5, got $rc"
[ "$(find "$WT/.swarm/tasks/inbox" -name '*.md' | wc -l)" = "$n1" ] || red "duplicate requeue added a file"
green "identical second requeue: exit 5, inbox unchanged"
echo "different" > "$TEST_DIR/brief2.md"
( cd "$PROJECT_DIR" && bash "$LLM_SWARM_DIR/scripts/requeue.sh" "$WT" "$TEST_DIR/brief2.md" >/dev/null 2>&1 ) || red "a different brief should still queue"
green "a different brief still queues"

heading "E2: requeue.sh dispatch-lock timeout exits 7 (not 5) and says so"
echo "third brief" > "$TEST_DIR/brief3.md"
n2=$(find "$WT/.swarm/tasks/inbox" -name '*.md' | wc -l)
( exec 9>"$(dirname "$WT")/.dispatch-$(basename "$WT").lock"; flock 9; sleep 6 ) & holder=$!
sleep 1
rc=0; ( cd "$PROJECT_DIR" && PROVISION_DISPATCH_LOCK_TIMEOUT_SECS=1 bash "$LLM_SWARM_DIR/scripts/requeue.sh" "$WT" "$TEST_DIR/brief3.md" >"$TEST_DIR/e2.log" 2>&1 ) || rc=$?
kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
[ "$rc" = 7 ] || red "requeue lock timeout should exit 7, got $rc: $(cat "$TEST_DIR/e2.log")"
grep -q 'not exit 5' "$TEST_DIR/e2.log" || red "requeue timeout message does not distinguish exit 5: $(cat "$TEST_DIR/e2.log")"
grep -q 'Retry' "$TEST_DIR/e2.log" && red "requeue timeout message still says Retry"
[ "$(find "$WT/.swarm/tasks/inbox" -name '*.md' | wc -l)" = "$n2" ] || red "a brief was queued despite the lock timeout"
green "requeue lock timeout: exit 7, nothing queued"

heading "H: action lock unavailable: --auto-low refuses, plain merge proceeds"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/body-low"
printf x > "$TEST_DIR/not-a-dir"                     # lock path under a regular file: unopenable
rc=0; COORD_ACTIONS_LOCK="$TEST_DIR/not-a-dir/coord.lock" auto || rc=$?
[ "$rc" != 0 ] || red "auto-low should refuse without the action lock: $(cat "$TEST_DIR/auto.log")"
grep -q 'action lock unavailable' "$TEST_DIR/auto.log" || red "no lock-unavailable message: $(cat "$TEST_DIR/auto.log")"
[ "$(merges)" = 0 ] || red "auto-low merged without the action lock"
reset
( cd "$REPO" && COORD_ACTIONS_LOCK="$TEST_DIR/not-a-dir/coord.lock" timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/h.log" 2>&1 ) || red "plain merge should proceed without the lock: $(cat "$TEST_DIR/h.log")"
[ "$(merges)" = 1 ] || red "plain merge expected 1 call, got $(merges)"
green "no action lock: auto-low refused, plain merge continues with the warning"

heading "K (issue #612): swarm-hold* label refuses every merge path; lifting it merges"
FAKE_CIW="$ROOT/tests/fixtures/ci-wait-fake.sh"
plain_hold() { ( cd "$REPO" && SWARM_MERGE_TEST_HOOKS=1 CI_WAIT_SCRIPT="$FAKE_CIW" FAKE_CI_WAIT_LOG="$TEST_DIR/ciw.log" timeout 30 "$MERGE" 600 --no-kill "$@" >"$TEST_DIR/hold.log" 2>&1 ); }
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/hold-label"
rc=0; ( cd "$REPO" && SWARM_MERGE_TEST_HOOKS=1 CI_WAIT_SCRIPT="$FAKE_CIW" FAKE_CI_WAIT_MODE=red timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/k1.log" 2>&1 ) || rc=$?
[ "$rc" = 1 ] || red "K1: plain merge of a held PR should exit 1, got $rc: $(cat "$TEST_DIR/k1.log")"
grep -q 'carries a hold label (swarm-hold:ci)' "$TEST_DIR/k1.log" || red "K1: refusal must name the label: $(cat "$TEST_DIR/k1.log")"
[ "$(merges)" = 0 ] || red "K1: merged a held PR"
green "K1: plain swarm-merge refuses a held PR and names the label"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/hold-label" "$TEST_DIR/state/body-low"
rc=0; auto || rc=$?
[ "$rc" != 0 ] || red "K2: --auto-low should refuse a held PR: $(cat "$TEST_DIR/auto.log")"
grep -q 'carries a hold label' "$TEST_DIR/auto.log" || red "K2: no hold-label refusal: $(cat "$TEST_DIR/auto.log")"
[ "$(merges)" = 0 ] || red "K2: --auto-low merged a held PR"
green "K2: --auto-low refuses a held PR"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/hold-label" "$TEST_DIR/state/body-coord-banner"
rc=0; auto || rc=$?
[ "$rc" != 0 ] || red "K2b: --auto-low should refuse a held PR carrying a COORDINATOR HOLD banner: $(cat "$TEST_DIR/auto.log")"
grep -q 'carries a hold label' "$TEST_DIR/auto.log" || red "K2b: refused, but not for the hold label: $(cat "$TEST_DIR/auto.log")"
[ "$(merges)" = 0 ] || red "K2b: --auto-low merged a bannered held PR"
green "K2b: --auto-low refuses a held PR with a coordinator banner"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/late-label"
rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/k3.log" 2>&1 ) || rc=$?
[ "$rc" = 1 ] || red "K3: a hold placed during the gates should exit 1, got $rc: $(cat "$TEST_DIR/k3.log")"
grep -q 'put on hold' "$TEST_DIR/k3.log" || red "K3: no under-lock hold message: $(cat "$TEST_DIR/k3.log")"
[ "$(merges)" = 0 ] || red "K3: merged though a hold landed before the lock"
green "K3: a hold that lands after the early read is caught under the lock"
reset
( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/k4.log" 2>&1 ) || red "K4: unlabelled PR must still merge: $(cat "$TEST_DIR/k4.log")"
[ "$(merges)" = 1 ] || red "K4: expected 1 merge, got $(merges)"
green "K4: no label, no refusal"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/fail-labels"
rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/k5.log" 2>&1 ) || rc=$?
[ "$rc" = 1 ] && [ "$(merges)" = 0 ] || red "K5: unreadable labels under the lock must fail closed (rc $rc): $(cat "$TEST_DIR/k5.log")"
grep -q "could not re-read" "$TEST_DIR/k5.log" || red "K5: no unreadable-labels message: $(cat "$TEST_DIR/k5.log")"
green "K5: unreadable label re-read under the lock fails closed"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/fail-reread" "$TEST_DIR/state/late-label"
rc=0; ( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/k6.log" 2>&1 ) || rc=$?
[ "$rc" = 1 ] && [ "$(merges)" = 0 ] || red "K6: a late hold with a failed head/state re-read must refuse (rc $rc, merges $(merges)): $(cat "$TEST_DIR/k6.log")"
grep -q 'put on hold' "$TEST_DIR/k6.log" || red "K6: no under-lock hold message: $(cat "$TEST_DIR/k6.log")"
green "K6: a hold added after the early check is caught even when the head/state re-read fails"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/fail-reread"
( cd "$REPO" && timeout 30 "$MERGE" 600 --no-kill >"$TEST_DIR/k7.log" 2>&1 ) || red "K7: failed re-read with no hold must still merge (plain): $(cat "$TEST_DIR/k7.log")"
[ "$(merges)" = 1 ] || red "K7: expected 1 merge, got $(merges)"
green "K7: failed head/state re-read, no hold: plain merge still proceeds"

heading "L (issue #989): a lone swarm-hold:ci clears itself at merge time when CI is verified green on the same head"
: > "$TEST_DIR/ciw.log"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/hold-label" "$TEST_DIR/state/body-reason-ci"
FAKE_CI_WAIT_MODE=green plain_hold || red "L1: green CI on the same head must clear the label and merge: $(cat "$TEST_DIR/hold.log")"
[ "$(merges)" = 1 ] || red "L1: expected 1 merge, got $(merges)"
grep -q -- '--remove-label swarm-hold:ci' "$TEST_DIR/state/edit-calls" || red "L1: label was not removed"
grep -q 'result=ci-hold-cleared' "$REPO/.swarm/events.log" || red "L1: no ci-hold-cleared gate event"
green "L1: green on the same head (ci-pending banner, the PR #987 shape): label cleared, merged"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/hold-label"
FAKE_CI_WAIT_MODE=green plain_hold || red "L2: bannerless lone label (the PR #988 shape) must clear and merge: $(cat "$TEST_DIR/hold.log")"
[ "$(merges)" = 1 ] || red "L2: expected 1 merge, got $(merges)"
green "L2: bannerless lone label with green CI: cleared, merged"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/hold-label"
rc=0; FAKE_CI_WAIT_MODE=red plain_hold || rc=$?
[ "$rc" = 1 ] && [ "$(merges)" = 0 ] || red "L3: red/pending CI must keep the refusal (rc $rc): $(cat "$TEST_DIR/hold.log")"
[ ! -e "$TEST_DIR/state/edit-calls" ] || red "L3: label touched although CI was not green"
green "L3: CI not green: refused, label untouched"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/hold-label"
rc=0; FAKE_CI_WAIT_MODE=other-head plain_hold || rc=$?
[ "$rc" = 1 ] && [ "$(merges)" = 0 ] || red "L4: CI verified a different head must refuse (rc $rc): $(cat "$TEST_DIR/hold.log")"
[ ! -e "$TEST_DIR/state/edit-calls" ] || red "L4: label touched on a head mismatch"
green "L4: ci-wait verified another head: refused, label untouched"
for v in body-coord-banner body-reason-review body-reason-stale; do
  reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/hold-label" "$TEST_DIR/state/$v"; : > "$TEST_DIR/ciw.log"
  rc=0; FAKE_CI_WAIT_MODE=green plain_hold || rc=$?
  [ "$rc" = 1 ] && [ "$(merges)" = 0 ] || red "L5 ($v): a non-CI-timing hold must keep refusing (rc $rc): $(cat "$TEST_DIR/hold.log")"
  [ ! -s "$TEST_DIR/ciw.log" ] || red "L5 ($v): ci-wait ran although the hold is not CI timing"
  [ ! -e "$TEST_DIR/state/edit-calls" ] || red "L5 ($v): label touched"
done
green "L5: COORDINATOR HOLD banner, a lint-failing banner or a ci-pending banner for an older commit: refused without even checking CI"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/hold-label" "$TEST_DIR/state/edit-fails"
rc=0; FAKE_CI_WAIT_MODE=green plain_hold || rc=$?
[ "$rc" = 1 ] && [ "$(merges)" = 0 ] || red "L6: a failed label removal must refuse (rc $rc): $(cat "$TEST_DIR/hold.log")"
green "L6: label removal fails: refused"
reset; mkdir -p "$TEST_DIR/state"; touch "$TEST_DIR/state/hold-label" "$TEST_DIR/state/body-low"
rc=0; auto || rc=$?
[ "$rc" != 0 ] && [ "$(merges)" = 0 ] || red "L7: --auto-low must not auto-clear a lone swarm-hold:ci even with green CI (rc $rc): $(cat "$TEST_DIR/auto.log")"
[ ! -e "$TEST_DIR/state/edit-calls" ] || red "L7: --auto-low touched the label"
grep -q 'carries a hold label' "$TEST_DIR/auto.log" || red "L7: refused, but not for the hold label: $(cat "$TEST_DIR/auto.log")"
green "L7: --auto-low never auto-clears the hold label (attended merges only)"
