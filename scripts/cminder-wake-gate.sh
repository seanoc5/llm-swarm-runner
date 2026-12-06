#!/usr/bin/env bash
#
# cminder-wake-gate.sh — ring the coordinator only when corpusminder's wake gate
# says WAKE (issue #1087; the corpusminder side is corpusminder-spring #3625,
# docs/api/swarm-integration.md section 11).
#
#   cminder-wake-gate.sh poll  [--project DIR]   fetch new decisions into .swarm/ (the only
#                                                command that calls corpusminder; the watcher
#                                                runs it in its detached events pass)
#   cminder-wake-gate.sh check [--project DIR]   print the verdict (cached, no network) for the inbox items
#                                                not yet rung for: ring | wait | record
#   cminder-wake-gate.sh ring  [--project DIR]   a doorbell is going out now: print the
#                                                WAKE briefs (maybe nothing), log the
#                                                decision or the fallback; remember the items
#   cminder-wake-gate.sh commit [--project DIR]  the doorbell was delivered: mark those items rung
#                                                (never called after a failed or deferred delivery)
#   cminder-wake-gate.sh skip  [--project DIR]   every item was RECORD / ASK_OPERATOR:
#                                                log it and mark the items done, no doorbell
#                                                (exit 3 if the verdict is no longer record)
#
# Opt-in: CMINDER_WAKE_GATE=1 in <project>/.swarm/.env (default 0). With it off,
# check always prints "ring", ring prints nothing, and nothing is called or logged:
# the watcher behaves exactly as before. The gate also needs what the events mirror
# needs (NEEDS_YOU_BACKEND=corpusminder, CMINDER_EVENTS=1, CMINDER_URL,
# CMINDER_API_KEY, CMINDER_FORUM_ID), since corpusminder decides on mirrored events.
#
# Items are the unarchived coord-inbox files (<project>/.swarm/coord-inbox/*.md); a
# decision covers one when its eventKeys holds the file name (the eventKey
# cminder-events.sh posts). Verdict, for the items not yet rung for or skipped:
#   - any item covered by a WAKE decision            -> ring (with that brief)
#   - any item uncovered and younger than the timeout -> wait
#   - any item uncovered past the timeout            -> ring (fallback: timeout)
#   - every item covered, none WAKE                  -> record (no doorbell)
# Fail open: a failed poll (unreachable, 4xx, 5xx, bad JSON), the gate reported off
# by GET .../swarm-wake-gate, or a missing setting is "ring" at once. Every fallback
# ring is logged to events.log as coord.wake.gate_fallback with its reason.
#
# State in <project>/.swarm/: cminder-wake-cursor (feed cursor),
# cminder-wake-decisions.jsonl (id, decision, eventKeys, brief; last 2000),
# cminder-wake-poll (last poll result), cminder-wake-gate-state (gate on/off/unknown),
# cminder-wake-done (inbox file names already rung for or skipped), cminder-wake-ringing
# (names a ring is delivering; moved to done by commit).
# Knobs: CMINDER_WAKE_GATE_TIMEOUT_SECS (300), CMINDER_WAKE_GATE_STALE_SECS (120, how old the
# last poll may be before check/ring/skip fail open with reason=poll_stale), CMINDER_WAKE_GATE_HTTP_TIMEOUT_SECS (5),
# CMINDER_WAKE_GATE_STATE_SECS (300, how long the gate on/off answer is trusted),
# CMINDER_WAKE_GATE_BRIEF_MAX_CHARS (2000).
#
# Briefs come back through the same credential filter as outgoing events
# (_cminder-scrub.sh); the API key is only ever sent as a header, never logged.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "cminder-wake-gate: $*" >&2; exit 2; }

cmd="${1:-}"
[ -n "$cmd" ] || die "usage: cminder-wake-gate.sh poll|check|ring|commit|skip [--project DIR]"
shift
project="${CLAUDE_PROJECT_DIR:-$PWD}"
while [ $# -gt 0 ]; do
    case "$1" in
        --project) project="${2-}"; shift 2 ;;
        *) die "unknown argument $1" ;;
    esac
done
case "$cmd" in poll|check|ring|commit|skip) ;; *) die "unknown command $cmd (poll, check, ring, commit, skip)" ;; esac
project="$(cd "$project" && pwd)" || die "no such project $project"

# shellcheck source=scripts/_load-env.sh
. "$SELF_DIR/_load-env.sh" "$project"
# shellcheck source=scripts/_cminder-scrub.sh
. "$SELF_DIR/_cminder-scrub.sh"
# shellcheck source=scripts/_cminder-auth.sh
. "$SELF_DIR/_cminder-auth.sh"

# Switch off (the default): the old behaviour, silently.
if [ "${CMINDER_WAKE_GATE:-0}" != 1 ]; then
    [ "$cmd" = check ] && echo ring
    exit 0
fi

swarm_dir="$project/.swarm"
inbox="${COORD_INBOX_DIR:-$swarm_dir/coord-inbox}"
events_log="${EVENTS_LOG:-$swarm_dir/events.log}"
cursor_file="$swarm_dir/cminder-wake-cursor"
decisions="$swarm_dir/cminder-wake-decisions.jsonl"
poll_file="$swarm_dir/cminder-wake-poll"
state_file="$swarm_dir/cminder-wake-gate-state"
done_file="$swarm_dir/cminder-wake-done"
ringing_file="$swarm_dir/cminder-wake-ringing"
timeout_s="${CMINDER_WAKE_GATE_TIMEOUT_SECS:-300}"
stale_s="${CMINDER_WAKE_GATE_STALE_SECS:-120}"
http_timeout="${CMINDER_WAKE_GATE_HTTP_TIMEOUT_SECS:-5}"
state_secs="${CMINDER_WAKE_GATE_STATE_SECS:-300}"
brief_max="${CMINDER_WAKE_GATE_BRIEF_MAX_CHARS:-2000}"
mkdir -p "$swarm_dir" 2>/dev/null || true

log_event() {
    local cat="$1"; shift
    printf '%s  %-15s %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$cat" "$*" >> "$events_log" 2>/dev/null || true
}

# Why the gate cannot work at all (printed), or nothing when it can.
not_configured() {
    [ "${NEEDS_YOU_BACKEND:-file}" = corpusminder ] || { echo "backend_not_corpusminder"; return; }
    [ "${CMINDER_EVENTS:-0}" = 1 ] || { echo "events_off"; return; }
    { [ -n "${CMINDER_URL:-}" ] && [ -n "${CMINDER_API_KEY:-}" ] && [ -n "${CMINDER_FORUM_ID:-}" ]; } || { echo "cminder_settings_missing"; return; }
    command -v jq >/dev/null 2>&1 || { echo "jq_missing"; return; }
    command -v curl >/dev/null 2>&1 || { echo "curl_missing"; return; }
}

base_url() { printf '%s/api/v1/forums/%s' "${CMINDER_URL%/}" "$CMINDER_FORUM_ID"; }

# http_get <url> <out-file> [curl args...] -> prints the HTTP code (000 = no answer).
http_get() {
    local url="$1" out="$2" code; shift 2
    code="$(curl -sS --max-time "$http_timeout" -o "$out" -w '%{http_code}' \
            -K <(cminder_auth_config) -H "Accept: application/json" \
            "$@" "$url" 2>/dev/null)" || code=000
    [[ "$code" =~ ^[0-9]{3}$ ]] || code=000
    printf '%s' "$code"
}

# The gate on/off answer (GET .../swarm-wake-gate, global ADMIN only). on, off, or
# unknown (403/404 for a non-ADMIN key, or any error: then the timeout decides).
refresh_gate_state() {
    local now since=0 tmp code st
    now=$(date +%s)
    read -r _ since 2>/dev/null < "$state_file" || since=0
    [[ "$since" =~ ^[0-9]+$ ]] || since=0
    [ $((now - since)) -ge "$state_secs" ] || return 0
    tmp="$(mktemp)"
    code="$(http_get "$(base_url)/swarm-wake-gate" "$tmp")"
    st=unknown
    if [ "$code" = 200 ]; then
        case "$(jq -r 'if (.globalEnabled == true) and (.effective.enabled == true) then "on" elif (.globalEnabled == false) or (.effective.enabled == false) then "off" else "unknown" end' "$tmp" 2>/dev/null)" in
            on) st=on ;; off) st=off ;;
        esac
    fi
    rm -f "$tmp"
    printf '%s %s\n' "$st" "$now" > "$state_file" 2>/dev/null || true
}

# One poll of the decisions feed, under a lock (two events passes may overlap).
# Writes "ok <epoch>" or "error <reason> <epoch>" to poll_file.
poll() {
    local lock="$swarm_dir/cminder-wake-gate.lock"
    exec 8>"$lock" || return 0
    flock -w "$((http_timeout + 2))" 8 || return 0
    refresh_gate_state
    local cursor after ts id epoch tmp code page=0 rows last now
    now=$(date +%s)
    cursor="$(cat "$cursor_file" 2>/dev/null)" || cursor=""
    [[ "$cursor" =~ ^([^,]+),([0-9]+)$ ]] || cursor="1970-01-01T00:00:00Z,0"
    ts="${cursor%,*}"; id="${cursor##*,}"
    after="$cursor"
    # Rewind a few seconds and de-dupe by id (section 11: same rules as swarm events):
    # a decision committed late with an earlier createdAt is not skipped.
    if [ "$ts" != "1970-01-01T00:00:00Z" ] && epoch="$(date -u -d "$ts" +%s 2>/dev/null)"; then
        after="$(date -u -d "@$((epoch - 10))" +%Y-%m-%dT%H:%M:%SZ),0"
    fi
    tmp="$(mktemp)"
    while [ "$page" -lt 10 ]; do
        page=$((page + 1))
        code="$(http_get "$(base_url)/swarm-wake-decisions" "$tmp" -G --data-urlencode "after=$after" --data-urlencode "limit=500")"
        if [ "$code" != 200 ]; then
            [ "$code" = 000 ] && code=unreachable || code="http_$code"
            printf 'error %s %s\n' "$code" "$now" > "$poll_file"
            rm -f "$tmp"; return 0
        fi
        if ! rows="$(jq -c 'if type == "array" then .[] | {id, decision, eventKeys: (.eventKeys // []), brief: (.brief // ""), cursor} else error("not a list") end' "$tmp" 2>/dev/null)"; then
            printf 'error bad_json %s\n' "$now" > "$poll_file"
            rm -f "$tmp"; return 0
        fi
        [ -n "$rows" ] || break
        local known
        known="$(jq -r '.id' "$decisions" 2>/dev/null | sort -u)" || known=""
        while IFS= read -r row; do
            [ -n "$row" ] || continue
            rid="$(jq -r '.id' <<<"$row")"
            grep -qxF -- "$rid" <<<"$known" && continue
            # Scrub the brief line by line before it is stored or ever typed.
            brief="$(jq -r '.brief' <<<"$row" | cminder_scrub)"
            jq -c --arg b "$brief" '{id, decision, eventKeys, brief: $b}' <<<"$row" >> "$decisions"
            known="$known"$'\n'"$rid"
        done <<<"$rows"
        last="$(tail -n 1 <<<"$rows" | jq -r '.cursor // empty')"
        [ -n "$last" ] && printf '%s\n' "$last" > "$cursor_file"
        [ "$(wc -l <<<"$rows")" -ge 500 ] && [ -n "$last" ] || break
        after="$last"
    done
    rm -f "$tmp"
    if [ -f "$decisions" ] && [ "$(wc -l < "$decisions")" -gt 2000 ]; then
        tail -n 2000 "$decisions" > "$decisions.tmp" && mv -f "$decisions.tmp" "$decisions"
    fi
    printf 'ok %s\n' "$now" > "$poll_file"
}

# Inbox file names not yet rung for or skipped, oldest first, as "<mtime> <name>".
pending_items() {
    local f name
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        name="$(basename "$f")"
        grep -qxF -- "$name" "$done_file" 2>/dev/null && continue
        printf '%s %s\n' "$(stat -c %Y "$f" 2>/dev/null || date +%s)" "$name"
    done < <(find "$inbox" -maxdepth 1 -name '*.md' -type f 2>/dev/null | sort)
}

# classify: sets FAIL (fallback reason or empty), WAKE_IDS, OTHER_IDS, WAITING,
# EXPIRED, ITEMS (names) for the pending items. Never polls (issue #1109): it reads
# what the last "poll" left behind, so the watcher tick and the doorbell never wait on
# corpusminder. A poll older than CMINDER_WAKE_GATE_STALE_SECS fails open; no poll
# yet means every item is still waiting for its decision.
classify() {
    FAIL=""; WAKE_IDS=""; OTHER_IDS=""; WAITING=0; EXPIRED=0; ITEMS=""
    local now last_at=0 st name mtime hit pending
    now=$(date +%s)
    pending="$(pending_items)"
    ITEMS="$(cut -d' ' -f2- <<<"$pending" | tr '\n' ' ' | sed 's/ *$//')"
    # Nothing new to decide: no call at all.
    [ -n "$ITEMS" ] || return 0
    FAIL="$(not_configured)"
    [ -z "$FAIL" ] || return 0
    local p_state p_reason p_at
    read -r p_state p_reason p_at 2>/dev/null < "$poll_file" || p_state=""
    [ "$p_state" = ok ] && last_at="$p_reason" || last_at="${p_at:-0}"
    [[ "$last_at" =~ ^[0-9]+$ ]] || last_at=0
    if [ -n "$p_state" ]; then
        if [ "$p_state" != ok ]; then FAIL="${p_reason:-no_poll}"; return 0; fi
        if [ $((now - last_at)) -ge "$stale_s" ]; then FAIL="poll_stale"; return 0; fi
    fi
    read -r st _ 2>/dev/null < "$state_file" || st=unknown
    if [ "$st" = off ]; then FAIL="gate_off"; return 0; fi
    while read -r mtime name; do
        [ -n "$name" ] || continue
        hit="$(jq -r --arg k "$name" 'select(.eventKeys | index($k)) | "\(.id) \(.decision)"' "$decisions" 2>/dev/null)"
        if [ -z "$hit" ]; then
            if [ $((now - mtime)) -ge "$timeout_s" ]; then EXPIRED=$((EXPIRED + 1)); else WAITING=$((WAITING + 1)); fi
            continue
        fi
        while read -r hid hdec; do
            if [ "$hdec" = WAKE ]; then WAKE_IDS="$WAKE_IDS $hid"; else OTHER_IDS="$OTHER_IDS $hid"; fi
        done <<<"$hit"
    done <<<"$pending"
    WAKE_IDS="$(tr ' ' '\n' <<<"$WAKE_IDS" | sed '/^$/d' | sort -un | tr '\n' ' ' | sed 's/ $//')"
    OTHER_IDS="$(tr ' ' '\n' <<<"$OTHER_IDS" | sed '/^$/d' | sort -un | tr '\n' ' ' | sed 's/ $//')"
}

# verdict: ring | wait | record, from classify's results.
verdict() {
    if [ -n "$FAIL" ] || [ -z "$ITEMS" ] || [ -n "$WAKE_IDS" ] || [ "$EXPIRED" -gt 0 ]; then echo ring
    elif [ "$WAITING" -gt 0 ]; then echo wait
    else echo record
    fi
}

item_count() { [ -n "$ITEMS" ] && wc -w <<<"$ITEMS" | tr -d ' ' || echo 0; }

mark_done() {
    local n
    for n in $ITEMS; do printf '%s\n' "$n" >> "$done_file"; done
    # Keep only names still in the inbox (archived items never come back).
    if [ -f "$done_file" ]; then
        local keep="$done_file.tmp"
        : > "$keep"
        while IFS= read -r n; do
            [ -n "$n" ] && [ -e "$inbox/$n" ] && printf '%s\n' "$n" >> "$keep"
        done < <(sort -u "$done_file")
        mv -f "$keep" "$done_file"
    fi
}

case "$cmd" in
    poll)
        [ -z "$(not_configured)" ] && poll
        ;;
    check)
        classify
        verdict
        ;;
    ring)
        classify
        [ -n "$ITEMS" ] || exit 0
        if [ -n "$FAIL" ]; then
            log_event coord.wake.gate_fallback "reason=$FAIL items=$(item_count)"
        elif [ -n "$WAKE_IDS" ]; then
            log_event coord.wake.gate_wake "decisions=${WAKE_IDS// /,} items=$(item_count) waiting=$WAITING"
            brief=""
            for id in $WAKE_IDS; do
                b="$(jq -r --argjson i "$id" 'select(.id == $i) | .brief' "$decisions" 2>/dev/null)"
                [ -n "$b" ] && brief="$brief$b"$'\n'
            done
            brief="$(printf '%s' "$brief" | cminder_scrub)"
            [ -n "$brief" ] && printf 'corpusminder wake brief:\n%s\n' "${brief:0:$brief_max}"
        elif [ "$EXPIRED" -gt 0 ]; then
            log_event coord.wake.gate_fallback "reason=timeout timeout=${timeout_s}s expired=$EXPIRED items=$(item_count)"
        else
            # The watcher rings anyway (another path, or the gate's answer changed
            # between check and ring): say so, the decision said otherwise.
            log_event coord.wake.gate_fallback "reason=rung_without_wake decisions=${OTHER_IDS// /,} waiting=$WAITING items=$(item_count)"
        fi
        # Not marked rung yet: the caller commits after the doorbell was delivered.
        printf '%s\n' $ITEMS | tr ' ' '\n' | sed '/^$/d' > "$ringing_file"
        ;;
    commit)
        # The doorbell was delivered (llm-start.sh rc 0): now the items it rang for count
        # as rung. A failed or deferred delivery never commits, so the next ring still
        # carries them.
        [ -s "$ringing_file" ] || exit 0
        ITEMS="$(tr '\n' ' ' < "$ringing_file")"
        mark_done
        rm -f "$ringing_file"
        ;;
    skip)
        # Exit 3 (nothing marked) when the answer is no longer "record": a new item
        # arrived or a decision changed since check; the caller then rings as usual.
        classify
        [ "$(verdict)" = record ] || exit 3
        log_event coord.wake.gate_skip "decisions=${OTHER_IDS// /,} items=$(item_count)"
        mark_done
        ;;
esac
exit 0
