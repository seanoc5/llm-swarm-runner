#!/usr/bin/env bash
#
# test-watcher-oob-merge.sh — Non-LLM shape test for coordinator-watch.sh's
# oob_merge_alert_pass (issue #1203): a PR merged into the default branch
# without swarm-merge.sh (no `merge.done pr=<N>` event) or worker-merge.sh (no
# SWARM_WORKER_MERGE audit comment) raises one urgent coord-inbox note and one
# Needs-you item; merges the scripts made stay silent.
#
# gh is stubbed: `gh pr list` prints $PR_FIXTURE verbatim, already in the
# tab-separated shape the pass's --jq produces:
#   number url base head mergeSha mergedAt mergedBy title
# `gh pr view <N>` prints "true" when N is listed in $WORKER_PRS (the
# SWARM_WORKER_MERGE audit comment), else "false"; every call is logged.
set -euo pipefail

export SWARM_WORKTREE_GROUPING=flat

green()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()     { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
yellow()  { printf '\033[33m%s\033[0m\n' "$*"; }
heading() { printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WATCH="$SCRIPT_DIR/../scripts/coordinator-watch.sh"
[ -x "$WATCH" ] || red "coordinator-watch.sh not executable: $WATCH"

TEST_DIR=$(mktemp -d -t watcher-oob-merge-XXXXXX)
export HOST_STATE_DIR="$TEST_DIR/host-state" HOST_MAX_LOAD1=0 HOST_MIN_MEM_AVAIL_MB=0 HOST_SPAWN_STAGGER_SECS=0
cleanup() {
    [ -n "${WATCH_PID:-}" ] && kill "$WATCH_PID" 2>/dev/null || true
    [ -n "${WATCH_PID:-}" ] && wait "$WATCH_PID" 2>/dev/null || true
    if [ "${KEEP:-0}" = "1" ]; then yellow "KEEP=1: leaving $TEST_DIR"; else rm -rf "$TEST_DIR"; fi
}
trap cleanup EXIT

PROJECT_DIR="$TEST_DIR/myproject"
mkdir -p "$PROJECT_DIR/.swarm"
EVENTS_LOG="$PROJECT_DIR/.swarm/events.log"
INBOX_DIR="$PROJECT_DIR/.swarm/coord-inbox"

git -C "$PROJECT_DIR" init -q
git -C "$PROJECT_DIR" -c user.email=test@test -c user.name=test commit -q --allow-empty -m init
# Default branch resolves from origin/master; no real remote needed.
git -C "$PROJECT_DIR" update-ref refs/remotes/origin/master HEAD

FAKE_LLM_START="$TEST_DIR/fake-llm-start.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_LLM_START"; chmod +x "$FAKE_LLM_START"

PR_FIXTURE="$TEST_DIR/gh-pr-merged.tsv"
GH_CALL_LOG="$TEST_DIR/gh-calls.log"
LIST_LOG="$TEST_DIR/gh-list-args.log"; WORKER_PRS="$TEST_DIR/worker-prs.txt"
: > "$PR_FIXTURE"; : > "$GH_CALL_LOG"; : > "$LIST_LOG"; : > "$WORKER_PRS"
mkdir -p "$TEST_DIR/bin"
cat > "$TEST_DIR/bin/gh" <<STUB
#!/usr/bin/env bash
printf '%s %s\n' "\$1" "\$2" >> "$GH_CALL_LOG"
if [ "\$1" = "pr" ] && [ "\$2" = "list" ]; then printf '%s\n' "\$*" >> "$LIST_LOG"; cat "$PR_FIXTURE"; exit 0; fi
if [ "\$1" = "pr" ] && [ "\$2" = "view" ]; then
    if grep -qx "\$3" "$WORKER_PRS"; then echo true; else echo false; fi
    exit 0
fi
exit 0
STUB
chmod +x "$TEST_DIR/bin/gh"
export PATH="$TEST_DIR/bin:$PATH"

OLD=2020-01-01T00:00:00Z
row() { # number base mergedAt by
    printf '%s\thttps://example.test/pr/%s\t%s\tabcdef0123456789\tfeedface0000\t%s\t%s\tTitle %s\n' "$1" "$1" "$2" "$3" "$4" "$1"
}

start_watcher() {
    LLM_START="$FAKE_LLM_START" WORKSPACE="$TEST_DIR" WATCHER_AUTOCLOSE=0 \
        WATCH_PR_POLL_SECS=0 WATCH_ORPHAN_SWEEP_SECS=0 WATCH_READY_SWEEP_SECS=0 \
        WATCH_BG_VIOLATION_SWEEP_SECS=0 WATCH_PR_STATUS_SWEEP_SECS=0 WATCH_CHECK_ON_DONE=0 \
        WATCH_ACTIVITY_POLL_SECS=0 WATCH_OOB_MERGE_SWEEP_SECS=1 WATCH_OOB_MERGE_GRACE_SECS=1 \
        DRY_RUN=0 ONCE=0 POLL_SECS=1 DEBOUNCE_SECS=0 env "$@" \
        "$WATCH" "$PROJECT_DIR" > "$TEST_DIR/watch.log" 2>&1 &
    WATCH_PID=$!
    sleep 1
}
stop_watcher() {
    [ -n "${WATCH_PID:-}" ] || return 0
    kill "$WATCH_PID" 2>/dev/null || true
    wait "$WATCH_PID" 2>/dev/null || true
    unset WATCH_PID
}
reset() { : > "$EVENTS_LOG"; rm -rf "$INBOX_DIR" "$PROJECT_DIR/.swarm/needs-you.jsonl" "$PROJECT_DIR/.swarm/needs-you.md"; : > "$GH_CALL_LOG"; : > "$LIST_LOG"; : > "$WORKER_PRS"; }
# wait_until <secs> <shell condition>: poll every 0.2s; true as soon as the condition holds.
# A generous limit only costs time when the machine is slow; a fast run returns at once.
wait_until() {
    local limit=$(( $1 * 5 )) i=0
    while [ "$i" -lt "$limit" ]; do
        eval "$2" && return 0
        sleep 0.2; i=$((i + 1))
    done
    return 1
}
cursors() { grep -o 'merged:>=[0-9TZ:-]*' "$LIST_LOG" | sort -u | grep -c .; }
notes() { find "$INBOX_DIR" -maxdepth 1 -name '*-oob_merge-*.md' -type f 2>/dev/null; }

heading "Test 1: merges through the scripts are silent, an outside merge alerts once"
reset
{
    row 501 master "$OLD" operator-bot     # has merge.done below
    row 502 master "$OLD" some-agent       # nothing: must alert
    row 503 master "$OLD" worker-bot        # worker-merge.sh audit comment
    row 504 feature/stack "$OLD" someone   # not the default branch
    row 505 master 2999-01-01T00:00:00Z agent2  # too young to judge
    # Unknown merger and merge commit arrive as "-" placeholders: columns must not shift.
    printf '506\thttps://example.test/pr/506\tmaster\tabcdef0123456789\t-\t%s\t-\tTitle 506\n' "$OLD"
} > "$PR_FIXTURE"
printf '2026-12-29T00:00:00Z  merge.done      pr=501 issue=none mode=operator\n' > "$EVENTS_LOG"
echo 503 > "$WORKER_PRS"   # worker-merge.sh audit comment on PR 503
start_watcher
wait_until 30 '[ "$(notes | grep -c .)" -ge 2 ]'
sleep 3   # negative: further ticks over the same static fixture must add no duplicate
stop_watcher

[ "$(notes | grep -c .)" = "2" ] || red "expected one oob_merge note each for PR 502 and 506 over several ticks, got $(notes | grep -c .). Log:
$(cat "$TEST_DIR/watch.log")"
grep -lq 'PR #506 merged outside the swarm.s merge scripts by unknown' $(notes) || red "PR 506 (unknown merger) did not alert correctly"
N="$(grep -l 'PR #502 ' $(notes))"
grep -q 'PR #502 merged outside' "$N" || red "note does not name PR #502: $(cat "$N")"
grep -q 'some-agent' "$N" && grep -q 'abcdef012345' "$N" || red "note lacks mergedBy/head sha"
grep -q 'gh pr view 502' "$N" && grep -q 'gh pr revert 502' "$N" || red "note lacks inspect/revert commands"
grep -q 'operator merging in the GitHub web UI' "$N" || red "note does not say it may be the operator"
for n in 501 503 504 505; do grep -q "PR #$n " "$N" && red "PR #$n must not alert"; done
green "only PR 502 alerted (merge.done, worker audit comment, non-default base and too-young merges stayed silent)"
grep -q 'coord.inbox.write .*trigger=oob_merge pr=502' "$EVENTS_LOG" || red "missing coord.inbox.write event"
grep -q 'oob_merge.detected pr=502 by=some-agent' "$EVENTS_LOG" || red "missing oob_merge.detected event"
green "events.log records the detection"
if [ -f "$PROJECT_DIR/.swarm/needs-you.jsonl" ]; then
    grep -q '502' "$PROJECT_DIR/.swarm/needs-you.jsonl" || red "needs-you item does not mention PR 502"
    [ "$(grep -c . "$PROJECT_DIR/.swarm/needs-you.jsonl")" = "2" ] || red "expected two needs-you items"
    green "one Needs-you item per outside merge was filed"
else
    red "no needs-you.jsonl written. Events:
$(cat "$EVENTS_LOG")"
fi

heading "Test 2: WATCH_OOB_MERGE_ALERT=0 neither queries gh nor alerts"
reset
row 602 master "$OLD" some-agent > "$PR_FIXTURE"
start_watcher WATCH_OOB_MERGE_ALERT=0
wait_until 30 'grep -q watch.start "$EVENTS_LOG"'
sleep 3   # negative: nothing may happen
stop_watcher
grep -q "watch.start" "$EVENTS_LOG" || red "watcher did not start (test would be vacuous): $(cat "$TEST_DIR/watch.log")"
[ -z "$(notes)" ] || red "alert fired with the knob off"
grep -q '^pr list' "$GH_CALL_LOG" && red "gh pr list was called with the knob off"
green "knob off: silent and no gh query"

heading "Test 3: a gh failure is logged, nothing alerts, and the next pass still works"
reset
: > "$PR_FIXTURE"
cp "$TEST_DIR/bin/gh" "$TEST_DIR/gh.good"
printf '#!/usr/bin/env bash\nexit 1\n' > "$TEST_DIR/bin/gh"
start_watcher
wait_until 30 'grep -q "oob_merge.error reason=gh_pr_list_failed" "$EVENTS_LOG"'
grep -q 'oob_merge.error reason=gh_pr_list_failed' "$EVENTS_LOG" || red "gh failure not logged"
[ -z "$(notes)" ] || red "alert fired on gh failure"
cp "$TEST_DIR/gh.good" "$TEST_DIR/bin/gh"; chmod +x "$TEST_DIR/bin/gh"
row 702 master "$OLD" some-agent > "$PR_FIXTURE"
wait_until 30 '[ "$(notes | grep -c .)" -ge 1 ]'
stop_watcher
[ "$(notes | grep -c .)" = "1" ] || red "did not recover after gh failure"
green "gh failure logged, then recovered"

heading "Test 4: a failed alert keeps the cursor, so the merge is retried and then alerts"
reset
row 802 master "$OLD" some-agent > "$PR_FIXTURE"
mkdir -p "$INBOX_DIR/processed" "$INBOX_DIR/self"
chmod 555 "$INBOX_DIR"   # inbox write fails (mktemp cannot create the temp file)
if [ -w "$INBOX_DIR" ]; then
    yellow "skipped: inbox dir stays writable (running as root?), cannot simulate a failed write"
else
    # Zero overlap lets the cursor move within seconds (it is otherwise clamped
    # at the boot time for the first ~30s), so "held" is a real assertion.
    start_watcher ACTIVITY_POLL_OVERLAP_SECS=0
    # Wait for the failure to be reported and for a second pass to have queried.
    wait_until 30 'grep -q "failed to write coord-inbox oob_merge entry for PR #802" "$TEST_DIR/watch.log" && [ "$(grep -c . "$LIST_LOG")" -ge 2 ]'
    [ -z "$(notes)" ] || red "note landed although the inbox was read-only"
    grep -q 'failed to write coord-inbox oob_merge entry for PR #802' "$TEST_DIR/watch.log" || red "failed write not reported: $(cat "$TEST_DIR/watch.log")"
    SINCES="$(grep -o 'merged:>=[0-9TZ:-]*' "$LIST_LOG" | sort -u)"
    [ "$(printf '%s\n' "$SINCES" | grep -c .)" = "1" ] || red "cursor moved despite the failed alert; queried since: $SINCES"
    green "cursor held at one value across failed passes ($SINCES)"
    chmod 755 "$INBOX_DIR"
    # One pass sends the alert and moves the cursor; the next is the first to query with it.
    wait_until 30 '[ "$(notes | grep -c .)" -ge 1 ] && [ "$(cursors)" -gt 1 ]'
    stop_watcher
    [ "$(notes | grep -c .)" = "1" ] || red "alert did not arrive once the inbox recovered"
    [ "$(grep -o 'merged:>=[0-9TZ:-]*' "$LIST_LOG" | sort -u | grep -c .)" -gt 1 ] || red "cursor never advanced after recovery"
    green "alert arrived on the retry, then the cursor advanced"
fi
chmod -R u+w "$INBOX_DIR" 2>/dev/null || true

heading "Test 5: a pass whose merges are all recorded reads no comments"
reset
{ row 902 master "$OLD" operator-bot; row 903 master "$OLD" operator-bot; } > "$PR_FIXTURE"
printf '2026-12-29T00:00:00Z  merge.done      pr=902 issue=none mode=operator\n2026-12-29T00:00:01Z  merge.done      pr=903 issue=none mode=operator\n' > "$EVENTS_LOG"
start_watcher
wait_until 30 'grep -q "^pr list" "$GH_CALL_LOG"'
sleep 3   # negative: later passes must not read comments or alert
stop_watcher
grep -q '^pr list' "$GH_CALL_LOG" || red "pass never ran (test would be vacuous)"
grep -q '^pr view' "$GH_CALL_LOG" && red "comments were read for merges with a merge.done event: $(cat "$GH_CALL_LOG")"
grep -q 'comments' "$LIST_LOG" && red "list query still asks for comments"
[ -z "$(notes)" ] || red "recorded merges alerted"
green "all-recorded pass: no comment read, no alert, list query carries no comments"

green "all oob-merge tests passed"
