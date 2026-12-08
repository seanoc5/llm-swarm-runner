#!/usr/bin/env bash
# test-log-skip.sh — issue #1144: log_skip writes a *.skip event only when the detail
# changes for a subject, or after SKIP_LOG_REPEAT_SECS. Extracts log_event/log_skip verbatim.
set -euo pipefail
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }
WATCH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../scripts/coordinator-watch.sh"
T=$(mktemp -d -t log-skip-XXXXXX); trap 'rm -rf "$T"' EXIT
for fn in log_event log_skip; do eval "$(sed -n "/^${fn}() {/,/^}/p" "$WATCH")"; done
EVENTS_LOG="$T/events.log"; : > "$EVENTS_LOG"
lines() { wc -l < "$EVENTS_LOG" | tr -d ' '; }

for _ in 1 2 3 4 5; do log_skip pr.status.skip 10 "pr=10 reason=unchanged"; done
check "same reason five ticks -> one line" 1 "$(lines)"
for _ in 1 2 3; do log_skip pr.status.skip 11 "pr=11 reason=unchanged"; done
check "another PR gets its own first line" 2 "$(lines)"
log_skip pr.status.skip 10 "pr=10 reason=no_sha"
check "reason change -> logged" 3 "$(lines)"
log_skip pr.status.skip 10 "pr=10 reason=unchanged"
check "change back -> logged" 4 "$(lines)"
log_skip worker.compact.skip 7 "issue=7 reason=backoff remaining=50s"
log_skip worker.compact.skip 7 "issue=7 reason=backoff remaining=40s"
check "a remaining= countdown is not a change" 5 "$(lines)"
(log_skip worker.compact.skip 7 "issue=7 reason=backoff remaining=30s")
check "state survives a subshell" 5 "$(lines)"
SKIP_LOG_REPEAT_SECS=0 log_skip pr.status.skip 11 "pr=11 reason=unchanged"
check "repeat interval elapsed -> logged again" 6 "$(lines)"
