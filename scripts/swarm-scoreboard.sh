#!/usr/bin/env bash
#
# swarm-scoreboard.sh — Aggregate eval-log rows into a per-(agent, model)
# scoreboard.
#
# Eval-loop concept adopted from Nate B. Jones's ringer (its JSONL model log
# and `./ringer.py models` scoreboard, incl. the first_try_pass_rate metric).
# Original bash/jq implementation, no code copied — attribution and pointers
# in docs/ringer-adoptions.md #3.
#
# Rows come from worker-listener.sh, which appends one JSONL line per
# completed v2 task to .swarm/eval-log.jsonl in the worktree (or to
# $SWARM_EVAL_LOG). This script pools rows and answers: which (agent, model)
# combos actually pass their executed checks, how often on the first try,
# and how long they take. That makes model-default choices (e.g. "Sonnet 5
# for workers") empirically checkable instead of vibes.
#
# Usage:
#   swarm-scoreboard.sh [--json] [file-or-dir ...]
#
#   file args  — read as JSONL eval logs
#   dir args   — <dir>/.swarm/eval-log.jsonl plus <dir>'s OWN worktrees,
#                resolved via swarm_own_worktree_dirs() (issue #357 —
#                `git worktree list` against <dir>'s own repo, not a
#                name-glob under a shared parent dir a sibling project's
#                swarm can also populate under flat grouping):
#                <own-worktree>/.swarm/eval-log.jsonl
#   no args    — same scoping from the current directory
#   --json     — emit the aggregated groups as JSON instead of a table
#   --wakes    — instead of the eval scoreboard, count coordinator wakes per
#                day from events.log (file args are events.log files; dir args
#                use <dir>/.swarm/events.log). Counts coord.wake (typed
#                doorbell), coord.wake.waiter_rang and coord.wake.hook_rang,
#                the same set docs/quiet-wakes.md uses; items/urgent/batched
#                sum the ring lines' counters. QUIET counts coord.reply.quiet lines
#                (a one-line wake reply, logged by coord-hook.sh since #1091);
#                it is not part of WAKES, and older logs have none.
#   --night [YYYY-MM-DD]
#                per-hour row for one night (00:00-09:00 LOCAL, per $TZ) from
#                events.log: PRs created, worker starts, wakes delivered, wakes
#                skipped by reason (ADR-0008 D8, issue #900). Default night is
#                the most recent one whose 09:00 has passed. First line is a
#                CANARY when any hour has non-inbox_empty wake skips > 0 and
#                wakes delivered = 0 (skips other than inbox_empty mean the
#                inbox was non-empty: the Oct-14 dropped-wake pattern).
#                "PRs created" = distinct pr=N values first seen that hour
#                (events.log has no pr.created event; this is a proxy). Reads
#                only the swarm's own events.log. --json emits the rows.
#   --operator-gaps [--since YYYY-MM-DD] [--until YYYY-MM-DD]
#                how buried the operator's conversation gets (epic #1051 P3,
#                issue #1157), from the coordinator session TRANSCRIPT
#                (~/.claude/projects/<cwd-slug>/*.jsonl; dir args are mapped to
#                their slug dir, file args are read as transcripts; override the
#                root with $SWARM_TRANSCRIPT_ROOT). Per swarm and UTC day, over
#                the gaps between consecutive operator turns:
#                  operator_gap_turns_max   most assistant text turns in one gap
#                  operator_gap_lines_max   most assistant visible-text lines in one gap
#                  operator_gaps_over_screen gaps longer than 50 lines (1 screen)
#                plus gaps, median_turns, median_lines. A closed gap belongs to the
#                day of the operator turn that opens it. The still-open gap after the
#                last operator turn (the one the operator returns to; taken from the
#                transcript with the latest activity) is NOT in those columns: it is
#                reported as operator_gap_open_turns / operator_gap_open_lines per day
#                (assistant text on that day inside the open gap, so an away day shows
#                up on its own date) and as an "open_gap" summary per swarm (opened,
#                last_activity, age_hours between them, turns, lines, over_screen). An
#                operator turn is a non-sidechain user entry that is not a tool
#                result, doorbell ("Inbox:"), peer message (cross-session-message),
#                hook feedback, compaction summary or task-notification (the last
#                two are harness-written, not typed; a "# Skill — " prompt is a
#                self-review run, not the operator). Default window: last 7 days
#                to today; days without gaps and swarms without transcripts print
#                n/a. Read-only.
#   --overnight-rings [--since YYYY-MM-DD] [--until YYYY-MM-DD]
#                doorbell rings per swarm and night (epic #1051 acceptance 3,
#                issue #1164), from events.log (file args are events.log files;
#                dir args use <dir>/.swarm/events.log). Night D runs D 22:00 to
#                D+1 08:00 host-local (per $TZ). Per night:
#                  overnight_rings          coord.wake.doorbell events in the night
#                  overnight_ring_failures  coord.wake.doorbell_failed + coord.wake.fallback
#                  rings_total              doorbell events on local calendar day D
#                  over_target              overnight_rings > $SCOREBOARD_RING_TARGET
#                                           (default 20)
#                Default window: last 7 local days to today. --json emits the rows.
#
# Columns:
#   tasks     rows for the group
#   pass      outcome == "ok" AND check_exit == 0 (not explicitly blocked)
#   pass%     pass / tasks
#   1st-try%  passed without the retry-once kicking in
#   retries   rows where the retry fired
#   checked   rows that had an executed check at all
#   unchecked rows with no executed check (never counted as passes)
#   avg-s     mean duration_seconds
set -euo pipefail

command -v jq >/dev/null 2>&1 || { echo "swarm-scoreboard.sh: jq required" >&2; exit 1; }

JSON_OUT=0
WAKES=0
NIGHT=0
NIGHT_DATE=""
GAPS=0
RINGS=0
RING_TARGET="${SCOREBOARD_RING_TARGET:-20}"
GAPS_SINCE=""
GAPS_UNTIL=""
ARGS=()
while [ $# -gt 0 ]; do
    a="$1"; shift
    case "$a" in
        --json) JSON_OUT=1 ;;
        --wakes) WAKES=1 ;;
        --operator-gaps) GAPS=1 ;;
        --overnight-rings) RINGS=1 ;;
        --since) GAPS_SINCE="${1:-}"; shift || true ;;
        --until) GAPS_UNTIL="${1:-}"; shift || true ;;
        --night) NIGHT=1
                 # optional YYYY-MM-DD operand (local date of the night)
                 if [ $# -gt 0 ] && [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then NIGHT_DATE="$1"; shift; fi ;;
        -h|--help) sed -n '2,/^[^#]/{/^[^#]/!p}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) ARGS+=("$a") ;;
    esac
done
[ ${#ARGS[@]} -eq 0 ] && ARGS=(.)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Source the env loader to get swarm_own_worktree_dirs() (issue #357),
# scoped via `git worktree list` against each dir arg's own repo.
# shellcheck source=_load-env.sh
. "$SCRIPT_DIR/_load-env.sh" "${ARGS[0]}"

if [ "$GAPS" = "1" ]; then
    for d in "$GAPS_SINCE" "$GAPS_UNTIL"; do
        [ -z "$d" ] || [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "swarm-scoreboard.sh: bad date '$d' (want YYYY-MM-DD)" >&2; exit 1; }
    done
    [ -n "$GAPS_UNTIL" ] || GAPS_UNTIL=$(date -u +%F)
    [ -n "$GAPS_SINCE" ] || GAPS_SINCE=$(date -u -d "$GAPS_UNTIL -6 days" +%F)
    DAYS=()
    d="$GAPS_SINCE"
    while [ "$d" != "$(date -u -d "$GAPS_UNTIL +1 day" +%F)" ] && [ ${#DAYS[@]} -lt 400 ]; do
        DAYS+=("$d"); d=$(date -u -d "$d +1 day" +%F)
    done
    DAYS_JSON=$(printf '%s\n' "${DAYS[@]}" | jq -R . | jq -s .)
    TROOT="${SWARM_TRANSCRIPT_ROOT:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects}"

    # Per-file: ordered user/assistant entries -> one object per operator gap.
    # Operator turn rules are documented in the header (issue #1157).
    gaps_of_file() {
        jq -nR '
        def utext: .message.content
            | if type == "string" then .
              else ([.[]? | select(.type != "tool_result")
                     | if .type == "text" then .text else "[" + .type + "]" end] | join("\n")) end;
        def operator_turn:
            .type == "user" and (.isMeta != true) and (.isCompactSummary != true) and (.hookText == null)
            and (utext | . as $t | ($t | test("\\S"))
                 and ($t | test("^\\s*(Inbox:|Stop hook feedback:|This session is being continued|<task-notification>|# Skill — )") | not)
                 and ($t | contains("<cross-session-message") | not));
        def aturn: [.message.content[]? | select(.type == "text") | .text | select(test("\\S"))];
        [inputs | fromjson? | select(type == "object" and .isSidechain != true and (.timestamp | type) == "string")]
        | reduce .[] as $e ({gaps: [], cur: null};
            if $e | operator_turn then
                (if .cur != null then .gaps += [.cur] else . end)
                | .cur = {day: $e.timestamp[0:10], opened: $e.timestamp, last: $e.timestamp,
                         turns: 0, lines: 0, open: false, by_day: {}}
            elif .cur != null then
                .cur.last = $e.timestamp
                | if $e.type == "assistant" then
                    ($e | aturn) as $t
                    | if ($t | length) > 0 then
                        ([$t[] | sub("\\s+$"; "") | split("\n") | length] | add) as $n
                        | .cur.turns += 1 | .cur.lines += $n
                        | .cur.by_day[$e.timestamp[0:10]].turns += 1
                        | .cur.by_day[$e.timestamp[0:10]].lines += $n
                      else . end
                  else . end
            else . end)
        | (.gaps + (if .cur != null then [.cur + {open: true}] else [] end))[]' < "$1" | jq -c .
    }

    SWARM_ROWS=""
    for a in "${ARGS[@]}"; do
        if [ -d "$a" ]; then
            label=$(basename "$(cd "$a" && pwd -P)")
            slug=$(cd "$a" && pwd -P | sed 's|[/.]|-|g')
            tfiles=()
            if [ -d "$TROOT/$slug" ]; then
                while IFS= read -r f; do tfiles+=("$f"); done < <(find "$TROOT/$slug" -maxdepth 1 -name '*.jsonl' -type f -newermt "$GAPS_SINCE" | sort)
            fi
        elif [ -f "$a" ]; then
            label=$(basename "$a"); tfiles=("$a")
        elif [[ "$a" == /* ]]; then
            # Dir not on this host: still map its path to the transcript slug.
            label=$(basename "$a"); tfiles=()
            slug=$(printf '%s' "$a" | sed 's|[/.]|-|g')
            if [ -d "$TROOT/$slug" ]; then
                while IFS= read -r f; do tfiles+=("$f"); done < <(find "$TROOT/$slug" -maxdepth 1 -name '*.jsonl' -type f -newermt "$GAPS_SINCE" | sort)
            fi
        else
            label=$(basename "$a"); tfiles=()
        fi
        gaps="[]"
        if [ ${#tfiles[@]} -gt 0 ]; then
            gaps=$(for f in "${tfiles[@]}"; do gaps_of_file "$f"; done | jq -s '.')
        fi
        SWARM_ROWS+=$(jq -n --arg swarm "$label" --argjson gaps "$gaps" --argjson days "$DAYS_JSON" --argjson have "${#tfiles[@]}" '
            def median: sort | if length == 0 then null else (length as $n | if $n % 2 == 1 then .[($n - 1) / 2] else (.[$n / 2 - 1] + .[$n / 2]) / 2 end) end;
            def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
            # The open gap is the trailing gap of the transcript with the latest
            # activity: the operator is still away from it. Trailing gaps of older
            # sessions ended with the session and stay in the closed numbers.
            ($gaps | map(select(.open)) | max_by(.last)) as $o
            | ($gaps | map(select(. != $o))) as $closed
            | {swarm: $swarm, transcripts: $have,
               open_gap: (if $o == null then null else
                   {opened: $o.opened, last_activity: $o.last,
                    age_hours: ((($o.last | ts) - ($o.opened | ts)) / 360 | round / 10),
                    turns: $o.turns, lines: $o.lines, over_screen: ($o.lines > 50)} end),
               days: [$days[] as $d
                | ($closed | map(select(.day == $d))) as $g
                | ($o.by_day[$d]? // null) as $ob
                | (if $ob == null then {} else {operator_gap_open_turns: $ob.turns, operator_gap_open_lines: $ob.lines} end) as $open
                | (if ($g | length) == 0 then {day: $d, gaps: 0}
                   else {day: $d, gaps: ($g | length),
                         operator_gap_turns_max: ($g | map(.turns) | max),
                         operator_gap_lines_max: ($g | map(.lines) | max),
                         operator_gaps_over_screen: ($g | map(select(.lines > 50)) | length),
                         median_turns: ($g | map(.turns) | median),
                         median_lines: ($g | map(.lines) | median)} end) + $open]}' -c)$'\n'
    done
    if [ "$JSON_OUT" = "1" ]; then
        printf '%s' "$SWARM_ROWS" | jq -s --argjson since "\"$GAPS_SINCE\"" '{screen_lines: 50, swarms: .}'
        exit 0
    fi
    {
        echo "SWARM|DAY|GAPS|operator_gap_turns_max|operator_gap_lines_max|operator_gaps_over_screen|MEDIAN_TURNS|MEDIAN_LINES|operator_gap_open_turns|operator_gap_open_lines"
        printf '%s' "$SWARM_ROWS" | jq -r '
            . as $s | .days[]
            | [$s.swarm, .day, (if $s.transcripts == 0 then "n/a" else .gaps end),
               (.operator_gap_turns_max // "n/a"), (.operator_gap_lines_max // "n/a"),
               (.operator_gaps_over_screen // "n/a"), (.median_turns // "n/a"), (.median_lines // "n/a"),
               (.operator_gap_open_turns // "-"), (.operator_gap_open_lines // "-")]
            | join("|")'
    } | column -t -s'|'
    echo ""
    echo "Gaps between consecutive operator turns, from coordinator transcripts under $TROOT (UTC days)."
    echo "Over screen = more than 50 assistant text lines in one gap. n/a = no transcript or no closed gap that day."
    echo "open_* = assistant turns/lines that day inside the gap still open (after the operator's last turn); - = none."
    printf '%s' "$SWARM_ROWS" | jq -r '
        .swarm + ": " + (if .open_gap == null then "no open gap"
            else "OPEN GAP since operator turn " + .open_gap.opened + " (" + (.open_gap.age_hours | tostring)
                 + "h to last activity " + .open_gap.last_activity + "): " + (.open_gap.turns | tostring)
                 + " turns, " + (.open_gap.lines | tostring) + " lines" + (if .open_gap.over_screen then " (over one screen)" else "" end) end)'
    exit 0
fi

if [ "$RINGS" = "1" ]; then
    # Overnight doorbell rings per swarm (epic #1051 P2/P3, issue #1164).
    [[ "$RING_TARGET" =~ ^[0-9]+$ ]] || { echo "swarm-scoreboard.sh: SCOREBOARD_RING_TARGET must be a whole number, got '$RING_TARGET'" >&2; exit 1; }
    for d in "$GAPS_SINCE" "$GAPS_UNTIL"; do
        [ -z "$d" ] || [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "swarm-scoreboard.sh: bad date '$d' (want YYYY-MM-DD)" >&2; exit 1; }
    done
    [ -n "$GAPS_UNTIL" ] || GAPS_UNTIL=$(date +%F)
    [ -n "$GAPS_SINCE" ] || GAPS_SINCE=$(date -d "$GAPS_UNTIL -6 days" +%F)
    DAYS=()
    d="$GAPS_SINCE"
    while [ "$d" != "$(date -d "$GAPS_UNTIL +1 day" +%F)" ] && [ ${#DAYS[@]} -lt 400 ]; do
        DAYS+=("$d"); d=$(date -d "$d +1 day" +%F)
    done
    DAYS_JSON=$(printf '%s\n' "${DAYS[@]}" | jq -R . | jq -s .)
    SWARM_ROWS=""
    for a in "${ARGS[@]}"; do
        if [ -f "$a" ]; then label=$(basename "$a"); elog="$a"
        elif [ -d "$a" ]; then label=$(basename "$(cd "$a" && pwd -P)"); elog="$a/.swarm/events.log"
        else label=$(basename "$a"); elog=""; echo "swarm-scoreboard.sh: no such file or dir: $a" >&2; fi
        have=0; [ -n "$elog" ] && [ -f "$elog" ] && have=1
        [ "$have" = "1" ] || elog=/dev/null
        # Line shape: "<ISO-UTC-ts>  <event> [k=v ...]". Night D = D 22:00 to
        # D+1 08:00 host-local time (per $TZ); rings_total = local calendar day D.
        SWARM_ROWS+=$(jq -R -s -c --arg swarm "$label" --argjson days "$DAYS_JSON" --argjson have "$have" --argjson target "$RING_TARGET" '
            def prevday: (. + "T12:00:00Z" | fromdateiso8601 - 86400 | strftime("%Y-%m-%d"));
            [split("\n")[]
             | capture("^(?<ts>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8})Z\\s+(?<ev>coord\\.wake\\.(?:doorbell|doorbell_failed|fallback))(?:\\s|$)")
             | (.ts + "Z" | fromdateiso8601 | localtime | strftime("%Y-%m-%d %H")) as $lh
             | {ev, date: $lh[0:10], hour: ($lh[11:13] | tonumber)}
             | .night = (if .hour >= 22 then .date elif .hour < 8 then (.date | prevday) else null end)] as $evs
            | {swarm: $swarm, event_logs: $have, target: $target,
               days: [$days[] as $d
                | {day: $d,
                   overnight_rings: ($evs | map(select(.ev == "coord.wake.doorbell" and .night == $d)) | length),
                   overnight_ring_failures: ($evs | map(select(.ev != "coord.wake.doorbell" and .night == $d)) | length),
                   rings_total: ($evs | map(select(.ev == "coord.wake.doorbell" and .date == $d)) | length)}
                | .over_target = (.overnight_rings > $target)]}' < "$elog")$'\n'
    done
    if [ "$JSON_OUT" = "1" ]; then
        printf '%s' "$SWARM_ROWS" | jq -s --argjson t "$RING_TARGET" '{ring_target: $t, swarms: .}'
        exit 0
    fi
    {
        echo "SWARM|NIGHT|overnight_rings|overnight_ring_failures|rings_total|over_target"
        printf '%s' "$SWARM_ROWS" | jq -r '
            . as $s | .days[]
            | [$s.swarm, .day, (if $s.event_logs == 0 then "n/a" else .overnight_rings end),
               (if $s.event_logs == 0 then "n/a" else .overnight_ring_failures end),
               (if $s.event_logs == 0 then "n/a" else .rings_total end),
               (if $s.event_logs == 0 then "n/a" elif .over_target then "OVER" else "no" end)]
            | join("|")'
    } | column -t -s'|'
    echo ""
    echo "Overnight rings = coord.wake.doorbell events 22:00-08:00 host-local (TZ=${TZ:-system}), counted against the night that starts that evening (NIGHT)."
    echo "overnight_ring_failures = coord.wake.doorbell_failed + coord.wake.fallback in the same night. rings_total = doorbell events on that calendar day."
    echo "OVER = more than $RING_TARGET overnight rings (SCOREBOARD_RING_TARGET). n/a = no events.log."
    exit 0
fi

if [ "$NIGHT" = "1" ]; then
    EVENT_LOGS=()
    for a in "${ARGS[@]}"; do
        if [ -f "$a" ]; then EVENT_LOGS+=("$a")
        elif [ -d "$a" ] && [ -f "$a/.swarm/events.log" ]; then EVENT_LOGS+=("$a/.swarm/events.log")
        else echo "swarm-scoreboard.sh: no events.log at: $a" >&2; fi
    done
    [ ${#EVENT_LOGS[@]} -gt 0 ] || { echo "No events.log found." >&2; exit 1; }
    if [ -z "$NIGHT_DATE" ]; then
        if [ "$(date +%-H)" -ge 9 ]; then NIGHT_DATE=$(date +%F); else NIGHT_DATE=$(date -d yesterday +%F); fi
    fi
    # Line shape: "<ISO-UTC-ts>  <event> [k=v ...]". Bucket by local hour.
    NIGHT_AGG=$(cat "${EVENT_LOGS[@]}" | jq -R -s --arg night "$NIGHT_DATE" '
        [split("\n")[]
         | capture("^(?<ts>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8})Z\\s+(?<ev>\\S+)(?:\\s+(?<rest>.*))?$")
         | .rest = (.rest // "")
         | (.ts + "Z" | fromdateiso8601 | localtime | strftime("%Y-%m-%d %H")) as $lh
         | select(($lh | .[0:10]) == $night and (($lh | .[11:13] | tonumber) < 9))
         | .hour = ($lh | .[11:13] | tonumber)
         | .pr = ((.rest | capture("(?:^| )pr=(?<n>[0-9]+)") | .n) // null)
         | .reason = ((.rest | capture("(?:^| )reason=(?<r>[A-Za-z0-9_]+)") | .r) // "unknown")] as $evs
        | ([$evs[] | select(.pr != null) | {pr, hour}] | group_by(.pr) | map(min_by(.hour))) as $firstpr
        | [range(0; 9) as $h
           | ($evs | map(select(.hour == $h))) as $e
           | {hour: $h,
              prs: ($firstpr | map(select(.hour == $h)) | length),
              starts: ($e | map(select(.ev == "worker.start")) | length),
              delivered: ($e | map(select(.ev == "coord.wake" or .ev == "coord.wake.waiter_rang" or .ev == "coord.wake.hook_rang")) | length),
              skipped: ($e | map(select(.ev == "coord.wake.skip")) | group_by(.reason) | map({key: .[0].reason, value: length}) | from_entries)}
           | .skipped_total = ([.skipped[]] | add // 0)
           | .skipped_inbox = (.skipped_total - (.skipped.inbox_empty // 0))
           | .canary = (.skipped_inbox > 0 and .delivered == 0)]')
    CANARY_HOURS=$(printf '%s\n' "$NIGHT_AGG" | jq -r '[.[] | select(.canary) | "0\(.hour):00"] | join(", ")')
    if [ "$JSON_OUT" = "1" ]; then
        printf '%s\n' "$NIGHT_AGG" | jq --arg n "$NIGHT_DATE" '{night: $n, canary: (map(.canary) | any), hours: .}'
        exit 0
    fi
    if [ -n "$CANARY_HOURS" ]; then
        echo "CANARY: dropped wakes on $NIGHT_DATE in hour(s) $CANARY_HOURS (skips > 0, 0 delivered, inbox non-empty): ADR-0008 F2 pattern"
    else
        echo "Canary: clear for night $NIGHT_DATE (no hour with wake skips and 0 wakes delivered)"
    fi
    echo ""
    {
        echo "HOUR|PRS|STARTS|WAKES|SKIPPED|SKIP-REASONS"
        printf '%s\n' "$NIGHT_AGG" | jq -r '.[] |
            [(("0" + (.hour | tostring))[-2:] + ":00"), .prs, .starts, .delivered, .skipped_total,
             (if .skipped_total == 0 then "-" else (.skipped | to_entries | map("\(.key)=\(.value)") | join(" ")) end)]
            | join("|")'
    } | column -t -s'|'
    echo ""
    echo "Local night 00:00-09:00 (TZ=${TZ:-system}). PRS = distinct pr=N first seen that hour (proxy: no pr.created event)."
    exit 0
fi

if [ "$WAKES" = "1" ]; then
    EVENT_LOGS=()
    for a in "${ARGS[@]}"; do
        if [ -f "$a" ]; then
            EVENT_LOGS+=("$a")
        elif [ -d "$a" ]; then
            [ -f "$a/.swarm/events.log" ] && EVENT_LOGS+=("$a/.swarm/events.log")
        else
            echo "swarm-scoreboard.sh: no such file or dir: $a" >&2
        fi
    done
    if [ ${#EVENT_LOGS[@]} -eq 0 ]; then
        echo "No events.log found. Pass events.log files or project dirs as args." >&2
        exit 1
    fi
    # Line shape: "<ISO-ts>  <event> [k=v ...]" (log_event in coord-hook.sh).
    WAKE_AGG=$(cat "${EVENT_LOGS[@]}" | jq -R -s '
        def kv($k): (capture("(?:^| )" + $k + "=(?<v>[0-9]+)") | .v | tonumber) // 0;
        [split("\n")[]
         | capture("^(?<day>[0-9]{4}-[0-9]{2}-[0-9]{2})T\\S+\\s+(?<ev>coord\\.wake(?:\\.waiter_rang|\\.hook_rang)?|coord\\.reply\\.quiet)(?:\\s+(?<rest>.*))?$")
         | .rest = (.rest // "")]
        | group_by(.day)
        | map({
            day: .[0].day,
            wakes: (map(select(.ev != "coord.reply.quiet")) | length),
            quiet: (map(select(.ev == "coord.reply.quiet")) | length),
            typed: (map(select(.ev == "coord.wake")) | length),
            waiter: (map(select(.ev == "coord.wake.waiter_rang")) | length),
            hook: (map(select(.ev == "coord.wake.hook_rang")) | length),
            items: (map(.rest | kv("items")) | add),
            urgent: (map(.rest | kv("urgent")) | add),
            batched: (map(.rest | kv("batched")) | add)
          })')
    if [ "$JSON_OUT" = "1" ]; then
        printf '%s\n' "$WAKE_AGG" | jq '{days: ., total_wakes: (map(.wakes) | add // 0),
            quiet_vs_full: "quiet = coord.reply.quiet lines (one-line wake replies, logged since #1091); older logs have none, so quiet may undercount"}'
        exit 0
    fi
    echo "Events logs: ${#EVENT_LOGS[@]} file(s)"
    echo ""
    {
        echo "DAY|WAKES|QUIET|TYPED|WAITER|HOOK|ITEMS|URGENT|BATCHED"
        printf '%s\n' "$WAKE_AGG" | jq -r '.[] |
            [.day, .wakes, .quiet, .typed, .waiter, .hook, .items, .urgent, .batched] | join("|")'
        printf '%s\n' "$WAKE_AGG" | jq -r '"TOTAL|\(map(.wakes) | add // 0)|\(map(.quiet) | add // 0)|\(map(.typed) | add // 0)|\(map(.waiter) | add // 0)|\(map(.hook) | add // 0)|\(map(.items) | add // 0)|\(map(.urgent) | add // 0)|\(map(.batched) | add // 0)"'
    } | column -t -s'|'
    echo ""
    echo "QUIET counts coord.reply.quiet lines: one-line wake replies (opens \"Woke for:\", at most 2 lines),"
    echo "logged by coord-hook.sh since #1091. Older logs have none, so quiet may undercount; the rest"
    echo "are full replies. URGENT/BATCHED are a proxy for which wakes needed one. See docs/quiet-wakes.md."
    exit 0
fi

# Collect log files from file/dir args
LOGS=()
for a in "${ARGS[@]}"; do
    if [ -f "$a" ]; then
        LOGS+=("$a")
    elif [ -d "$a" ]; then
        [ -f "$a/.swarm/eval-log.jsonl" ] && LOGS+=("$a/.swarm/eval-log.jsonl")
        while IFS= read -r wt; do
            [ -n "$wt" ] || continue
            [ -f "$wt/.swarm/eval-log.jsonl" ] && LOGS+=("$wt/.swarm/eval-log.jsonl")
        done < <(swarm_own_worktree_dirs "$a")
    else
        echo "swarm-scoreboard.sh: no such file or dir: $a" >&2
    fi
done

if [ ${#LOGS[@]} -eq 0 ]; then
    echo "No eval logs found. Workers write .swarm/eval-log.jsonl per worktree" >&2
    echo "(or \$SWARM_EVAL_LOG). Pass files or project/worktree dirs as args." >&2
    exit 1
fi

AGG=$(cat "${LOGS[@]}" | jq -s '
    def passed: .outcome == "ok" and .check_exit == 0 and .task_state != "blocked";
    map(select(type == "object"))
    | group_by([.agent, .model])
    | map({
        agent: .[0].agent,
        model: (.[0].model // "-"),
        tasks: length,
        pass: (map(select(passed)) | length),
        pass_rate: ((map(select(passed)) | length) / length),
        first_try_pass_rate:
            ((map(select(passed and (.retried | not))) | length) / length),
        retries: (map(select(.retried)) | length),
        checked: (map(select((.check_exit | type) == "number")) | length),
        unchecked: (map(select((.check_exit | type) != "number")) | length),
        avg_duration_s: ((map(.duration_seconds) | add / length) * 10 | round / 10)
      })
    | sort_by(-.first_try_pass_rate, -.tasks)')

if [ "$JSON_OUT" = "1" ]; then
    printf '%s\n' "$AGG"
    exit 0
fi

echo "Eval logs: ${#LOGS[@]} file(s), $(cat "${LOGS[@]}" | wc -l) row(s)"
echo ""
{
    echo "AGENT|MODEL|TASKS|PASS|PASS%|1ST-TRY%|RETRIES|CHECKED|UNCHECKED|AVG-S"
    printf '%s\n' "$AGG" | jq -r '.[] |
        [.agent, .model, .tasks, .pass,
         ((.pass_rate * 100) | round | tostring) + "%",
         ((.first_try_pass_rate * 100) | round | tostring) + "%",
         .retries, .checked, .unchecked, .avg_duration_s]
        | join("|")'
} | column -t -s'|'
