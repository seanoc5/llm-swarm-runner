#!/usr/bin/env bash
# Behavioral test for issue #1185: run_post_merge_hook starts an executable
# <project>/.swarm/post-merge.sh DETACHED with the PR number, returns at once,
# logs merge.post_hook_started / merge.post_hook rc=X, drops an inbox note on a
# non-zero rc, and never fails the merge.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../scripts/swarm-merge.sh"
fail() { printf '\033[31m✗ %s\033[0m\n' "$*"; exit 1; }
ok()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
D="$TMP/proj"; mkdir -p "$D/.swarm"
EVENTS_LOG="$D/.swarm/events.log"
log_event() { printf '%s  %-15s %s\n' "$(date -u +%FT%TZ)" "$1" "${*:2}" >> "$EVENTS_LOG"; }
{ echo 'c_red()   { printf "%s" "$1"; }'; echo 'c_amber() { printf "%s" "$1"; }'
  sed -n '/^run_post_merge_hook() {/,/^}/p' "$SCRIPT"; } > "$TMP/fn.sh"
. "$TMP/fn.sh"

# Wait (bounded, 10s) for the detached wrapper's end event for the Nth run.
wait_end() {
  local n="$1" i
  for i in $(seq 100); do
    [ "$(grep -c ' merge.post_hook ' "$EVENTS_LOG" 2>/dev/null || true)" -ge "$n" ] && return 0
    sleep 0.1
  done
  fail "detached hook never logged merge.post_hook (run $n); log: $(cat "$D/.swarm/post-merge.log" 2>&1)"
}

out="$(run_post_merge_hook "$D" 7 2>&1)" || fail "no hook must return 0"
[ -z "$out" ] || fail "no hook must be silent, got: $out"
ok "no hook: silent no-op"

printf '#!/usr/bin/env bash\necho "args=$1 cwd=$(pwd)" > "%s/ran"\n' "$TMP" > "$D/.swarm/post-merge.sh"
out="$(run_post_merge_hook "$D" 7 2>&1)"
[ ! -e "$TMP/ran" ] || fail "non-executable hook ran"
echo "$out" | grep -q 'not executable' || fail "non-executable hook not reported"
ok "non-executable hook is skipped with a warning"

chmod +x "$D/.swarm/post-merge.sh"
out="$(run_post_merge_hook "$D" 7 2>&1)"
echo "$out" | grep -q "post-merge.log" || fail "log location not printed: $out"
grep -q 'merge.post_hook_started pr=7' "$EVENTS_LOG" || fail "start event not logged"
wait_end 1
grep -q "args=7 cwd=$D" "$TMP/ran" || fail "hook not run with PR number from the checkout"
grep -q 'merge.post_hook  *pr=7 rc=0' "$EVENTS_LOG" || fail "rc=0 end event missing: $(cat "$EVENTS_LOG")"
[ ! -d "$D/.swarm/coord-inbox" ] || [ -z "$(ls "$D/.swarm/coord-inbox")" ] || fail "success must not write an inbox note"
ok "success: runs from the checkout with PR number, logs start + rc=0, no inbox note"

printf '#!/usr/bin/env bash\nexit 3\n' > "$D/.swarm/post-merge.sh"
rc=0; run_post_merge_hook "$D" 8 >/dev/null 2>&1 || rc=$?
[ "$rc" = 0 ] || fail "failing hook must not fail the merge (rc=$rc)"
wait_end 2
grep -q 'merge.post_hook  *pr=8 rc=3' "$EVENTS_LOG" || fail "rc=3 not logged"
grep -q 'rc=3' "$D"/.swarm/coord-inbox/*post_hook_failed* || fail "failure inbox note missing"
ok "failing hook: rc logged, inbox note written, merge status unchanged"

# The merge must return before a slow hook finishes (detached).
printf '#!/usr/bin/env bash\nsleep 5\n' > "$D/.swarm/post-merge.sh"
start=$SECONDS
SWARM_POST_MERGE_TIMEOUT_SECS=1 run_post_merge_hook "$D" 9 >/dev/null 2>&1
[ $((SECONDS - start)) -lt 1 ] || fail "run_post_merge_hook blocked on the hook"
ok "slow hook: function returns immediately"
wait_end 3
grep -q 'merge.post_hook  *pr=9 rc=124' "$EVENTS_LOG" || fail "timeout rc=124 not logged"
grep -q 'timed out' "$D"/.swarm/coord-inbox/*post_hook_failed* || fail "timeout not reported in inbox note"
ok "hanging hook is killed at the timeout and reported"

grep -q 'run_post_merge_hook "\$MAIN_WT" "\$PR_NUM"' "$SCRIPT" || fail "hook not wired after the [ff] success"
ff_ln=$(grep -n 'echo "\[ff\] \$FF_MSG"' "$SCRIPT" | head -1 | cut -d: -f1)
hk_ln=$(grep -n 'run_post_merge_hook "\$MAIN_WT"' "$SCRIPT" | head -1 | cut -d: -f1)
[ "$hk_ln" -gt "$ff_ln" ] || fail "hook must run after the ff message"
ok "hook is wired inside the ff-success branch"

# Serialization: two back-to-back merges never run their hooks at once, and the
# second still runs (waits) with the newer PR number.
SER="$TMP/ser"; : > "$SER"
cat > "$D/.swarm/post-merge.sh" <<HOOK
#!/usr/bin/env bash
echo "start \$1" >> "$SER"; sleep 1; echo "end \$1" >> "$SER"
HOOK
run_post_merge_hook "$D" 21 >/dev/null 2>&1; sleep 0.3  # let 21 take the lock first (detached starts race)
run_post_merge_hook "$D" 22 >/dev/null 2>&1
wait_end 5   # runs so far: 7, 8, 9 + these two
[ "$(tr '\n' ' ' < "$SER")" = "start 21 end 21 start 22 end 22 " ] || fail "hooks overlapped or reordered: $(tr '\n' ' ' < "$SER")"
grep -q 'merge.post_hook  *pr=22 rc=0' "$EVENTS_LOG" || fail "second queued hook did not run to rc=0"
ok "back-to-back hooks are serialized: the second waits, then runs"

# No lock-wait timeout: three back-to-back merges with a hook slower than the
# per-run limit's half all run, in order (the third waits ~3s behind two 1.5s
# runs, longer than the 2s limit an old limit-sized wait would allow).
: > "$SER"
cat > "$D/.swarm/post-merge.sh" <<HOOK
#!/usr/bin/env bash
echo "start \$1" >> "$SER"; sleep 1.5; echo "end \$1" >> "$SER"
HOOK
for n in 31 32 33; do SWARM_POST_MERGE_TIMEOUT_SECS=2 run_post_merge_hook "$D" $n >/dev/null 2>&1; sleep 0.3; done
wait_end 8   # 5 earlier runs + these three
[ "$(tr '\n' ' ' < "$SER")" = "start 31 end 31 start 32 end 32 start 33 end 33 " ] || fail "queued hooks dropped or reordered: $(tr '\n' ' ' < "$SER")"
grep -q 'merge.post_hook  *pr=33 rc=0' "$EVENTS_LOG" || fail "third queued hook did not run to rc=0"
! grep -q 'rc=75' "$EVENTS_LOG" || fail "a queued hook was dropped with rc=75"
ok "three back-to-back hooks all run in order; no lock-wait timeout"

# The hook must not inherit the lock fd: a hook that leaves a background process
# behind (sleep 300 &) must not hold the flock and block the next refresh.
BGPID="$TMP/bgpid"
cat > "$D/.swarm/post-merge.sh" <<HOOK
#!/usr/bin/env bash
sleep 300 >/dev/null 2>&1 &
echo \$! > "$BGPID"
HOOK
run_post_merge_hook "$D" 41 >/dev/null 2>&1
wait_end 9
trap 'kill "$(cat "$BGPID" 2>/dev/null)" 2>/dev/null; rm -rf "$TMP"' EXIT
kill -0 "$(cat "$BGPID")" 2>/dev/null || fail "test setup: background sleep not running"
printf '#!/usr/bin/env bash\necho "ran $1" >> "%s/after"\n' "$TMP" > "$D/.swarm/post-merge.sh"
run_post_merge_hook "$D" 42 >/dev/null 2>&1
wait_end 10
grep -q 'ran 42' "$TMP/after" || fail "next hook blocked behind a leaked lock fd"
grep -q 'merge.post_hook  *pr=42 rc=0' "$EVENTS_LOG" || fail "next hook did not finish rc=0"
ok "a hook's leftover background process does not hold the lock"
