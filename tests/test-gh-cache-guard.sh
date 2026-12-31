#!/usr/bin/env bash
#
# test-gh-cache-guard.sh — Unit and watcher integration tests for
# scripts/_gh-cache-guard.sh (evicting 24h-cached GraphQL RATE_LIMIT errors
# from ~/.cache/gh once X-Ratelimit-Reset has passed).
set -euo pipefail
# shellcheck source=tests/lib/clean-env.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"

green()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()     { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
heading() { printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD="$SCRIPT_DIR/../scripts/_gh-cache-guard.sh"
WATCH="$SCRIPT_DIR/../scripts/coordinator-watch.sh"
[ -r "$GUARD" ] || red "guard script missing: $GUARD"
[ -x "$WATCH" ] || red "coordinator-watch.sh not executable: $WATCH"

TEST_DIR=$(mktemp -d -t gh-cache-guard-XXXXXX)
cleanup() {
    if [ -n "${WATCH_PID:-}" ]; then
        kill "$WATCH_PID" 2>/dev/null || true
        wait "$WATCH_PID" 2>/dev/null || true
    fi
    rm -rf "$TEST_DIR"
}
trap cleanup EXIT

# shellcheck source=scripts/_gh-cache-guard.sh
. "$GUARD"

LOG_FILE="$TEST_DIR/events.log"
log_event() { printf '%s %s\n' "$1" "$2" >> "$LOG_FILE"; }

CACHE="$TEST_DIR/gh-cache"
mkdir -p "$CACHE/e3/4d" "$CACHE/aa/bb" "$CACHE/cc/dd" "$CACHE/ee/ff"
export GH_CACHE_DIR="$CACHE"
export GH_CACHE_GUARD=1
export GH_CACHE_GUARD_MIN_SECS=0

# 1. Poisoned cache entry with X-Ratelimit-Reset in the past -> must evict
STALE="$CACHE/e3/4d/stale_poison"
cat > "$STALE" <<'EOF'
HTTP/2.0 200 OK
Date: Wed, 30 Dec 2026 22:25:34 GMT
X-Ratelimit-Limit: 5000
X-Ratelimit-Remaining: 0
X-Ratelimit-Reset: 1700000000
X-Ratelimit-Resource: graphql
X-Ratelimit-Used: 5000

{"errors":[{"type":"RATE_LIMIT","code":"graphql_rate_limit","message":"API rate limit already exceeded for user ID 369978."}]}
EOF

# 2. Poisoned cache entry with X-Ratelimit-Reset in the future -> must keep
FUTURE="$CACHE/aa/bb/future_poison"
cat > "$FUTURE" <<'EOF'
HTTP/2.0 200 OK
X-Ratelimit-Remaining: 0
X-Ratelimit-Reset: 1900000000
X-Ratelimit-Resource: graphql

{"errors":[{"type":"RATE_LIMIT","code":"graphql_rate_limit","message":"API rate limit already exceeded for user ID 369978."}]}
EOF

# 3. Poisoned cache entry with no X-Ratelimit-Reset header -> must evict
NORESET="$CACHE/cc/dd/no_reset_poison"
cat > "$NORESET" <<'EOF'
HTTP/2.0 200 OK

{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded"}]}
EOF

# 4. Normal healthy cached schema response -> must keep
HEALTHY="$CACHE/ee/ff/healthy_schema"
cat > "$HEALTHY" <<'EOF'
HTTP/2.0 200 OK
X-Ratelimit-Remaining: 4999
X-Ratelimit-Reset: 1700000000

{"data":{"SearchType":{"enumValues":[{"name":"ISSUE"},{"name":"REPOSITORY"}]}}}
EOF

# 5. Symlink to a file outside cache -> must never unlink
OUTSIDE="$TEST_DIR/outside.txt"
printf '{"errors":[{"type":"RATE_LIMIT","code":"graphql_rate_limit"}]}' > "$OUTSIDE"
ln -s "$OUTSIDE" "$CACHE/ee/ff/symlink_poison"

heading "1. Unit: evicts stale & resetless poisoned entries, preserves future, healthy, and symlinks"
: > "$LOG_FILE"
if ! gh_cache_evict_poisoned_ratelimit activity_poll 1800000000; then
    red "expected exit 0 when stale poisoned entries were evicted"
fi
[ ! -e "$STALE" ]   || red "stale poisoned file should have been evicted"
[ ! -e "$NORESET" ] || red "resetless poisoned file should have been evicted"
[ -f "$FUTURE" ]    || red "future-reset poisoned file should have been kept"
[ -f "$HEALTHY" ]   || red "healthy cached response should have been kept"
if [ ! -L "$CACHE/ee/ff/symlink_poison" ] || [ ! -f "$OUTSIDE" ]; then
    red "symlink or target must not be touched"
fi
grep -q '^gh_cache\.evicted count=2 kept=1 trigger=activity_poll$' "$LOG_FILE" \
    || red "unexpected event log: $(cat "$LOG_FILE")"
green "evicted 2 stale entries, kept 1 future entry, preserved healthy cache and symlink"

heading "2. Unit: once clock passes future reset, future entry is evicted"
: > "$LOG_FILE"
if ! gh_cache_evict_poisoned_ratelimit oob_merge 1900000001; then
    red "expected exit 0 after reset time passed"
fi
[ ! -e "$FUTURE" ] || red "expired poisoned file should have been evicted"
grep -q '^gh_cache\.evicted count=1 kept=0 trigger=oob_merge$' "$LOG_FILE" \
    || red "unexpected event log: $(cat "$LOG_FILE")"
green "evicted expired entry once now >= reset"

heading "3. Unit: clean cache returns 1 and logs nothing"
: > "$LOG_FILE"
if gh_cache_evict_poisoned_ratelimit pr_poll 1900000010; then
    red "expected exit 1 when nothing to evict"
fi
[ ! -s "$LOG_FILE" ] || red "expected no event logged when nothing evicted"
green "clean cache is a silent no-op"

heading "4. Unit: throttle skips rapid rescans except startup"
cat > "$STALE" <<'EOF'
X-Ratelimit-Reset: 1700000000
{"errors":[{"type":"RATE_LIMIT","code":"graphql_rate_limit"}]}
EOF
GH_CACHE_GUARD_MIN_SECS=60
_GH_CACHE_GUARD_LAST_SCAN=1900000010
if gh_cache_evict_poisoned_ratelimit activity_poll 1900000020; then
    red "expected throttled scan to return 1"
fi
[ -f "$STALE" ] || red "throttled scan should not have evicted file yet"
if ! gh_cache_evict_poisoned_ratelimit startup 1900000020; then
    red "expected startup trigger to bypass throttle"
fi
[ ! -e "$STALE" ] || red "startup scan should have evicted stale file"
green "throttle respected on poll triggers and bypassed on startup"

heading "5. Integration: coordinator-watch.sh recovers activity_poll on the same tick after evicting poisoned cache"
PROJ="$TEST_DIR/proj"
mkdir -p "$PROJ/.swarm" "$TEST_DIR/bin"
git -C "$PROJ" init -q
git -C "$PROJ" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init

POISON_INTEGRATION="$CACHE/e3/4d/int_poison"
# Plant the poison file AFTER watcher startup (via fake gh on first call) so we
# specifically exercise the failure -> evict -> immediate retry path in activity_poll_pass.
GH_CALLS="$TEST_DIR/gh-calls.log"
: > "$GH_CALLS"
cat > "$TEST_DIR/bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s %s\n' "\$1" "\$2" >> "$GH_CALLS"
if [ "\$1" = "pr" ] && [ "\$2" = "list" ]; then
    if [ ! -f "$TEST_DIR/seeded" ]; then
        : > "$TEST_DIR/seeded"
        cat > "$POISON_INTEGRATION" <<'POISON'
HTTP/2.0 200 OK
X-Ratelimit-Remaining: 0
X-Ratelimit-Reset: 1700000000
{"errors":[{"type":"RATE_LIMIT","code":"graphql_rate_limit","message":"API rate limit already exceeded"}]}
POISON
        exit 1
    fi
    if [ -f "$POISON_INTEGRATION" ]; then
        exit 1
    fi
    printf '42\tFix thing\tfix/issue-42\n'
    exit 0
fi
if [ "\$1" = "issue" ] && [ "\$2" = "list" ]; then
    exit 0
fi
exit 0
EOF
chmod +x "$TEST_DIR/bin/gh"

PATH="$TEST_DIR/bin:$PATH" \
    GH_CACHE_DIR="$CACHE" \
    GH_CACHE_GUARD=1 \
    GH_CACHE_GUARD_MIN_SECS=0 \
    HOST_STATE_DIR="$TEST_DIR/host-state" \
    HOST_MAX_LOAD1=0 HOST_MIN_MEM_AVAIL_MB=0 HOST_SPAWN_STAGGER_SECS=0 \
    WATCH_TIMER_TICK_SECS=1 \
    WATCH_ACTIVITY_POLL_SECS=1 \
    WATCH_OOB_MERGE_SWEEP_SECS=0 \
    WATCH_PR_POLL_SECS=0 \
    WATCH_ORPHAN_SWEEP_SECS=0 \
    WATCH_READY_SWEEP_SECS=0 \
    WATCH_STALE_CHECKOUT_SECS=0 \
    WATCH_BG_VIOLATION_SWEEP_SECS=0 \
    WATCH_TIMEOUT_RETRY_SWEEP_SECS=0 \
    WATCH_WORKTREE_SWEEP_SECS=0 \
    WATCH_PENDING_BRIEF_SWEEP_SECS=0 \
    WATCH_PR_STATUS_SWEEP_SECS=0 \
    WATCH_STRANDED_BRIEF_SWEEP_SECS=0 \
    WATCH_RUNNER_HEALTH_SECS=0 \
    WATCH_CMINDER_EVENTS_SECS=0 \
    WATCH_SIBLING_SWEEP_SECS=0 \
    WATCH_SIDELINE_SWEEP_SECS=0 \
    WATCH_WINDOW_FLAGS=0 \
    WATCHER_STALE_CHECK=0 \
    AUTO_COMPACT=0 WORKER_AUTO_COMPACT=0 WORKER_AUTO_DELIVER=0 \
    WATCH_CHECK_ON_DONE=0 \
    POLL_SECS=1 \
    "$WATCH" "$PROJ" >/dev/null 2>&1 &
WATCH_PID=$!

for _ in $(seq 1 30); do
    if grep -q 'gh_cache\.evicted' "$PROJ/.swarm/events.log" 2>/dev/null \
        && grep -q 'watch\.activity_poll' "$PROJ/.swarm/events.log" 2>/dev/null; then
        break
    fi
    sleep 0.2
done
kill "$WATCH_PID" 2>/dev/null || true
wait "$WATCH_PID" 2>/dev/null || true
WATCH_PID=""

grep -q 'gh_cache\.evicted.*trigger=activity_poll' "$PROJ/.swarm/events.log" \
    || red "expected gh_cache.evicted in events.log:\n$(cat "$PROJ/.swarm/events.log" 2>/dev/null || true)"
grep -q 'watch\.activity_poll.*reason=detected' "$PROJ/.swarm/events.log" \
    || red "expected activity_poll to succeed on retry:\n$(cat "$PROJ/.swarm/events.log" 2>/dev/null || true)"
! grep -q 'activity_poll\.error' "$PROJ/.swarm/events.log" \
    || red "expected no activity_poll.error after same-tick recovery:\n$(cat "$PROJ/.swarm/events.log" 2>/dev/null || true)"
[ ! -e "$POISON_INTEGRATION" ] || red "poison file should have been evicted"
green "watcher evicted poisoned cache and recovered activity_poll on the same tick"

printf '\n\033[32mALL GH CACHE GUARD TESTS PASSED\033[0m\n'
