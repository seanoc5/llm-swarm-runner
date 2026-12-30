#!/usr/bin/env bash
#
# _agy-credit.sh — agy (Antigravity) "prepayment credits are depleted" watch (issue #1250).
# Sourced by coordinator-watch.sh; defines functions only, prints nothing.
#
# When the Gemini account runs out of prepaid credit, every agy worker's request
# fails with HTTP 402. The agy process stays alive and the pane shows nothing
# useful, so the idle-pane logic only saw "idle". The one reliable signal is each
# container's ~/.gemini/antigravity-cli/cli.log (a tmpfs inside the container,
# so it is read with `docker exec`):
#   agent executor error: generating and executing: Error 402, Message: Your prepayment credits are depleted.
#
# agy_credit_pass (one tick of run_capacity_wake_loop):
#   1. counts matching lines in each agy worker's cli.log; a count above the one
#      remembered in $AGY_CREDIT_STATE_FILE is a new hit (an old line left in a
#      log after a top-up never re-triggers).
#   2. first hit of an episode: writes ONE agy_credit_depleted coord-inbox note
#      naming the cause and every affected issue found in that pass, rings, and
#      writes the shared host-wide dispatch pause ($DISPATCH_PAUSE_FILE, reason
#      starting "agy-credit"). Later hits in the same episode only extend the
#      pause and the issue list.
#   3. while the episode lasts, probes for recovery every
#      WATCH_AGY_CREDIT_PROBE_SECS. A request that succeeds removes the pause, so
#      dispatch_pause_wake_pass fires dispatch_pause_lifted as it does for the
#      nightly pause. No probe, or an inconclusive one: the pause expires by
#      itself after WATCH_AGY_CREDIT_PAUSE_SECS.
# A nightly pause already in force is never overwritten.
#
# Needs from the sourcing script: PROJECT_DIR, SESSION_NAME, DISPATCH_PAUSE_FILE,
# DRY_RUN, log_event, coord_inbox_write, coord_ring_doorbell,
# own_worktree_dirs_for_scan; set_window_flag/clear_window_flag are used if defined.
#
#   WATCH_AGY_CREDIT=1             0 turns the whole watch off
#   WATCH_AGY_CREDIT_PAUSE_SECS    1800  pause length, refreshed on every hit/failed probe
#   WATCH_AGY_CREDIT_PROBE_SECS    300   minimum gap between recovery probes
#   WATCH_AGY_CREDIT_PROBE_CMD     (auto) command that makes one tiny agy request; exit 0
#                                  and no "depleted"/402 in its output = credit is back.
#                                  Default: `agy --print` when agy is on PATH, else none.

AGY_CREDIT_LOG_PATH="${AGY_CREDIT_LOG_PATH:-/home/sandbox/.gemini/antigravity-cli/cli.log}"

# agy_credit_count_lines: stdin -> number of "credits depleted" error lines.
agy_credit_count_lines() {
    local n
    n="$(grep -E 'Error 402' 2>/dev/null | grep -ciE 'prepayment credits are depleted')" || n=0
    printf '%s\n' "${n:-0}"
}

# agy_credit_read_log <issue>: cli.log of that issue's container on stdout;
# returns 1 when there is no running container or no log (not an agy worker).
# Tests override this function.
agy_credit_read_log() {
    command -v docker >/dev/null 2>&1 || return 1
    timeout 10 docker exec "swarm-${SESSION_NAME}-iss-$1" cat "$AGY_CREDIT_LOG_PATH" 2>/dev/null
}

# agy_credit_probe: 0 = a request succeeded, 1 = still depleted, 2 = inconclusive.
agy_credit_probe() {
    local cmd="${WATCH_AGY_CREDIT_PROBE_CMD:-}" out rc
    if [ -z "$cmd" ]; then
        command -v agy >/dev/null 2>&1 || return 2
        cmd="agy --print 'Reply with the single word OK.'"
    fi
    out="$(timeout 90 bash -c "$cmd" 2>&1)"; rc=$?
    if printf '%s\n' "$out" | grep -qiE 'prepayment credits are depleted|Error 402'; then return 1; fi
    [ "$rc" -eq 0 ] && return 0
    return 2
}

# agy_credit_pause_write <seconds>: writes the shared pause unless someone else's is in force.
agy_credit_pause_write() {
    local until_epoch="" reason=""
    if [ -f "$DISPATCH_PAUSE_FILE" ]; then
        read -r until_epoch reason < "$DISPATCH_PAUSE_FILE" 2>/dev/null || true
        if [[ "$until_epoch" =~ ^[0-9]+$ ]] && [ "$until_epoch" -gt "$(date +%s)" ] \
            && [ "${reason%% *}" != "agy-credit:" ]; then
            log_event agy.credit.pause_skipped "reason=foreign_pause"
            return 0
        fi
    fi
    mkdir -p "$(dirname "$DISPATCH_PAUSE_FILE")" 2>/dev/null || true
    printf '%s agy-credit: Gemini prepayment credits depleted (HTTP 402)\n' "$(( $(date +%s) + $1 ))" \
        > "$DISPATCH_PAUSE_FILE" 2>/dev/null || true
}

# agy_credit_pause_clear: removes the pause only if this watch wrote it.
agy_credit_pause_clear() {
    local until_epoch="" reason=""
    [ -f "$DISPATCH_PAUSE_FILE" ] || return 0
    read -r until_epoch reason < "$DISPATCH_PAUSE_FILE" 2>/dev/null || true
    if [ "${reason%% *}" = "agy-credit:" ]; then rm -f "$DISPATCH_PAUSE_FILE" 2>/dev/null; fi
    return 0
}

agy_credit_pass() {
    [ "${WATCH_AGY_CREDIT:-1}" = "1" ] || return 0
    local state="$PROJECT_DIR/.swarm/agy-credit.state" episode="$PROJECT_DIR/.swarm/agy-credit.episode"
    local probe_stamp="$PROJECT_DIR/.swarm/agy-credit.probe.last"
    local pause_secs="${WATCH_AGY_CREDIT_PAUSE_SECS:-1800}" probe_secs="${WATCH_AGY_CREDIT_PROBE_SECS:-300}"
    local now wt issue log cnt old hits="" saved_issue saved_n new_state="" in_ep=0 ep_issues="" ep_start=""
    now=$(date +%s)
    [ -f "$episode" ] && in_ep=1 && read -r ep_start ep_issues < "$episode" 2>/dev/null

    # Episode ended on its own (pause expired or someone removed it): forget it.
    if [ "$in_ep" = 1 ] && ! dispatch_pause_active; then
        log_event agy.credit.episode_end "reason=pause_gone issues=$ep_issues"
        agy_credit_clear_flags "$ep_issues"
        rm -f "$episode" "$probe_stamp" 2>/dev/null || true
        in_ep=0 ep_issues=""
    fi

    # Scan every worker container.
    while IFS= read -r wt; do
        [ -n "$wt" ] || continue
        issue="$(basename "$wt" | sed -nE 's/^wt-issue-([0-9]+)$/\1/p')"
        [ -n "$issue" ] || continue
        log="$(agy_credit_read_log "$issue")" || continue
        cnt="$(printf '%s\n' "$log" | agy_credit_count_lines)"
        old=0
        [ -f "$state" ] && old="$(awk -v i="$issue" '$1 == i {print $2}' "$state" 2>/dev/null)"
        old="${old:-0}"
        new_state="${new_state}${issue} ${cnt}"$'\n'
        if [ "$cnt" -gt "$old" ] 2>/dev/null; then hits="${hits:+$hits,}$issue"; fi
    done < <(own_worktree_dirs_for_scan "$PROJECT_DIR" 2>/dev/null || true)
    # Keep counts for issues not scanned this pass (container briefly absent).
    if [ -f "$state" ]; then
        while read -r saved_issue saved_n; do
            [ -n "$saved_issue" ] || continue
            printf '%s' "$new_state" | grep -q "^$saved_issue " || new_state="${new_state}${saved_issue} ${saved_n}"$'\n'
        done < "$state"
    fi
    [ -z "$new_state" ] || printf '%s' "$new_state" > "$state" 2>/dev/null || true

    if [ -n "$hits" ]; then
        agy_credit_pause_write "$pause_secs"
        if [ "$in_ep" = 0 ]; then
            printf '%s %s\n' "$now" "$hits" > "$episode" 2>/dev/null || true
            log_event agy.credit.depleted "issues=$hits"
            agy_credit_set_flags "$hits"
            agy_credit_note "$hits"
        else
            ep_issues="$(printf '%s,%s\n' "$ep_issues" "$hits" | tr ',' '\n' | sort -nu | paste -sd, -)"
            printf '%s %s\n' "$ep_start" "$ep_issues" > "$episode" 2>/dev/null || true
            log_event agy.credit.more_hits "issues=$hits episode_issues=$ep_issues"
            agy_credit_set_flags "$hits"
        fi
        return 0
    fi

    # Episode running, nothing new: probe for recovery.
    [ "$in_ep" = 1 ] || return 0
    local last=0 rc
    [ -f "$probe_stamp" ] && read -r last < "$probe_stamp" 2>/dev/null
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    [ $((now - last)) -ge "$probe_secs" ] || return 0
    printf '%s\n' "$now" > "$probe_stamp" 2>/dev/null || true
    rc=0; agy_credit_probe || rc=$?
    case "$rc" in
        0)  log_event agy.credit.recovered "issues=$ep_issues"
            agy_credit_pause_clear
            agy_credit_clear_flags "$ep_issues"
            rm -f "$episode" "$probe_stamp" 2>/dev/null || true ;;
        1)  agy_credit_pause_write "$pause_secs"
            log_event agy.credit.still_depleted "issues=$ep_issues" ;;
        *)  log_event agy.credit.probe_inconclusive "issues=$ep_issues" ;;
    esac
    return 0
}

agy_credit_set_flags() {
    local i; declare -F set_window_flag >/dev/null || return 0
    for i in ${1//,/ }; do set_window_flag "iss-$i" "💳" "agy_credit_depleted" || true; done
}
agy_credit_clear_flags() {
    local i; declare -F clear_window_flag >/dev/null || return 0
    for i in ${1//,/ }; do clear_window_flag "iss-$i" "💳" "agy_credit_restored" || true; done
}

# agy_credit_note <issues-csv>: the one inbox note per episode.
agy_credit_note() {
    local issues="$1" body
    body="agy workers are stopped: the Gemini account's prepaid credit is depleted (HTTP 402, \"Your prepayment credits are depleted\", found in each container's cli.log). Affected issue(s): ${issues}. Their panes look idle; the agy processes are alive but every request fails. Dispatch is paused host-wide (reason agy-credit) and lifts by itself once a request succeeds, with a dispatch_pause_lifted note; the pause also expires after ${WATCH_AGY_CREDIT_PAUSE_SECS:-1800}s if recovery cannot be probed.
Operator: top up the Gemini account.
Then, for each affected issue: do NOT kill-worktree (uncommitted work is intact in the worktree and the claimed brief is still in .swarm/tasks/processing/). Re-send the work with requeue.sh iss-N <brief> (the brief text is in processing/), or restart the agy listener in the iss-N window."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        echo "[DRY] would write coord-inbox entry: trigger=agy_credit_depleted issues=$issues"
    elif coord_inbox_write agy_credit_depleted "$body"; then
        log_event coord.inbox.write "trigger=agy_credit_depleted issues=$issues"
    else
        echo "[$(date +%T)] WARN: failed to write coord-inbox agy_credit_depleted entry" >&2
        return 0
    fi
    coord_ring_doorbell agy_credit_depleted "issues=$issues"
}
