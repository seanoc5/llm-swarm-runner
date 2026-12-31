#!/usr/bin/env bash
#
# available-issues.sh — gh-level filter for "issues a worker could pick up".
#
# Implements the mechanical half of the AVAILABLE computation defined in
# prompts/coordinator.md ("Computing AVAILABLE"): stop-labels, owner-labels,
# and assignee scoping. The judgment half (tracking/meta issues, policy-blocked,
# PR-already-linked, pre-baked epic decompositions) stays with the coordinator.
#
# Env:
#   OWNER_LABELS                comma-separated labels treated as "owned by a
#                               human"; each is excluded unless it equals the
#                               authenticated gh login
#   INCLUDE_ASSIGNED_TO_OTHERS  1 = any assignee (still minus stop/owner
#                               labels); default scopes to @me or unassigned
#   EXTRA_STOP_LABELS           comma-separated labels excluded like the
#                               built-in stop-labels; default "demo" (kept-open
#                               fodder for demo-driver.sh, see #409). Set to ""
#                               to re-include them for this run.
#
# Output: JSON array of {number,title,assignees,labels}, deduped by number.
#
# GitHub sometimes refuses --search and --label calls ("API rate limit already
# exceeded") while plain lists still work (#1343). When the search path fails,
# fall back to one unfiltered `gh issue list` and filter labels/assignees
# locally with jq; the result is the same set.
#
# Exit:
#   0  ok (empty array is a valid answer)
#   *  gh/jq failure passed through (also when the fallback fails too)

set -euo pipefail

ME=$(gh api user --jq .login)

SEARCH="-label:blocked -label:deferred -label:awaiting-review"
STOPS="blocked deferred awaiting-review"

IFS=',' read -ra _extra_stop_labels <<< "${EXTRA_STOP_LABELS-demo}"
for L in "${_extra_stop_labels[@]}"; do
    L="${L// /}"
    [ -z "$L" ] && continue
    SEARCH="$SEARCH -label:$L"
    STOPS="$STOPS $L"
done

if [ -n "${OWNER_LABELS:-}" ]; then
    IFS=',' read -ra _labels <<< "$OWNER_LABELS"
    for L in "${_labels[@]}"; do
        L="${L// /}"
        [ -z "$L" ] && continue
        # A label matching our own login is not a stop signal for us.
        [ "$L" = "$ME" ] || { SEARCH="$SEARCH -label:$L"; STOPS="$STOPS $L"; }
    done
fi

FIELDS="number,title,assignees,labels"

search_path() {
    if [ "${INCLUDE_ASSIGNED_TO_OTHERS:-0}" = "1" ]; then
        gh issue list --state open --search "$SEARCH" --limit 100 --json "$FIELDS"
    else
        # Union of assigned-to-me and unassigned, deduped by issue number.
        {
            gh issue list --state open --assignee "$ME" --search "$SEARCH" \
                --limit 100 --json "$FIELDS" || return 1
            gh issue list --state open --search "no:assignee $SEARCH" \
                --limit 100 --json "$FIELDS" || return 1
        } | jq -s 'add | unique_by(.number)'
    fi
}

# No --search, no --label: list everything open and filter here.
fallback_path() {
    gh issue list --state open --limit 500 --json "$FIELDS" |
        jq --arg me "$ME" --arg stops "$STOPS" \
           --argjson all "$([ "${INCLUDE_ASSIGNED_TO_OTHERS:-0}" = "1" ] && echo true || echo false)" '
            ($stops | ascii_downcase | split(" ") | map(select(. != ""))) as $stop
            | map(select(
                ([.labels[].name | ascii_downcase] | any(. as $l | $stop | index($l))) | not))
            | map(select($all or (.assignees | length == 0)
                         or any(.assignees[]; .login == $me)))
            | unique_by(.number)'
}

if OUT="$(search_path 2>/dev/null)"; then
    printf '%s\n' "$OUT"
else
    echo "available-issues: search call failed; falling back to a plain list (#1343)" >&2
    fallback_path
fi
