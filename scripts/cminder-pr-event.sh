#!/usr/bin/env bash
#
# cminder-pr-event.sh — record that a PR was merged or closed so the next
# cminder-events.sh sweep sends a pr_merged / pr_closed event (issue #1132).
# The corpusminder swarm desk drops a PR group once its newest event is a
# closed kind; without this it kept merged PRs listed as ready for 7 days.
#
#   cminder-pr-event.sh record merged|closed <pr> [--issue N] [--url URL] [--project DIR]
#   cminder-pr-event.sh backfill [--project DIR]    # one-off: PRs named in pr_ci_green notes
#
# `record` only writes <project>/.swarm/pr-events/<state>-<pr>.json (no network,
# no gate, idempotent, never fails the caller). The sweep owns the opt-in gate,
# the spool and the POST; eventKey there is "merge:<repo>#<pr>" / "close:<repo>#<pr>".
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cmd="${1:-}"; shift || true
project="${CLAUDE_PROJECT_DIR:-$PWD}"

record() {
    local state="$1" pr="$2"; shift 2
    local issue="" url=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --issue) issue="${2-}"; shift 2 ;;
            --url) url="${2-}"; shift 2 ;;
            --project) project="${2-}"; shift 2 ;;
            *) shift ;;
        esac
    done
    case "$state" in merged|closed) ;; *) echo "cminder-pr-event: state must be merged|closed" >&2; return 0 ;; esac
    [[ "$pr" =~ ^[0-9]+$ ]] || { echo "cminder-pr-event: bad PR number '$pr'" >&2; return 0; }
    command -v jq >/dev/null 2>&1 || return 0
    project="$(cd "$project" 2>/dev/null && pwd)" || return 0
    local dir="$project/.swarm/pr-events" tmp
    [ -e "$dir/$state-$pr.json" ] && return 0
    if [ -z "$url" ]; then
        local remote slug
        remote="$(git -C "$project" remote get-url origin 2>/dev/null || true)"
        slug="$(sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##' <<<"$remote")"
        [[ "$slug" =~ ^[^/]+/[^/]+$ ]] && url="https://github.com/$slug/pull/$pr"
    fi
    mkdir -p "$dir" 2>/dev/null || return 0
    tmp="$(mktemp -p "$dir" .tmp.XXXXXX 2>/dev/null)" || return 0
    jq -n --arg state "$state" --arg pr "$pr" --arg issue "$issue" --arg url "$url" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{state:$state, pr:($pr|tonumber), at:$at}
         + (if $issue != "" then {issue:($issue|tonumber? // empty)} else {} end)
         + (if $url != "" then {pr_url:$url} else {} end)' > "$tmp" 2>/dev/null \
        && mv -f "$tmp" "$dir/$state-$pr.json" || rm -f "$tmp"
    return 0
}

case "$cmd" in
    record) record "$@" ;;
    backfill)
        while [ $# -gt 0 ]; do case "$1" in --project) project="${2-}"; shift 2 ;; *) shift ;; esac; done
        project="$(cd "$project" && pwd)" || exit 2
        command -v gh >/dev/null 2>&1 || { echo "cminder-pr-event: gh is needed" >&2; exit 2; }
        # shellcheck source=scripts/_load-env.sh
        . "$SELF_DIR/_load-env.sh" "$project"
        inbox="${COORD_INBOX_DIR:-$project/.swarm/coord-inbox}"
        n=0
        while IFS= read -r pr; do
            st="$(cd "$project" && gh pr view "$pr" --json state -q .state 2>/dev/null || true)"
            case "$st" in
                MERGED) record merged "$pr" --project "$project"; n=$((n + 1)) ;;
                CLOSED) record closed "$pr" --project "$project"; n=$((n + 1)) ;;
            esac
        done < <(grep -h -o -E 'PR #[0-9]+ \(worker' \
                    "$inbox"/*pr_ci_green*.md "$inbox"/processed/*pr_ci_green*.md 2>/dev/null \
                 | grep -o -E '[0-9]+' | sort -un)
        echo "cminder-pr-event: backfill recorded $n merged/closed PR(s); the next cminder-events.sh sweep sends them"
        ;;
    *) echo "usage: cminder-pr-event.sh record merged|closed <pr> [...] | backfill" >&2; exit 2 ;;
esac
