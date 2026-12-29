#!/usr/bin/env bash
#
# cminder-events.sh — mirror a swarm's coord-inbox items and worker outcomes to
# its corpusminder forum (issue #862, stage B1 of the coordinator-in-corpusminder
# experiment; the receiving endpoint is corpusminder-spring #2220).
#
#   cminder-events.sh sweep [--project DIR]
#
# Opt-in: does nothing unless NEEDS_YOU_BACKEND=corpusminder AND CMINDER_EVENTS=1
# (default 0) AND CMINDER_URL / CMINDER_API_KEY / CMINDER_FORUM_ID are set.
# coordinator-watch.sh runs `sweep` on a timer (WATCH_CMINDER_EVENTS_SECS).
#
# Each sweep:
#   1. finds coord-inbox items (<project>/.swarm/coord-inbox/ and processed/) and
#      worker outcome JSON (<worktrees>/wt-issue-*/.swarm/tasks/done/*.{ok,err}.json)
#      modified within CMINDER_EVENTS_MAX_AGE_DAYS (default 2) that were not sent;
#   2. writes one request body per new item to <project>/.swarm/cminder-events-spool/;
#   3. POSTs spooled bodies to $CMINDER_URL/api/v1/forums/$CMINDER_FORUM_ID/swarm-events,
#      oldest first. A 2xx removes the spool file and leaves a marker in
#      .swarm/cminder-events-sent/. The first failure stops the flush, so a
#      corpusminder outage costs one short timeout per sweep, never more; the
#      spooled bodies are retried on the next sweep.
#
# eventKey is the item's file name (outcomes: "outcome:<file name>"); the
# receiver is idempotent on it. Payload: swarm, kind, occurredAt, payload (camelCase: corpusminder's SwarmEventRequest has no snake_case mapping)
# {issue, pr, text (first lines of the body)}. Lines that look like tokens or
# keys are dropped before anything is written to the spool.
#
# Knobs: CMINDER_EVENTS_TIMEOUT_SECS (5), CMINDER_EVENTS_MAX_AGE_DAYS (2),
# CMINDER_EVENTS_MAX_LINES (20), CMINDER_EVENTS_MAX_BATCH (40 posts per sweep).
# Failures are logged to <project>/.swarm/cminder-events.log; a 4xx other than 401/403/404/408/429
# moves that body to .swarm/cminder-events-rejected/ so it cannot block the queue.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "cminder-events: $*" >&2; exit 2; }

cmd="${1:-}"
[ -n "$cmd" ] || die "usage: cminder-events.sh sweep [--project DIR]"
shift
project="${CLAUDE_PROJECT_DIR:-$PWD}"
while [ $# -gt 0 ]; do
    case "$1" in
        --project) project="${2-}"; shift 2 ;;
        *) die "unknown argument $1" ;;
    esac
done
[ "$cmd" = sweep ] || die "unknown command $cmd (only: sweep)"
project="$(cd "$project" && pwd)" || die "no such project $project"

# shellcheck source=scripts/_cminder-auth.sh
. "$SELF_DIR/_cminder-auth.sh"
# shellcheck source=scripts/_load-env.sh
. "$SELF_DIR/_load-env.sh" "$project"

# Gate: the default path makes zero calls and touches nothing.
[ "${CMINDER_EVENTS:-0}" = 1 ] || exit 0
[ "${NEEDS_YOU_BACKEND:-file}" = corpusminder ] || exit 0
[ -n "${CMINDER_URL:-}" ] && [ -n "${CMINDER_API_KEY:-}" ] && [ -n "${CMINDER_FORUM_ID:-}" ] || {
    echo "cminder-events: CMINDER_URL, CMINDER_API_KEY and CMINDER_FORUM_ID are needed" >&2; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "cminder-events: jq is needed" >&2; exit 0; }

swarm_dir="$project/.swarm"
spool="$swarm_dir/cminder-events-spool"
sent="$swarm_dir/cminder-events-sent"
inbox="${COORD_INBOX_DIR:-$swarm_dir/coord-inbox}"
swarm_name="$(basename "$project")"
max_age="${CMINDER_EVENTS_MAX_AGE_DAYS:-2}"
max_lines="${CMINDER_EVENTS_MAX_LINES:-20}"
max_batch="${CMINDER_EVENTS_MAX_BATCH:-40}"
timeout_s="${CMINDER_EVENTS_TIMEOUT_SECS:-5}"
mkdir -p "$spool" "$sent" || exit 0

# One sweep at a time (the watcher may fire the next before a slow one ends).
lock="$swarm_dir/cminder-events.lock"
if ! mkdir "$lock" 2>/dev/null; then
    lp="$(cat "$lock/pid" 2>/dev/null || true)"
    if [ -n "$lp" ] && kill -0 "$lp" 2>/dev/null; then exit 0; fi
    rm -rf "$lock"; mkdir "$lock" 2>/dev/null || exit 0
fi
echo "$$" > "$lock/pid"
trap 'rm -rf "$lock"' EXIT

# SECRET_RE and cminder_scrub: the shared credential filter (also used by cminder-wake-gate.sh).
# shellcheck source=scripts/_cminder-scrub.sh
. "$SELF_DIR/_cminder-scrub.sh"
scrub() { cminder_scrub; }

# first_num <ERE with one group> <string>: the group's first match, or nothing.
# (Built-ins, not `| head -1`: an early-exit reader races SIGPIPE under pipefail.)
first_num() { if [[ "$2" =~ $1 ]]; then printf '%s' "${BASH_REMATCH[1]}"; fi; }

# file_key <key> -> a filesystem-safe name.
safe() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

# repo_slug <remote url> -> "owner/name" for a github.com remote (https or ssh, optional .git), else nothing.
repo_slug() {
    local u="${1%/}"
    if [[ "$u" =~ ^(https?://([^/@]+@)?|ssh://git@|git@)github\.com[:/]([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)$ ]]; then
        local n="${BASH_REMATCH[4]}"; n="${n%.git}"
        [ -n "$n" ] && printf '%s/%s' "${BASH_REMATCH[3]}" "$n"
    fi
    return 0
}
# Derived once per run; empty (key omitted) for a missing or non-GitHub origin. Issue #1140.
swarm_repo="$(repo_slug "$(git -C "$project" remote get-url origin 2>/dev/null || true)")"

# enqueue <eventKey> <kind> <occurredAt> <issue> <pr> <text> [extra payload JSON object]
enqueue() {
    local key="$1" kind="$2" at="$3" issue="$4" pr="$5" text="$6" extra="${7:-}" f
    [ -n "$extra" ] || extra="{}"
    f="$(safe "$key")"
    [ -e "$sent/$f" ] || [ -e "$spool/$f.json" ] && return 0
    jq -n --arg k "$key" --arg s "$swarm_name" --arg kind "$kind" --arg at "$at" \
        --arg issue "$issue" --arg pr "$pr" --arg text "$text" --arg repo "$swarm_repo" --argjson extra "$extra" '
        {eventKey:$k, swarm:$s, kind:$kind, occurredAt:$at,
         payload:({text:$text} + (if $repo != "" then {repo:$repo} else {} end) + $extra
                  + (if $issue != "" then {issue:($issue|tonumber)} else {} end)
                  + (if $pr != "" then {pr:($pr|tonumber)} else {} end))}' \
        > "$spool/.tmp.$f" 2>/dev/null && mv -f "$spool/.tmp.$f" "$spool/$f.json" || rm -f "$spool/.tmp.$f"
}

# sidecar_extra <meta.json> -> JSON object of the whitelisted, cleaned sidecar fields (issue #1141):
# issue, pr (numbers), prs (numbers), headSha (hex), risk (low|medium|high), mergeCommand,
# title, prUrl, project, repo, and for outbox events kind/taskId/body (body scrubbed, 2000 chars).
# prUrl is derived from repo + pr when the sidecar has none.
sidecar_extra() {
    local sc="$1" out body
    out="$(jq -c --arg repo "$swarm_repo" --arg proj "$swarm_name" --arg re "$SECRET_RE" '
        def num: if type == "number" and . == floor and . > 0 then . else empty end;
        def str($n): if type == "string" and length > 0 and (test($re) | not) then .[0:$n] else empty end;
        . as $m
        | {}
        + ((($m.issue | num) | {issue:.}) // {})
        + ((($m.pr | num) | {pr:.}) // {})
        + (if ($m.prs|type) == "array" then {prs:[$m.prs[] | num][0:50]} else {} end)
        + (if ($m.issues|type) == "array" then {issues:[$m.issues[] | num][0:50]} else {} end)
        + ((($m.headSha | str(64) | select(test("^[0-9a-fA-F]{7,64}$"))) | {headSha:.}) // {})
        + ((($m.risk | str(8) | select(. == "low" or . == "medium" or . == "high")) | {risk:.}) // {})
        + ((($m.mergeCommand | str(300)) | {mergeCommand:.}) // {})
        + ((($m.title | str(200)) | {title:.}) // {})
        + ((($m.prUrl | str(300) | select(test("^https://"))) | {prUrl:.}) // {})
        + ((($m.project | str(100)) | {project:.}) // {})
        + ((($m.repo | str(100) | select(test("^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$"))) | {repo:.}) // {})
        + ((($m.outboxKind | str(40) | select(test("^[a-z_-]+$"))) | {kind:.}) // {})
        + ((($m.taskId | str(100)) | {taskId:.}) // {})
        | if (.prUrl // "") == "" and $repo != "" and (.repo // "") == "" and (.pr // null) != null
          then . + {prUrl: ("https://github.com/" + $repo + "/pull/" + (.pr|tostring))} else . end
        | if (.prUrl // "") == "" and (.repo // "") != "" and (.pr // null) != null
          then . + {prUrl: ("https://github.com/" + .repo + "/pull/" + (.pr|tostring))} else . end
        | . + (if (.project // "") == "" then {project:$proj} else {} end)' "$sc" 2>/dev/null)" || out=""
    [ -n "$out" ] || out="{}"
    body="$(jq -r '.outboxBody // empty' "$sc" 2>/dev/null | scrub)"
    body="${body:0:2000}"
    if [ -n "$body" ]; then
        out="$(jq -c --arg b "$body" '. + {body:$b}' <<<"$out")"
    fi
    printf '%s' "$out"
}

iso_mtime() { date -u -d "@$(stat -c %Y "$1")" +%Y-%m-%dT%H:%M:%SZ; }

# ── 1. discover ──────────────────────────────────────────────────────────────
while IFS= read -r f; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    # <UTC-timestamp>-<kind>-<pid>-<rand>.md
    kind="$(sed -E 's/^[0-9]{8}T[0-9]{6}Z-(.*)-[0-9]+-[0-9]+\.md$/\1/' <<<"$base")"
    [ "$kind" != "$base" ] || kind=inbox
    # The generic "Worker(s) just finished..." wake note (coord_inbox_write outcome) duplicates
    # the per-task outcome_ok/err event below and double-counts as a wake reason (#1144). Keep it
    # for the local coordinator; never send it.
    [ "$kind" != "outcome" ] || continue
    mapfile -n "$max_lines" -t lines < "$f"
    text="$(printf '%s\n' "${lines[@]}" | scrub)"
    text="${text:0:4000}"
    # issue #1141: a <name>.meta.json sidecar (coord_inbox_write) carries the structured
    # facts. When present it wins outright: no regex over the text, because the first
    # "issue #N" in a note is usually a cited issue, not its subject. The note may have
    # been archived to processed/ while its sidecar stayed in the inbox.
    sc=""
    for d in "$(dirname "$f")" "$inbox"; do
        [ -f "$d/${base%.md}.meta.json" ] && { sc="$d/${base%.md}.meta.json"; break; }
    done
    extra="{}"
    if [ -n "$sc" ] && jq -e 'type == "object"' "$sc" >/dev/null 2>&1; then
        # scrub only needs to see the free-text fields: drop any whose value looks like a secret.
        extra="$(sidecar_extra "$sc")"
        issue="$(jq -r '.issue // empty' <<<"$extra")"; pr="$(jq -r '.pr // empty' <<<"$extra")"
        extra="$(jq -c 'del(.issue, .pr)' <<<"$extra")"
    else
        [[ "$text" =~ ([Ii]ssue\ \#|iss-)([0-9]+) ]] && issue="${BASH_REMATCH[2]}" || issue=""
        [[ "$text" =~ ([Pp][Rr]\ \#|pull/)([0-9]+) ]] && pr="${BASH_REMATCH[2]}" || pr=""
    fi
    # issue #1143: a "swarm-fields: {json}" line (watcher_dead / watcher_back notes) goes out as
    # payload fields; sidecar fields win on a clash.
    sf="$(sed -n 's/^swarm-fields: //p' "$f" | tail -n 1 | jq -c 'select(type=="object")' 2>/dev/null || true)"
    [ -z "$sf" ] || extra="$(jq -nc --argjson a "$sf" --argjson b "$extra" '$a + $b' 2>/dev/null || echo "$extra")"
    enqueue "$base" "$kind" "$(iso_mtime "$f")" "$issue" "$pr" "$text" "$extra"
done < <(find "$inbox" "$inbox/processed" -maxdepth 1 -name '*.md' -type f -mtime "-$max_age" 2>/dev/null | sort)

# Coordinator wake reports (issue #863): coord-report-record.sh keeps the reply after each
# doorbell in .swarm/coordinator-reports/<trigger>.md (+ .meta.json); each goes out as one
# coordinator_report event with the whole report (scrubbed, capped) and its trigger item names.
reports="$swarm_dir/coordinator-reports"
report_max="${CMINDER_EVENTS_REPORT_MAX_CHARS:-8000}"
while IFS= read -r f; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    text="$(scrub < "$f")"
    text="${text:0:$report_max}"
    [ -n "$text" ] || continue
    extra="$(jq -c '{trigger, triggers}' "${f%.md}.meta.json" 2>/dev/null || true)"
    [ -n "$extra" ] || extra="{}"
    enqueue "report:$base" coordinator_report "$(iso_mtime "$f")" "" "" "$text" "$extra"
done < <(find "$reports" -maxdepth 1 -name '*.md' -type f -mtime "-$max_age" 2>/dev/null | sort)

# Only this project's own worktrees (git's registry), never a sibling swarm's
# wt-issue-N that happens to share the parent folder.
outcome_files() {
    local wt
    while IFS= read -r wt; do
        [ -n "$wt" ] || continue
        find "$wt/.swarm/tasks/done" -maxdepth 1 \( -name '*.ok.json' -o -name '*.err.json' \) -type f -mtime "-$max_age" 2>/dev/null
    done < <(swarm_own_worktree_dirs "$project")
}
while IFS= read -r f; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    case "$base" in *.ok.json) kind=outcome_ok ;; *) kind=outcome_err ;; esac
    # Redact secret-looking string values, cap each string at 500 chars.
    text="$(jq -c --arg re "$SECRET_RE" '
        walk(if type == "object" then with_entries(if (.key | test("token|secret|passw|api.?key|authorization|credential"; "i")) then .value = "[redacted]" else . end)
             elif type == "string" then (if test($re) then "[redacted]" else .[0:500] end) else . end)' "$f" 2>/dev/null \
        | scrub)"
    text="${text:0:4000}"
    [ -n "$text" ] || continue
    issue="$(first_num '^([0-9]+)$' "$(jq -r '.issue // empty' "$f" 2>/dev/null)")"
    [ -n "$issue" ] || issue="$(first_num 'wt-issue-([0-9]+)' "$f")"
    pr="$(first_num '^([0-9]+)$' "$(jq -r '.pr // empty' "$f" 2>/dev/null)")"
    # issue #1142: say what the task was. Title = the brief's first heading (done/<id>.md
    # beside the outcome); pr/state/note come from the worker's status file when present.
    dd="$(dirname "$f")"; tid="${base%.*.json}"
    title=""
    if [ -f "$dd/$tid.md" ]; then
        title="$(grep -m1 -E '^#+ +[^ ]' "$dd/$tid.md" 2>/dev/null | sed -E 's/^#+ +//; s/[[:space:]]+$//' | scrub)"
        title="${title:0:120}"
    fi
    sf="$dd/../status/$tid.json"
    extra="$(jq -nc --arg t "$title" --rawfile sraw <([ -f "$sf" ] && cat "$sf" || echo '{}') --arg re "$SECRET_RE" '
        ($sraw | (try fromjson catch {})) as $s
        | (if ($s|type) != "object" then {} else $s end) as $s
        | def clean: if type == "string" and (test($re) or test("token|secret|passw|api.?key|authorization|credential"; "i")) then empty else .[0:500] end;
        (if $t != "" then {taskTitle:$t} else {} end)
        + (if ($s.state|type) == "string" then {state:($s.state|clean)} else {} end)
        + (if ($s.note|type) == "string" then {note:($s.note|clean)} else {} end)
        + (if ($s.pr|type) == "number" then {pr:$s.pr} else {} end)' 2>/dev/null || true)"
    [ -n "$extra" ] || extra="{}"
    [ -n "$pr" ] || pr="$(jq -r '.pr // empty' <<<"$extra")"
    extra="$(jq -c 'del(.pr)' <<<"$extra")"
    enqueue "outcome:$base" "$kind" "$(iso_mtime "$f")" "$issue" "$pr" "$text" "$extra"
done < <(outcome_files | sort)

# PR merged/closed markers (issue #1132): cminder-pr-event.sh record drops one per PR
# (swarm-merge.sh on merge, kill-finished-workers.sh on seeing a MERGED/CLOSED PR).
# eventKey merge:<repo>#<pr> / close:<repo>#<pr>; payload {pr, issue, text, pr_url}.
# The desk hides a PR group whose newest event is pr_merged / pr_closed.
while IFS= read -r f; do
    [ -f "$f" ] || continue
    st="$(jq -r '.state // empty' "$f" 2>/dev/null)"
    pr="$(first_num '^([0-9]+)$' "$(jq -r '.pr // empty' "$f" 2>/dev/null)")"
    [ -n "$pr" ] || continue
    issue="$(first_num '^([0-9]+)$' "$(jq -r '.issue // empty' "$f" 2>/dev/null)")"
    url="$(jq -r '.pr_url // empty' "$f" 2>/dev/null)"
    at="$(jq -r '.at // empty' "$f" 2>/dev/null)"; [ -n "$at" ] || at="$(iso_mtime "$f")"
    case "$st" in
        merged) kp=merge; kind=pr_merged; verb=merged ;;
        closed) kp=close; kind=pr_closed; verb="closed without merging" ;;
        *) continue ;;
    esac
    enqueue "$kp:$swarm_name#$pr" "$kind" "$at" "$issue" "$pr" \
        "PR #$pr $verb." "$(jq -nc --arg u "$url" 'if $u != "" then {pr_url:$u} else {} end')"
done < <(find "$swarm_dir/pr-events" -maxdepth 1 -name '*.json' -type f 2>/dev/null | sort)
find "$swarm_dir/pr-events" -maxdepth 1 -name '*.json' -type f -mtime +14 -delete 2>/dev/null || true

# ── 2. flush the spool, oldest first; stop at the first failure ──────────────
url="${CMINDER_URL%/}/api/v1/forums/$CMINDER_FORUM_ID/swarm-events"
n=0
log="$swarm_dir/cminder-events.log"
[ -f "$log" ] && [ "$(stat -c %s "$log")" -gt 100000 ] && : > "$log"
while IFS= read -r body; do
    [ -f "$body" ] || continue
    [ "$n" -lt "$max_batch" ] || break
    n=$((n + 1))
    code="$(curl -sS --max-time "$timeout_s" -o /dev/null -w '%{http_code}' -X POST \
            -K <(cminder_auth_config) -H "Content-Type: application/json" \
            --data-binary "@$body" "$url" 2>>"$log")" || code=000
    case "$code" in
        2??) : > "$sent/$(basename "$body" .json)"; rm -f "$body" ;;
        # A permanent client error would block the queue forever: park the body for a
        # human and move on. Not 401/403/404 (wrong key, endpoint not deployed yet:
        # fixable without losing events), nor 408/429 (timeout, rate limit).
        4??) if [[ "$code" =~ ^(401|403|404|408|429)$ ]]; then
                 echo "$(date -u +%FT%TZ) post got $code; $(basename "$body") stays spooled" >> "$log"; break
             fi
             echo "$(date -u +%FT%TZ) post rejected with $code; $(basename "$body") moved to cminder-events-rejected/" >> "$log"
             mkdir -p "$swarm_dir/cminder-events-rejected"
             : > "$sent/$(basename "$body" .json)"
             mv -f "$body" "$swarm_dir/cminder-events-rejected/" ;;
        *) echo "$(date -u +%FT%TZ) post failed ($code); events stay spooled for the next sweep" >> "$log"; break ;;
    esac
done < <(ls -tr "$spool"/*.json 2>/dev/null)

find "$inbox" -maxdepth 1 -name '*.meta.json' -type f -mtime +14 -delete 2>/dev/null || true

# Sent markers only need to outlive the discovery window.
find "$sent" -type f -mtime +14 -delete 2>/dev/null || true
exit 0
