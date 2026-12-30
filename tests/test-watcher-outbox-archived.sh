#!/usr/bin/env bash
#
# test-watcher-outbox-archived.sh — issue #1309 regression: on_message in
# coordinator-watch.sh must survive an outbox file that was archived (moved to
# outbox/processed/) or became unreadable between the watcher event and the
# read. Under `set -euo pipefail` the bare sed/awk assignments exited 2 and
# killed the watcher (fand-etl, 2026-12-30, twice).
#
# Shape test: extracts on_message from the script and runs it under the
# script's own shell options with the collaborators stubbed.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WATCH="$SCRIPT_DIR/../scripts/coordinator-watch.sh"
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }

TEST_DIR=$(mktemp -d -t watcher-outbox-archived-XXXXXX)
trap 'chmod -R u+rwX "$TEST_DIR" 2>/dev/null || true; rm -rf "$TEST_DIR"' EXIT

FUNC="$TEST_DIR/on_message.sh"
awk '/^on_message\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$WATCH" > "$FUNC"
[ -s "$FUNC" ] || red "could not extract on_message from $WATCH"

LOG="$TEST_DIR/events.log"; INBOX="$TEST_DIR/inbox.log"
run_on_message() { # <path>; prints rc, never aborts the test itself
    : > "$LOG"; : > "$INBOX"
    set +e
    (
        set -euo pipefail
        DRY_RUN=0 OUTBOX_WAKE_PROMPT="wake" LLM_SWARM_DIR=/x PROJECT_DIR=/x
        msg_issue() { echo 42; }
        log_event() { echo "$1 $2" >> "$LOG"; }
        coord_meta() { echo "$*"; }
        coord_inbox_write() { echo "$*" >> "$INBOX"; }
        coord_split_active() { return 0; }
        coord_split_wake() { :; }
        # shellcheck disable=SC1090
        source "$FUNC"
        on_message "$1"
    )
    RC=$?
    set -e
}

OB="$TEST_DIR/wt-issue-42/.swarm/tasks/outbox"; mkdir -p "$OB/processed"

# 1. Message archived before the read: skipped with a reason, rc 0.
run_on_message "$OB/gone.md"
[ "$RC" = 0 ] || red "archived-before-read: on_message exited $RC (watcher would die)"
grep -q 'worker.message.skip .*reason=archived_before_read' "$LOG" || red "no skip reason logged: $(cat "$LOG")"
[ ! -s "$INBOX" ] || red "archived message still wrote a coord-inbox entry"
green "archived message: skipped with logged reason, no inbox write"

# 2. File present but unreadable (sed/awk exit 2): handler survives.
if [ "$(id -u)" != 0 ]; then
    printf -- '---\nkind: fyi\ntask_id: t1\n---\nbody\n' > "$OB/unreadable.md"; chmod 000 "$OB/unreadable.md"
    run_on_message "$OB/unreadable.md"
    [ "$RC" = 0 ] || red "unreadable file: on_message exited $RC"
    green "unreadable message: handler survives"
fi

# 3. Normal message still parsed and forwarded.
printf -- '---\nkind: fyi\ntask_id: t1\n---\nhello body\n' > "$OB/ok.md"
run_on_message "$OB/ok.md"
[ "$RC" = 0 ] || red "normal message: on_message exited $RC"
grep -q 'outboxKind=fyi' "$INBOX" && grep -q 'outboxBody=hello body' "$INBOX" || red "normal message not forwarded: $(cat "$INBOX")"
green "normal message: kind and body forwarded"
