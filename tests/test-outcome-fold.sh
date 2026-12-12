#!/usr/bin/env bash
#
# test-outcome-fold.sh — issue #1174: an ok outcome whose task already has an
# unprocessed outbox message (ci-handoff fyi) produces no inbox item of its
# own; err outcomes and ok outcomes with no outbox message keep theirs.
# Runs the REAL coordinator-watch.sh with LLM_START stubbed, same technique
# as test-coordinator-inbox.sh; WATCH_OUTBOX=0 so the outbox message is a
# plain file here (the fold looks at outbox/*.md, not at what the watcher saw).
set -euo pipefail
export SWARM_WORKTREE_GROUPING=flat
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WATCH="$SCRIPT_DIR/../scripts/coordinator-watch.sh"
command -v tmux >/dev/null 2>&1 || red "tmux not found"
TEST_DIR=$(mktemp -d -t outcome-fold-XXXXXX)
SESSION_NAME="test-outcome-fold-$$"
cleanup() {
    [ "${KEEP:-0}" = "1" ] && { echo "KEEP: $TEST_DIR"; return 0; }
    [ -n "${WATCH_PID:-}" ] && kill "$WATCH_PID" 2>/dev/null || true
    [ -n "${WATCH_PID:-}" ] && wait "$WATCH_PID" 2>/dev/null || true
    tmux kill-session -t "$SESSION_NAME" 2>/dev/null || true
    rm -rf "$TEST_DIR"
}
. "$SCRIPT_DIR/lib/tmux-isolate.sh"
trap 'cleanup; tmux_isolate_cleanup' EXIT

PROJECT_DIR="$TEST_DIR/myproject"
mkdir -p "$PROJECT_DIR/.swarm"
INBOX_DIR="$PROJECT_DIR/.swarm/coord-inbox"
EVENTS_LOG="$PROJECT_DIR/.swarm/events.log"
FAKE="$TEST_DIR/fake-llm-start.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE"; chmod +x "$FAKE"
tmux new-session -d -s "$SESSION_NAME" -n coordinator 2>/dev/null
tmux send-keys -t "$SESSION_NAME:coordinator" "clear; echo 'some idle prompt >'" Enter
sleep 0.5

LLM_START="$FAKE" SESSION_NAME="$SESSION_NAME" WORKSPACE="$TEST_DIR" \
    WATCHER_AUTOCLOSE=0 WATCH_OUTBOX=0 WATCH_PR_POLL_SECS=0 WATCH_ORPHAN_SWEEP_SECS=0 \
    WATCH_BG_VIOLATION_SWEEP_SECS=0 WATCH_CHECK_ON_DONE=0 WATCH_ACTIVITY_POLL_SECS=0 \
    COORD_WAKE_RETRY_SECS=0 DEBOUNCE_SECS=0 WATCHER_QUIET=1 \
    DRY_RUN=0 ONCE=0 POLL_SECS=1 "$WATCH" "$PROJECT_DIR" > "$TEST_DIR/watch.log" 2>&1 &
WATCH_PID=$!
for ((i = 0; i < 240; i++)); do
    grep -q "watch.baselined" "$EVENTS_LOG" 2>/dev/null && break
    sleep 0.25
done
sleep 0.3

inbox_count() { find "$INBOX_DIR" -maxdepth 1 -name '*.md' -type f 2>/dev/null | wc -l | tr -d '[:space:]'; }
wait_for() { local i; for ((i = 0; i < 120; i++)); do "$@" && return 0; sleep 0.25; done; return 1; }

mkwt() {   # <issue>
    mkdir -p "$TEST_DIR/wt-issue-$1/.swarm/tasks/done" "$TEST_DIR/wt-issue-$1/.swarm/tasks/outbox"
}
outbox_msg() {   # <issue> <task_id>
    printf -- '---\nkind: fyi\ntask_id: %s\n---\nci-handoff: PR #1 head=abc risk=low\n' "$2" \
        > "$TEST_DIR/wt-issue-$1/.swarm/tasks/outbox/20261210T000000Z-ci.md"
}

# the inbox item on_message would have written for the outbox message
mkitem() {   # <issue>
    mkdir -p "$INBOX_DIR"
    printf 'prompt\n\nTriggering message: %s\n' "$TEST_DIR/wt-issue-$1/.swarm/tasks/outbox/20261210T000000Z-ci.md" \
        > "$INBOX_DIR/20261210T000000Z-outbox-$1.md"
}
outcome_items() { find "$INBOX_DIR" -name '*-outcome-*.md' 2>/dev/null | wc -l | tr -d '[:space:]'; }

# 1. ok outcome + outbox message for the same task -> no outcome inbox item.
mkwt 911; outbox_msg 911 t911; mkitem 911
echo '{"task_id":"t911","outcome":"ok"}' > "$TEST_DIR/wt-issue-911/.swarm/tasks/done/t911.ok.json"
wait_for grep -qs "watch.outcome_folded task=t911" "$EVENTS_LOG" \
    || red "ok outcome with an outbox message was not folded. events: $(cat "$EVENTS_LOG")"
[ "$(outcome_items)" = "0" ] || red "folded ok outcome still wrote an outcome item"
green "ok + ci-handoff for the same task: folded, 0 outcome items"

# 2. err outcome + outbox message -> still its own item.
mkwt 912; outbox_msg 912 t912
echo '{"task_id":"t912","outcome":"err"}' > "$TEST_DIR/wt-issue-912/.swarm/tasks/done/t912.err.json"
wait_for bash -c "[ \"\$(find '$INBOX_DIR' -name '*-outcome-*.md' | wc -l)\" -ge 1 ]" \
    || red "err outcome with an outbox message got no inbox item"
green "err + outbox: keeps its own outcome item"

# 3. ok outcome, no outbox message -> still its own item.
mkwt 913
echo '{"task_id":"t913","outcome":"ok"}' > "$TEST_DIR/wt-issue-913/.swarm/tasks/done/t913.ok.json"
wait_for bash -c "[ \"\$(find '$INBOX_DIR' -name '*-outcome-*.md' | wc -l)\" -ge 2 ]" \
    || red "ok outcome with no outbox message got no inbox item"
grep -q "task=t913" "$EVENTS_LOG" && grep -q "outcome_folded task=t913" "$EVENTS_LOG" && red "t913 was folded wrongly"
green "ok, no outbox: keeps its own outcome item"

# 4. outbox message for a DIFFERENT task does not fold.
mkwt 914; outbox_msg 914 other-task
echo '{"task_id":"t914","outcome":"ok"}' > "$TEST_DIR/wt-issue-914/.swarm/tasks/done/t914.ok.json"
wait_for bash -c "[ \"\$(find '$INBOX_DIR' -name '*-outcome-*.md' | wc -l)\" -ge 3 ]" \
    || red "ok outcome beside another task's outbox message was wrongly folded"
green "outbox message for another task_id: not folded"

# 5. decision-needed message (not a ci-handoff) for the same task does not fold.
mkwt 915
printf -- '---\nkind: decision-needed\ntask_id: t915\n---\nPick A or B\n' > "$TEST_DIR/wt-issue-915/.swarm/tasks/outbox/20261210T000000Z-ci.md"
mkitem 915
echo '{"task_id":"t915","outcome":"ok"}' > "$TEST_DIR/wt-issue-915/.swarm/tasks/done/t915.ok.json"
wait_for bash -c "[ \"\$(find '$INBOX_DIR' -name '*-outcome-*.md' | wc -l)\" -ge 4 ]" \
    || red "ok outcome beside a decision-needed message was wrongly folded"
green "decision-needed for the same task: not folded"

# 6. ci-handoff whose inbox item is already archived does not fold.
mkwt 916; outbox_msg 916 t916
echo '{"task_id":"t916","outcome":"ok"}' > "$TEST_DIR/wt-issue-916/.swarm/tasks/done/t916.ok.json"
wait_for bash -c "[ \"\$(find '$INBOX_DIR' -name '*-outcome-*.md' | wc -l)\" -ge 5 ]" \
    || red "ok outcome whose outbox item is gone was wrongly folded"
green "ci-handoff with no live inbox item: not folded"

echo ""; green "All assertions passed (test-outcome-fold.sh)"

