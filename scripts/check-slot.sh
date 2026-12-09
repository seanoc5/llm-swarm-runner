#!/usr/bin/env bash
# shellcheck disable=SC2034  # CHECK_SLOT_INDEX/CHECK_SLOT_WAITED are read by the sourcing script
# check-slot.sh — SOURCE this file; it defines check_slot_acquire (issue #1160).
#
# Host-wide cap on concurrent check-on-done runs. On 2026-12-08 22 of 65
# corpusminder checks hit the 15-minute timeout while several Gradle builds
# compiled at once; a check that waits for a slot does not start its timeout
# clock, so queueing replaces timing out.
#
#   check_slot_acquire <slot-dir> <slots> [max-wait-secs] [poll-secs] [claim-dir]
#
# Takes a flock(1) on <slot-dir>/slot-<i> (i in 1..slots) and keeps it on fd 9
# for the life of the calling shell; the kernel drops it when that shell exits
# or is killed, so a crashed check never leaks a slot. Run the check itself
# with `9>&-` so a leftover child can't hold it.
#
# Setting CHECK_SLOT_ABORT=1 (e.g. from an INT trap) ends the wait: returns 3.
# Returns 0 holding a slot (prints "queued" to stderr first if it had to wait),
# 1 if max-wait-secs (default 0 = wait forever) elapsed, 2 on bad arguments.
# Sets CHECK_SLOT_WAITED (seconds spent queued) and CHECK_SLOT_INDEX.
# While queued it touches <claim-dir> each poll so the reap-side stale-claim
# TTL (CHECK_CLAIM_STALE_SECS) measures liveness, not queue time.
# No flock, or an uncreatable slot dir: returns 0 without a slot (fail open).
check_slot_acquire() {
    local dir="$1" slots="$2" max_wait="${3:-0}" poll="${4:-5}" claim="${5:-}"
    case "$slots" in ''|*[!0-9]*|0) return 2 ;; esac
    case "$max_wait" in ''|*[!0-9]*) return 2 ;; esac
    CHECK_SLOT_WAITED=0; CHECK_SLOT_INDEX=""
    command -v flock >/dev/null 2>&1 || return 0
    mkdir -p "$dir" 2>/dev/null || return 0
    local start i announced=0
    start=$(date +%s)
    while :; do
        i=1
        while [ "$i" -le "$slots" ]; do
            exec 9>"$dir/slot-$i" || return 0
            if flock -n 9; then
                CHECK_SLOT_INDEX="$i"
                CHECK_SLOT_WAITED=$(( $(date +%s) - start ))
                return 0
            fi
            exec 9>&-
            i=$(( i + 1 ))
        done
        if [ "$announced" = 0 ]; then
            echo "check-slot: all $slots check slots busy, queued (no timeout clock until one frees)" >&2
            announced=1
        fi
        CHECK_SLOT_WAITED=$(( $(date +%s) - start ))
        [ "$max_wait" -gt 0 ] && [ "$CHECK_SLOT_WAITED" -ge "$max_wait" ] && return 1
        [ -n "$claim" ] && touch "$claim" 2>/dev/null
        # sleep in the background so a trap (Ctrl-C) fires immediately, not after $poll
        sleep "$poll" & wait $!
        [ "${CHECK_SLOT_ABORT:-0}" = 1 ] && { exec 9>&-; return 3; }
    done
}
