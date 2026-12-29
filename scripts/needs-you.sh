#!/usr/bin/env bash
#
# needs-you.sh — the standing Needs-you list as structured items (issue #798).
#
#   needs-you.sh add --title T (--background B | --background-file PATH|-) --do D [--kind decision|todo]
#                    [--risk R] [--rec TEXT] [--default TEXT] [--url U] [--options OPTS] [--claim TEXT] (--check CMD | --check-source operator) [--project DIR]
#   needs-you.sh done <label> [--resolution TEXT] [--followup URL]... [--project DIR]
#   needs-you.sh find <label> [--project DIR]   # item + resolution + follow-ups, done items included
#   needs-you.sh echo-status <label> dismissed|done|snoozed|open [--project DIR]   # local only (#1131)
#   needs-you.sh verify <label> [--claim TEXT] [--project DIR]
#                      (exit 4 = the label is already closed: not a passed check)
#   needs-you.sh render [--json] [--write] [--project DIR]
#   needs-you.sh check [--project DIR]
#   needs-you.sh signature [--project DIR]   # content hash of the open list (ignores timestamps)
#
# --check CMD (issue #1017): `add` runs CMD itself (bash, 30s cap: a shell test, `gh`,
# `curl`, `psql`) before filing and stores checkCmd, checkedAt, checkResult (exit code)
# and checkOutput (last line). Exit 0 means "the ask is still needed". A non-zero exit
# refuses the item: the ask is already done or false. An item with neither --check nor
# --check-source operator (a fact only the operator knows) is refused too, so
# "verified" always has a command behind it. `verify <label>` re-runs the stored
# checkCmd; a failing re-check keeps the item open, records the failure, exits 1, and
# `render` shows "CHECK FAILED".
#
# --background (issue #964) is the cold-reader text: what the thing is, why
# it is open, what each option changes (>= 12 words). Write it as short Markdown
# (issue #1243): blank-line paragraphs, `- ` bullets for options and trade-offs,
# backticks for commands and paths; 2-4 short lines beat one run-on paragraph.
# Newlines are kept in the store and in the corpusminder `description`, which
# renders Markdown. --background-file PATH (or `-` for stdin) passes multi-line
# text without shell quoting; it conflicts with --background. `render` indents
# continuation lines under "What this is:". `add` refuses one that
# leans on undefined internal labels: "HOLD (yours, date)", option codes like
# B3 / A4-a, slash-joined acronyms like SI/SR. `render` leads each item with it
# as "What this is:". `check` exits 3 when .swarm/needs-you.md was not written
# from .swarm/needs-you.jsonl (a hand-written list); coord-hook.sh runs it.
#
# Every item must carry --do: the exact thing the operator does, as a `command`
# (backticks or a fenced block) or an https URL (with the click path). `add`
# refuses an item without one, and refuses a --do that points elsewhere
# ("command above", "details in .swarm/needs-you.md"). Coordinators paste the
# `render` output into replies instead of hand-writing items, so a quiet wake
# reprints every action in full.
#
# Labels (issue #1052, decision in #1023): with a GitHub PR or issue --url, `add` labels the
# item <prefix><number><letter> (1042a, then 1042b; ui1042a for another repo). The prefix
# is empty for the project's own repo (gh repo view, else the origin remote) and short for
# others (oconeco-ui ui, corpusminder-spring cm, fand-app fa, fand-etl fe, SAMlytics sam,
# else the repo's first 3 letters). The letter is the next unused one for that item across
# the whole store, done items included, so a letter is never reused. No URL, or a
# non-GitHub URL: a counter label (N1, N2...; issue #1080: not A<n>, which collides with reply list letters; old A<n> labels keep working and the counter continues past them). `done`/`verify` also take short input
# (last digits + letter, prefix optional: 42a, ui42a) when exactly one open item matches;
# several matches are listed and the exit is 1. Old labels keep working; no migration.
#
# Outcome (issue #1172): `done --resolution TEXT --followup URL` (--followup repeats) stores the
# operator's answer and the issue/PR links the answer produced on the item, so a label (A13) leads
# to its outcome. The corpusminder backend PATCHes them into the item's swarm_fields (resolution,
# followups) and posts them as a comment. A follow-up issue/PR body carries `Needs-you: <label>
# (<swarm>)` so the link works from the other side too. `find <label>` prints it all from the local store.
#
# Store: .swarm/needs-you.jsonl (one JSON object per item; done items stay,
# marked, so a label is never reused). Every change rewrites the human copy
# .swarm/needs-you.md (the file coord-hook.sh diffs). `render --json` prints the
# open items as JSON.
#
# Carry-over (issue #680): an item rests on facts (file counts, PR state, numbers).
# --claim TEXT states them; `add` stamps "verified" now. Before an item rides into
# another digest, re-check the claim against the source and run `verify <label>`
# (optionally with the corrected --claim). `render` shows "verified MM-DD HH:MM", or
# "(unverified since MM-DD HH:MM)" once the stamp is older than NEEDS_YOU_STALE_HOURS
# (default 6), so a repeated item can never look settled without a check behind it.
#
# render ends with exactly one closing line: "Do now: <label>" (label alone, issue
# #1016: repeating the item's --do text or URL made the reply lint hit repeat-item)
# when items are open, "Nothing to do." when none are. Placeholder values ("none", "nothing",
# "n/a") for --risk/--rec/--default are dropped: an empty field is left out.
#
# Backend (issue #801): NEEDS_YOU_BACKEND=file (default) keeps everything local.
# NEEDS_YOU_BACKEND=corpusminder also files each item in corpusminder (REST
# POST /api/items: kind DECISION/TODO, fields in the jsonb "fields", targetUrl =
# --url) and completes it on `done`. The local files are written either way, so
# an outage never loses an item (a failed call warns on stderr and moves on).
# Needs CMINDER_URL + CMINDER_API_KEY; optional CMINDER_FORUM_ID. The answers
# come back through scripts/cminder-answers.sh. render never calls corpusminder.
#
# Item ownership (issue #1212): a corpusminder item id only means something on the server that issued
# it, and entries filed before the 2026-12-16 server move keep an id that now names another project's
# item. So `done` GETs the item first and writes (notes PATCH, /complete) only when fields.swarm is this
# project's name and fields.item is the label; else it sends nothing, closes the local entry and warns.
# `verify <label>` files an open entry again (new id stored) when its item is gone (404) or not ours,
# never on a network error. cminder-answers.sh applies the same check (scripts/_cminder-item.sh).
#
# --options (issue #1131): the answers the operator can click, sent as fields.options.
# A JSON list [{"key":"adopt","label":"Adopt","recommended":true},{"key":"decline","label":"Decline"}]
# or a comma list "adopt*,decline" (* = recommended). A decision whose --do says merge PR N /
# sm N gets [{"key":"merge","label":"Merge"}] when --options is absent. An answer whose first
# line is <key> (or <issue> <key>) from a forum Admin/Owner is the operator typing it.
# echo-status (local only): cminder-answers.sh calls it when the operator presses Done,
# Dismiss or Snooze in corpusminder; it closes or hides the entry and never acts on it.
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LINT="$SELF_DIR/lint-coordinator-reply.sh"

die() { echo "needs-you.sh: $*" >&2; exit 2; }
usage() { sed -n '3,$p' "$0" | sed '/^[^#]/,$d' | sed 's/^# \{0,1\}//'; }

cmd="${1:-}"
[ -n "$cmd" ] || { usage >&2; exit 2; }
case "$cmd" in -h|--help) usage; exit 0 ;; esac
shift

background_file=""; title=""; background=""; do_=""; kind="todo"; risk=""; rec=""; deflt=""; url=""; claim=""; check=""; check_source=""; project="${CLAUDE_PROJECT_DIR:-$PWD}"
options=""; status_arg=""; json=0; write=0; label=""; resolution=""; followups=""
while [ $# -gt 0 ]; do
    case "$1" in
        --title)   title="${2-}"; shift 2 ;;
        --background) background="${2-}"; shift 2 ;;
        --background-file) background_file="${2-}"; shift 2 ;;
        --do)      do_="${2-}"; shift 2 ;;
        --kind)    kind="${2-}"; shift 2 ;;
        --risk)    risk="${2-}"; shift 2 ;;
        --rec)     rec="${2-}"; shift 2 ;;
        --default) deflt="${2-}"; shift 2 ;;
        --url)     url="${2-}"; shift 2 ;;
        --options) options="${2-}"; shift 2 ;;
        --claim)   claim="${2-}"; shift 2 ;;
        --check)   check="${2-}"; shift 2 ;;
        --resolution) resolution="${2-}"; shift 2 ;;
        --followup) followups="${followups:+$followups$'\n'}${2-}"; shift 2 ;;
        --check-source) check_source="${2-}"; shift 2 ;;
        --project) project="${2-}"; shift 2 ;;
        --json)    json=1; shift ;;
        --write)   write=1; shift ;;
        -*)        die "unknown flag $1" ;;
        *)         if [ -z "$label" ]; then label="$1"
                   elif [ "$cmd" = echo-status ] && [ -z "$status_arg" ]; then status_arg="$1"
                   else die "unexpected argument $1"; fi
                   shift ;;
    esac
done

# Absolute first: the swarm name below is basename "$project", and `--project .` would name it ".",
# so our own item would look like someone else's (#1212).
project="$(cd "$project" 2>/dev/null && pwd)" || die "no such project folder ${project:-<empty>}"

# shellcheck source=scripts/_cminder-auth.sh
. "$SELF_DIR/_cminder-auth.sh"
# shellcheck source=scripts/_cminder-item.sh
. "$SELF_DIR/_cminder-item.sh"
# shellcheck source=scripts/_load-env.sh
. "$SELF_DIR/_load-env.sh" "$project"
backend="${NEEDS_YOU_BACKEND:-file}"
case "$backend" in file|corpusminder) ;; *) die "NEEDS_YOU_BACKEND is file or corpusminder, not '$backend'" ;; esac

swarm="$project/.swarm"
swarm_name="$(basename "$project")"   # fields.swarm on every item we file
# #1128: warn when the project's own .swarm/.env names a different backend than the
# effective one (the operator's shell export outranks the file), so a silent
# fall-back to local-only items is visible.
file_backend="$(grep -hE '^[[:space:]]*(export[[:space:]]+)?NEEDS_YOU_BACKEND=' "$swarm/.env" 2>/dev/null | tail -1 | sed -E 's/^[^=]*=//; s/[[:space:]]+#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//; s/^"(.*)"$/\1/; s/^\x27(.*)\x27$/\1/')" || file_backend=""
if [ -n "$file_backend" ] && [ "$file_backend" != "$backend" ] && [ "$cmd" = add ]; then
    echo "warn: $swarm/.env sets NEEDS_YOU_BACKEND=$file_backend but this shell exports $backend, and the shell wins; items go to the $backend backend. Unset NEEDS_YOU_BACKEND in this shell to follow the file." >&2
fi
store="$swarm/needs-you.jsonl"
md="$swarm/needs-you.md"

# open_items: the open items as a JSON array.
open_items() {
    [ -s "$store" ] || { echo '[]'; return; }
    jq -s '[.[] | select(.done != true and .snoozed != true)]' "$store"
}

# render_md: the human list. Items keep the "- **A1**" shape coord-hook.sh counts.
render_md() {
    local items n
    items="$(open_items)"
    n="$(jq 'length' <<<"$items")"
    printf '## Needs you (%s open)\n' "$n"
    printf 'Updated: %s\n' "$(date +%H:%M)"
    local stale_h="${NEEDS_YOU_STALE_HOURS:-6}"
    case "$stale_h" in ''|*[!0-9]*) stale_h=6 ;; esac
    jq -r --argjson sh "$stale_h" '.[] |
        "- **\(.label)** \(.title)"
        + (if .risk != "" then " (risk: \(.risk))" else "" end)
        + (if .rec != "" then " — \(.rec)" else "" end)
        + (if (.background // "") != "" then "\n  What this is: \(.background | rtrimstr("\n") | gsub("\n(?<c>[^\n])"; "\n    \(.c)"))" else "" end)
        + (if (.do | contains("\n")) then "\n  Do:\n\(.do)" else "\n  Do: \(.do)" end)
        + (if .url != "" then "\n  \(.url)" else "" end)
        + ((.verified // .added) as $v
           | ($v | fromdateiso8601) as $t
           | (if (now - $t) > ($sh * 3600) then "(unverified since \($t | localtime | strftime("%m-%d %H:%M")))" else "verified \($t | localtime | strftime("%m-%d %H:%M"))" end) as $vs
           | "\n  " + (if (.claim // "") != "" then "Claim: \(.claim) — " else "" end) + $vs)
        + (if (.checkCmd // "") != "" then
             (if (.checkResult // 0) != 0 then "\n  CHECK FAILED (exit \(.checkResult)) at \(.checkedAt | fromdateiso8601 | localtime | strftime("%m-%d %H:%M")): \(.checkCmd) → \(.checkOutput // "")"
              else "\n  Check: \(.checkCmd) → exit 0 at \(.checkedAt | fromdateiso8601 | localtime | strftime("%m-%d %H:%M"))" end)
           elif (.checkSource // "") == "operator" then "\n  Source: operator-stated, not machine-checked"
           else "" end)
        + (if .default != "" then "\n  Default if silent: \(.default)" else "" end)' <<<"$items"
    if [ "$n" -gt 0 ]; then
        printf '\nDo now: %s\n' "$(jq -r '.[0].label' <<<"$items")"
    else
        printf '\nNothing to do.\n'
    fi
}

# --- corpusminder backend (issue #801) --------------------------------------
# cm_api and cm_item_check (is this corpusminder item ours?) live in _cminder-item.sh.

# is_placeholder <text>: "none", "nothing", "n/a" and friends are not content.
is_placeholder() {
    local t
    t="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[[:space:].]+//; s/[[:space:].]+$//')"
    case "$t" in none|nothing|"nothing needed"|n/a|na|-|--|"no default"|"not applicable") return 0 ;; esac
    return 1
}

# jargon_hit <text>: prints the first undefined-internal-label match and returns
# 0; returns 1 when clean (issue #964). Deterministic: no option codes (B3, A4-a),
# no "HOLD (yours, date)" stubs, no slash-joined acronyms (SI/SR). PR/issue numbers
# (#2387) and single tech names (H2, p95) pass.
jargon_hit() {
    local m text
    # Well-known pairs are plain words, not internal labels.
    text="$(printf '%s' "$1" | sed -E 's#\b(CI/CD|UI/UX|TCP/IP|I/O|HTTP/HTTPS|SQL/NoSQL|TLS/SSL|CPU/GPU|PR/MR)\b##g')"
    for re in '\bHOLD[[:space:]]*\((yours|mine|ours)[^)]*\)' '\b[A-Z][0-9]{1,2}-[a-z0-9]\b' '\b[A-Z]{2,}(/[A-Z]{2,})+\b' '\b([Oo]ption|[Oo]ptions|[Cc]hoice)[[:space:]]+[A-Z][0-9]{0,2}\b' '\b[A-Z][0-9]{1,2}[[:space:]]*(/|vs\.?|or)[[:space:]]*[A-Z][0-9]{1,2}\b'; do
        m="$(grep -oE -- "$re" <<<"$text" | sed -n 1p || true)"
        [ -z "$m" ] || { printf '%s' "$m"; return 0; }
    done
    return 1
}

# norm_options <spec>: prints the answer options as a compact JSON list, or fails with a
# message. Spec is a JSON list [{"key","label","recommended"}] or a comma list
# "adopt*,decline" (a trailing * marks the recommended one; the label is the key capitalised).
# Keys are what the operator types as an answer, so they are lowercase words.
norm_options() {
    local spec="$1" out
    if [[ "$spec" == \[* ]]; then
        out="$(jq -c 'if type == "array" then map({key: (.key // "" | tostring), label: (.label // .key // "" | tostring)} + (if .recommended == true then {recommended: true} else {} end)) else error("not a list") end' <<<"$spec" 2>/dev/null)" \
            || { echo "--options is not a JSON list of {key,label,recommended}" >&2; return 1; }
    else
        out="$(jq -cn --arg s "$spec" '$s | split(",") | map(gsub("^\\s+|\\s+$"; "") | select(. != "")) | map(
            (endswith("*")) as $r | (if $r then .[:-1] else . end) as $k
            | {key: $k, label: ($k | (.[:1] | ascii_upcase) + .[1:])} + (if $r then {recommended: true} else {} end))')" \
            || { echo "--options is not a comma list" >&2; return 1; }
    fi
    jq -e 'length > 0 and length <= 6 and all(.[]; (.key | test("^[a-z0-9][a-z0-9_-]{0,31}$")) and (.label | length > 0 and length <= 40))
           and ([.[].key] | length) == ([.[].key] | unique | length)' <<<"$out" >/dev/null \
        || { echo "--options needs 1-6 distinct keys of lowercase letters, digits, - or _ (the word the operator would type), each with a short label" >&2; return 1; }
    printf '%s' "$out"
}

# cm_file <label>: files the item; prints the corpusminder item id (or nothing).
cm_file() {
    local item repo_url repo issue body resp
    item="$(jq -c --arg l "$1" 'select(.label == $l)' "$store" | tail -n 1)"
    repo_url="$(git -C "$project" remote get-url origin 2>/dev/null || true)"
    repo="$(printf '%s' "$repo_url" | sed -E 's#^(git@[^:]+:|https?://[^/]+/)##; s#\.git$##')"
    issue="$(jq -r '.url | capture("/(issues|pull)/(?<n>[0-9]+)").n // empty' <<<"$item")"
    body="$(jq -c --arg swarm "$swarm_name" --arg repo "$repo" --arg issue "$issue" \
        --arg forum "${CMINDER_FORUM_ID:-}" --arg lbl "$1" '
        {kind: (if .kind == "decision" then "DECISION" else "TODO" end),
         label: .title,
         slug: ($lbl | ascii_downcase),
         description: (if (.background // "") != "" then .background else .rec end),
         targetUrl: (if .url != "" then .url else null end),
         fields: ({swarm: $swarm, repo: $repo, issue: $issue, item: $lbl, problem: .title, background: (.background // ""), recommendation: .rec,
                   blast_radius: .risk, do: .do, default_if_silent: .default, options: ((.options // "") | if type == "array" then tojson else . end),
                   claim: (.claim // ""), check_cmd: (.checkCmd // ""), checked_at: (.checkedAt // ""),
                   check_result: (if .checkResult == null then "" else (.checkResult | tostring) end)}
                  | with_entries(select(.value != "")))}
        + (if $forum != "" then {forumId: ($forum | tonumber)} else {} end)
        | if .description == "" then del(.description) else . end' <<<"$item")"
    # The slug is the Needs-you label, so searching the label finds the item (#1183). A taken slug
    # answers 409 (cm_api's --fail hides the code), so any failure retries once without the slug.
    if ! resp="$(cm_api POST /api/items "$body")"; then
        resp="$(cm_api POST /api/items "$(jq -c 'del(.slug)' <<<"$body")")" || return 1
    fi
    jq -r '.id // empty' <<<"$resp"
}

# run_check <cmd>: sets check_ec and check_out (last output line). Never aborts the script.
run_check() {
    local out
    set +e
    out="$(cd "$project" && timeout 30 bash -c "$1" 2>&1)"
    check_ec=$?
    set -e
    check_out="$(printf '%s' "$out" | tail -n 1 | cut -c1-200)"
}

# own_repo: owner/name of the project's repo, lowercased ("" when unknown). gh first,
# then the origin remote (a sandbox without gh or auth still resolves).
own_repo() {
    local r=""
    r="$(cd "$project" && gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)"
    if [ -z "$r" ]; then
        r="$(git -C "$project" remote get-url origin 2>/dev/null | sed -E 's#^(git@[^:]+:|https?://[^/]+/)##; s#\.git$##' || true)"
    fi
    printf '%s' "$r" | tr '[:upper:]' '[:lower:]'
}

# repo_prefix <repo-name>: the short label prefix for another repo (issue #1052).
repo_prefix() {
    local n p
    n="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    case "$n" in
        oconeco-ui) echo ui ;;
        corpusminder-spring) echo cm ;;
        fand-app) echo fa ;;
        fand-etl) echo fe ;;
        samlytics) echo sam ;;
        *) p="$(printf '%s' "$n" | tr -cd 'a-z0-9' | cut -c1-3 | tr -d '0-9')"; echo "${p:-r}" ;;
    esac
}

# gh_label_base <url>: prints "<prefix><number>" for a GitHub PR/issue URL; returns 1 otherwise.
gh_label_base() {
    local u="$1" owner repo num own
    [[ $u =~ ^https://github\.com/([^/]+)/([^/]+)/(pull|issues)/([0-9]+)([/?#].*)?$ ]] || return 1
    owner="${BASH_REMATCH[1]}"; repo="${BASH_REMATCH[2]}"; num="${BASH_REMATCH[4]}"
    own="$(own_repo)"
    if [ "$(printf '%s/%s' "$owner" "$repo" | tr '[:upper:]' '[:lower:]')" = "$own" ]; then
        printf '%s' "$num"
    else
        printf '%s%s' "$(repo_prefix "$repo")" "$num"
    fi
}

# next_letter <base>: the next unused letter run for <base> across the whole store, done items
# included: a..z, then aa..zz (bijective base 26), so a label is never reused.
next_letter() {
    local last="" s i c out="" carry=1
    [ -s "$store" ] && last="$(jq -rs --arg b "$1" '[.[].label | select(test("^" + $b + "[a-z]+$")) | .[($b | length):]] | sort_by([length, .]) | last // ""' "$store")"
    if [ -z "$last" ]; then echo a; return; fi
    s="$last"
    for (( i=${#s}-1; i>=0; i-- )); do
        c="${s:i:1}"
        if [ "$carry" = 1 ]; then
            if [ "$c" = z ]; then out="a$out"; else out="$(printf "\\x$(printf '%x' $(( $(printf '%d' "'$c") + 1 )))")$out"; carry=0; fi
        else out="$c$out"; fi
    done
    [ "$carry" = 0 ] || out="a$out"
    printf '%s' "$out"
}

# resolve_open <label-or-short>: sets label to the one open item it names.
# 1. An exact full label (case-insensitive) acts on that item only: open -> it; already done -> say
#    so, exit 0 (a retried `done` is a no-op, never a different item). `verify` sets
#    resolve_closed_ec=4 first: a closed item is not a passed check, so it exits 4.
# 2. Only when no label matches exactly: short input = the LAST digits of the item number + the
#    letter, prefix optional (42a, ui42a), among OPEN items only. Several matches: list them,
#    exit 1; none: exit 2.
resolve_open() {
    local in="$1" lc m n state
    [ -s "$store" ] || die "no open item $in"
    lc="$(printf '%s' "$in" | tr '[:upper:]' '[:lower:]')"
    state="$(jq -rs --arg l "$lc" '[.[] | select((.label | ascii_downcase) == $l)] | if length == 0 then "none" elif any(.[]; .done != true) then "open:" + (map(select(.done != true))[0].label) else "done" end' "$store")"
    case "$state" in
        open:*) label="${state#open:}"; return ;;
        done) if [ "${resolve_closed_attach:-0}" = 1 ]; then
                  label="$(jq -rs --arg l "$lc" '[.[] | select((.label | ascii_downcase) == $l)] | last | .label' "$store")"
                  already_closed=1; return
              fi
              if [ "${resolve_closed_ec:-0}" -ne 0 ]; then echo "needs-you.sh: $in is already done, so there is nothing to verify (exit $resolve_closed_ec)." >&2; exit "$resolve_closed_ec"; fi
              echo "needs-you.sh: $in is already done; nothing to do." >&2; exit 0 ;;
    esac
    m="$(jq -rs --arg i "$lc" '
        ($i | capture("^(?<p>[a-z]*)(?<n>[0-9]+)(?<l>[a-z]+)$")?) as $in
        | if $in == null then empty else
            .[] | select(.done != true)
            | select(.label | test("^[a-z]*[0-9]+[a-z]+$"))
            | (.label | capture("^(?<p>[a-z]*)(?<n>[0-9]+)(?<l>[a-z]+)$")) as $c
            | select($c.l == $in.l and ($c.n | endswith($in.n)) and ($in.p == "" or $in.p == $c.p))
            | .label end' "$store")"
    n="$(printf '%s' "$m" | grep -c . || true)"
    case "$n" in
        1) label="$m" ;;
        0) die "no open item $in" ;;
        *) echo "needs-you.sh: $in matches several open items; say which:" >&2
           while IFS= read -r l; do
               echo "  $l  $(jq -r --arg l "$l" 'select(.label == $l and .done != true) | .title' "$store")" >&2
           done <<<"$m"
           exit 1 ;;
    esac
}

# signature: hash of what the list says (labels, titles, bodies, check failures), not when it was last
# touched. `verify` rewrites needs-you.md with fresh timestamps; that must not count as a change (#1091).
signature() {
    open_items | jq -cS '[.[] | del(.verified, .checkedAt, .checkOutput, .added)]' | sha256sum | cut -d' ' -f1
}

write_md() {
    local tmp
    mkdir -p "$swarm"
    tmp="$(mktemp -p "$swarm" .tmp.needs-you.XXXXXX)"
    render_md > "$tmp" && mv -f "$tmp" "$md" || { rm -f "$tmp"; die "could not write $md"; }
}

case "$cmd" in
    add)
        [ -n "$title" ] || die "add needs --title"
        if [ -n "$background_file" ]; then
            [ -z "$background" ] || die "give --background or --background-file, not both"
            if [ "$background_file" = "-" ]; then background="$(cat)"
            else [ -r "$background_file" ] || die "--background-file $background_file is not a readable file"; background="$(cat "$background_file")"
            fi
        fi
        [ -n "$background" ] || die "add needs --background: a plain-language paragraph for a cold reader (what this is, why it is open, what each option changes). A title alone is a stub; refusing."
        [ -n "$do_" ] || die "add needs --do: the exact command (in backticks or a fenced block) or an https URL plus click path. An item without one is a stub; refusing."
        case "$kind" in decision|todo) ;; *) die "--kind is decision or todo" ;; esac
        printf '%s' "$do_" | grep -E '`[^`]+`|```|https://' >/dev/null \
            || die "--do has no command or https URL. Put the command in backticks, or give the URL and the click path. Refusing: $do_"
        [ "$(printf '%s' "$background" | wc -w)" -ge 12 ] \
            || die "--background is under 12 words. Say what the thing is, why it is open and what each option changes, in plain words. Refusing: $background"
        if hit="$(jargon_hit "$title $background")"; then
            die "title/background lean on an undefined internal label ($hit). Say what it is in plain words (what the check or hold is, which PR raised it, what each option changes) instead of a code. Refusing."
        fi
        # --skip (a deny-list), not an --only allowlist: a rule added later applies here by default.
        # lede-identifier is excluded on purpose: a needs-you item is a title plus background, not a reply lede.
        # repeat-item is excluded too: it is warn-only and one item cannot repeat itself across a reply.
        # offer-to-act is excluded too: it is warn-only and judges a Do now block, which an item has none of.
        if hits="$("$LINT" --project "$project" --skip lede-identifier,repeat-item,offer-to-act,ask-not-listed < <(printf "%s\n%s\n" "$title $do_ $rec" "$background") || true)" && [ -n "$hits" ]; then
            die "item points elsewhere instead of carrying its action (${hits%%:*}); restate the item in plain words (what it is, the options, your recommendation) instead of pointing at its label. Refusing."
        fi
        check_json='{}'
        if [ -n "$check" ]; then
            run_check "$check"
            [ "$check_ec" -eq 0 ] || die "--check failed (exit $check_ec: ${check_out:-no output}), so the ask is already done or no longer true. Not filing it. Command: $check"
            check_json="$(jq -cn --arg c "$check" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg o "$check_out" '{checkCmd: $c, checkedAt: $at, checkResult: 0, checkOutput: $o}')"
        elif [ "$check_source" = operator ]; then
            check_json='{"checkSource": "operator"}'
        else
            die "add needs --check '<command>' (a shell test, gh or curl that exits 0 while the ask is still needed) or --check-source operator (a fact only the operator knows). Re-check the ask against the source before listing it. Refusing."
        fi
        # An empty field is left out, not stored as "none" (issue #801).
        ! is_placeholder "$risk" || risk=""
        ! is_placeholder "$rec" || rec=""
        ! is_placeholder "$deflt" || deflt=""
        opts_json='[]'
        if [ -n "$options" ]; then
            opts_json="$(norm_options "$options")" || die "refusing the item"
        elif [ "$kind" = decision ] && grep -qiE '(^|[^a-z])(merge PR [0-9]|sm [0-9]|swarm-merge\.sh)' <<<"$do_"; then
            opts_json='[{"key":"merge","label":"Merge"}]'   # a merge item: one button (issue #1131)
        fi
        mkdir -p "$swarm"
        new=""
        if [ -n "$url" ] && base="$(gh_label_base "$url")"; then
            new="${base}$(next_letter "$base")"
        fi
        if [ -z "$new" ]; then
            max=0
            if [ -s "$store" ]; then
            max="$(jq -s '[.[].label | select(test("^[A-Za-z][0-9]+$")) | sub("^[A-Za-z]"; "") | tonumber] | max // 0' "$store")"
            fi
            new="N$((max + 1))"   # not A<n>: reply list letters are A1, B1... (issue #1080)
        fi
        jq -cn --arg label "$new" --arg title "$title" --arg bg "$background" --arg act "$do_" --arg kind "$kind" \
            --arg risk "$risk" --arg rec "$rec" --arg default "$deflt" --arg url "$url" --arg claim "$claim" \
            --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            '{label: $label, kind: $kind, title: $title, background: $bg, do: $act, risk: $risk, rec: $rec, default: $default, url: $url, claim: $claim, added: $at, verified: $at, done: false} + $chk | if ($opts | length) > 0 then .options = $opts else . end' --argjson chk "$check_json" --argjson opts "$opts_json" >> "$store"
        if [ "$backend" = corpusminder ]; then
            errf="$(mktemp -p "$swarm" .tmp.needs-you-cm.XXXXXX)"
            if cmid="$(cm_file "$new" 2>"$errf")" && [ -n "$cmid" ]; then
                tmp="$(mktemp -p "$swarm" .tmp.needs-you-store.XXXXXX)"
                jq -c --arg l "$new" --argjson id "$cmid" 'if .label == $l then .cm_id = $id else . end' "$store" > "$tmp" \
                    && mv -f "$tmp" "$store" || rm -f "$tmp"
            else
                echo "needs-you.sh: corpusminder filing failed for $new ($(tr '\n' ' ' <"$errf")); kept in the local list only" >&2
            fi
            rm -f "$errf"
        fi
        write_md
        echo "$new"
        ;;
    verify)
        [ -n "$label" ] || die "verify needs a label (e.g. 1042a or N1)"
        resolve_closed_ec=4 resolve_open "$label"
        vcheck="$(jq -r --arg l "$label" 'select(.label == $l and .done != true) | .checkCmd // empty' "$store")"
        check_ec=0; check_out=""
        [ -z "$vcheck" ] || run_check "$vcheck"
        tmp="$(mktemp -p "$swarm" .tmp.needs-you-store.XXXXXX)"
        jq -c --arg l "$label" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg claim "$claim" \
            --argjson ec "$check_ec" --arg out "$check_out" --arg hascheck "$vcheck" \
            'if .label == $l then
                (if $hascheck != "" then .checkedAt = $at | .checkResult = $ec | .checkOutput = $out else . end)
                | (if $hascheck == "" or $ec == 0 then .verified = $at else . end)
                | (if $claim != "" then .claim = $claim else . end)
             else . end' "$store" > "$tmp" && mv -f "$tmp" "$store" \
            || { rm -f "$tmp"; die "could not update $store"; }
        write_md
        # Issue #1212: an open entry whose corpusminder link is dead (404) or points at someone else's
        # item is filed again and the new id stored. A network error or any other failure says nothing
        # about the link, so it never refiles (it would duplicate a live item).
        if [ "$backend" = corpusminder ]; then
            cmid="$(jq -r --arg l "$label" 'select(.label == $l and .done != true) | .cm_id // empty' "$store")"
            if [ -n "$cmid" ] && ! cm_item_check "$cmid" "$label" "$swarm_name" && { [ "$cm_item_state" = missing ] || [ "$cm_item_state" = notours ]; }; then
                errf="$(mktemp -p "$swarm" .tmp.needs-you-cm.XXXXXX)"
                if newid="$(cm_file "$label" 2>"$errf")" && [ -n "$newid" ]; then
                    tmp="$(mktemp -p "$swarm" .tmp.needs-you-store.XXXXXX)"
                    jq -c --arg l "$label" --argjson id "$newid" 'if .label == $l then .cm_id = $id else . end' "$store" > "$tmp" \
                        && mv -f "$tmp" "$store" || { rm -f "$tmp"; echo "needs-you.sh: filed $label again as corpusminder item $newid but could not save the id in $store" >&2; }
                    echo "needs-you.sh: $label pointed at corpusminder item $cmid, which is ${cm_item_desc}; filed it again as item $newid" >&2
                else
                    echo "needs-you.sh: $label points at corpusminder item $cmid, which is ${cm_item_desc}, and filing it again failed ($(tr '\n' ' ' <"$errf")); left as is" >&2
                fi
                rm -f "$errf"
            fi
        fi
        if [ "$check_ec" -ne 0 ]; then
            echo "needs-you.sh: $label check failed (exit $check_ec: ${check_out:-no output}); the ask may already be done. Item stays open, flagged CHECK FAILED. Close it with done $label if so." >&2
            exit 1
        fi
        ;;
    done)
        [ -n "$label" ] || die "done needs a label (e.g. 1042a or N1)"
        already_closed=0
        # A done on an already-closed item with --resolution/--followup attaches them to it.
        [ -z "$resolution$followups" ] || resolve_closed_attach=1
        resolve_open "$label"
        fu_json="$(printf '%s' "$followups" | jq -Rsc 'split("\n") | map(select(. != ""))')"
        if [ "$already_closed" = 1 ]; then
            old="$(jq -r --arg l "$label" 'select(.label == $l) | .resolution // empty' "$store")"
            if [ -n "$old" ] && [ -n "$resolution" ] && [ "$old" != "$resolution" ]; then
                echo "needs-you.sh: $label already has a resolution (\"$old\"); kept it and ignored the new one. Follow-ups were still added." >&2
                resolution=""
            fi
        fi
        tmp="$(mktemp -p "$swarm" .tmp.needs-you-store.XXXXXX)"
        jq -c --arg l "$label" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg res "$resolution" --argjson fu "$fu_json" --argjson ac "$already_closed" \
            'if .label == $l then (if $ac == 1 then . else .done = true | .closed = $at end)
                | (if $res != "" then .resolution = $res else . end)
                | (if ($fu | length) > 0 then .followups = ((.followups // []) + $fu | unique) else . end)
             else . end' "$store" > "$tmp" && mv -f "$tmp" "$store" \
            || { rm -f "$tmp"; die "could not update $store"; }
        write_md
        if [ "$backend" = corpusminder ]; then
            cmid="$(jq -r --arg l "$label" 'select(.label == $l) | .cm_id // empty' "$store")"
            if [ -n "$cmid" ]; then
                outcome="$(jq -c --arg l "$label" 'select(.label == $l) | {resolution: (.resolution // ""), followups: (.followups // [])}' "$store")"
                outcome_txt="$(jq -r '[(if .resolution != "" then "resolution: " + .resolution else empty end),
                    (if (.followups | length) > 0 then "follow-ups: " + (.followups | join(", ")) else empty end)] | join("; ")' <<<"$outcome")"
                if [ -n "$outcome_txt" ] || [ "$already_closed" != 1 ]; then
                    # Issue #1212: a cm_id may be left over from the server before 2026-12-16, where the
                    # same number is now someone else's item. Nothing is written (PATCH or /complete)
                    # until the item reads back as ours; otherwise warn once and leave it alone.
                    if cm_item_check "$cmid" "$label" "$swarm_name"; then
                        if [ -n "$outcome_txt" ]; then
                            # corpusminder has no comments endpoint (issue #1212), so the closing outcome is
                            # appended to the item's notes. The PATCH shape for fields is a guess: if the server
                            # replaces fields instead of merging, sending only resolution/followups would erase
                            # swarm/problem/do. So merge locally into what the GET returned and send every field
                            # back (cm_item_check guarantees fields is an object and the notes are known).
                            closing="$(jq -r --arg l "$label" '"Closed " + $l + "."
                                + (if .resolution != "" then "\nResolution: " + .resolution else "" end)
                                + (if (.followups | length) > 0 then "\nFollow-ups:\n" + (.followups | map("- " + .) | join("\n")) else "" end)' <<<"$outcome")"
                            merged="$(jq -c --argjson o "$outcome" --arg c "$closing" \
                                '{fields: (.fields + ({resolution: $o.resolution, followups: ($o.followups | join("\n"))} | with_entries(select(.value != ""))))}
                                  + {notes: ((.notes // "") | if . == "" then $c else . + "\n\n" + $c end)}' <<<"$cm_item_cur")"
                            cm_api PATCH "/api/items/$cmid" "$merged" >/dev/null 2>&1 \
                                || echo "needs-you.sh: could not record the outcome on corpusminder item $cmid for $label; add it there by hand ($outcome_txt)" >&2
                        fi
                        [ "$already_closed" = 1 ] || cm_api POST "/api/items/$cmid/complete" >/dev/null 2>&1 \
                            || echo "needs-you.sh: could not complete corpusminder item $cmid for $label; close it there by hand" >&2
                    else
                        case "$cm_item_state" in
                            unreadable) why="could not read corpusminder item $cmid ($cm_item_desc), so I cannot tell whether it is ours" ;;
                            missing)    why="corpusminder item $cmid does not exist on this server (the link is stale)" ;;
                            *)          why="corpusminder item $cmid is not ours: it is $cm_item_desc (the link is stale)" ;;
                        esac
                        echo "needs-you.sh: $why. Sent nothing to it (no notes, no complete); $label is closed locally.${outcome_txt:+ If it is ours, add by hand on item $cmid ($outcome_txt) and complete it there.}" >&2
                    fi
                fi
            fi
        fi
        ;;
    find)
        [ -n "$label" ] || die "find needs a label (e.g. A13)"
        [ -s "$store" ] || die "no item $label"
        lc="$(printf '%s' "$label" | tr '[:upper:]' '[:lower:]')"
        found="$(jq -rs --arg l "$lc" '[.[] | select((.label | ascii_downcase) == $l)] | last // empty
            | "\(.label) [\(if .done == true then "done " + (.closed // "") else "open" end)] \(.title)"
            + (if (.url // "") != "" then "\n  Item: \(.url)" else "" end)
            + (if (.cm_id // null) != null then "\n  corpusminder item: \(.cm_id)" else "" end)
            + "\n  Resolution: \(if (.resolution // "") != "" then .resolution else "(none recorded)" end)"
            + (if ((.followups // []) | length) > 0 then "\n  Follow-ups:" + ((.followups) | map("\n  - " + .) | join("")) else "\n  Follow-ups: (none recorded)" end)' "$store")"
        [ -n "$found" ] || die "no item $label"
        printf '%s\n' "$found"
        ;;
    echo-status)
        # Local only, never calls corpusminder: the operator already acted there (issue #1131).
        # Dismissed/done close the entry; snoozed hides it from digests; open un-snoozes.
        [ -n "$label" ] && [ -n "$status_arg" ] || die "echo-status needs a label and dismissed|done|snoozed|open"
        case "$status_arg" in dismissed|done|snoozed|open) ;; *) die "echo-status status is dismissed, done, snoozed or open, not '$status_arg'" ;; esac
        resolve_open "$label"
        tmp="$(mktemp -p "$swarm" .tmp.needs-you-store.XXXXXX)"
        jq -c --arg l "$label" --arg st "$status_arg" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            'if .label != $l then .
             elif $st == "dismissed" then .done = true | .closed = $at | .closed_by = "corpusminder" | .closed_reason = "dismissed by operator"
             elif $st == "done" then .done = true | .closed = $at | .closed_by = "corpusminder" | .closed_reason = "operator says it is handled"
             elif $st == "snoozed" then .snoozed = true | .snoozed_at = $at
             else del(.snoozed, .snoozed_at) end' "$store" > "$tmp" && mv -f "$tmp" "$store" \
            || { rm -f "$tmp"; die "could not update $store"; }
        write_md
        ;;
    check)
        # A hand-written list: a needs-you.md with no store, or one whose body
        # differs from what the store renders (the Updated: time is ignored).
        [ -f "$md" ] || exit 0
        # A missing store counts as an empty list, so `render --write` clears a stale file.
        # The verified/unverified age text on Claim lines flips by itself as a stamp ages (#1240), so it is ignored too.
        ny_norm() { grep -v '^Updated:' | sed -E 's/(verified|\(unverified since) [0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}\)?$/<stamp>/'; }
        if diff <(ny_norm < "$md") <(render_md | ny_norm) >/dev/null; then exit 0; fi
        # Older needs-you.sh layout: same header and same open labels as the store
        # means a render wrote it, not a hand (it is rewritten at the next add/done).
        IFS= read -r first_line < "$md" || true
        if [ -e "$store" ] && [[ $first_line =~ ^'## Needs you ('[0-9]+' open)'$ ]] \
            && [ "$(grep -oE '^- \*\*([A-Za-z][0-9]+|[a-z]*[0-9]+[a-z]+)\*\*' "$md" | tr -d '* -' | LC_ALL=C sort | paste -sd,)" = "$(open_items | jq -r '[.[].label] | sort | join(",")')" ]; then
            exit 0
        fi
        echo "needs-you.md does not match needs-you.jsonl (or no list exists): it was written by hand" >&2
        exit 3
        ;;
    render)
        # --write rewrites .swarm/needs-you.md from the store (an empty list when
        # nothing is open): the supported way to clear a stale hand-written file.
        if [ "$write" = 1 ]; then write_md; fi
        if [ "$json" = 1 ]; then
            open_items
        else
            render_md
            # #1091: stamp the content signature of this full render; lint-coordinator-reply.sh quiet-stale compares it.
            [ -d "$swarm" ] && signature > "$swarm/needs-you.rendered" 2>/dev/null || true
        fi
        ;;
    signature) signature ;;
    *) usage >&2; exit 2 ;;
esac
