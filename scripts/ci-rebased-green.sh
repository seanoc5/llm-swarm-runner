#!/usr/bin/env bash
#
# ci-rebased-green.sh — accept an earlier green CI run when a PR's current
# head is a clean rebase of it (issue #1053).
#
# Why: on a busy repo (corpusminder-spring: ~20 merges/day) every merge
# moves the base, so every PR behind it gets rebased and then waits a full
# fresh CI round (median push-to-result 64 min, mostly runner queueing) for
# a change whose own diff did not move. Projects that run a post-merge
# safety net on the default branch (an hourly master run) opt in with
# MERGE_ACCEPT_REBASED_GREEN=1 in <project>/.swarm/.env, and swarm-merge.sh
# --auto-* Gate 2 consults this script before sitting through ci-wait.sh.
#
# Accepts (exit 0) only when ALL of these hold:
#   a. the PR is open, not a draft, and MERGEABLE (no conflicts)
#   b. the current head's own CI is still PENDING (a green or red head is
#      ci-wait.sh's call, never overridden here)
#   c. an earlier head of this PR (the "before" side of one of its last
#      HEAD_REF_FORCE_PUSHED events, newest first) has green CI at the
#      run level (ci_fallback_run_state == pass) AND at least one completed
#      `success` run in EVERY workflow that has runs (a workflow whose runs
#      were all skipped makes the head not green, even if another workflow
#      is green: #996 no-lane-ran)
#   d. that earlier head and the current head carry the same PR diff: equal
#      `git patch-id --stable` of `git diff origin/<base>...<head>` AND equal
#      whitespace-exact changed lines, so the push changed only where the
#      commits sit, not what they change (a re-indent does not match), AND
#      equal `git diff --summary` (mode changes, renames, creates/deletes),
#      which neither of the other two sees: a script losing +x must re-run CI
#      (#1124)
# Anything unreadable fails closed (exit 1, a reason on stderr).
#
# Usage:
#   ci-rebased-green.sh <PR#> [--repo <owner/repo>]
#
# Output on accept: "ci-rebased-green: verified-head=<current head sha>" (the
# commit swarm-merge.sh pins --match-head-commit to) and a green-head= line.
#
# Exit codes:
#   0  accepted (see above)
#   1  not applicable / refused: reason printed; caller falls back to ci-wait.sh
#   4  usage error
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_ci-fallback.sh
. "$SCRIPT_DIR/_ci-fallback.sh"

USAGE="Usage: $0 <PR#> [--repo <owner/repo>]"
PR=""; REPO=""
while [ $# -gt 0 ]; do
    case "$1" in
        --repo) shift; REPO="${1:-}"; [ -n "$REPO" ] || { echo "$USAGE" >&2; exit 4; } ;;
        --repo=*) REPO="${1#--repo=}" ;;
        -h|--help) echo "$USAGE"; exit 0 ;;
        -*) echo "$USAGE" >&2; exit 4 ;;
        *) [ -z "$PR" ] || { echo "$USAGE" >&2; exit 4; }; PR="$1" ;;
    esac
    shift
done
[[ "$PR" =~ ^[0-9]+$ ]] || { echo "$USAGE" >&2; exit 4; }

REPO_ARGS=()
[ -z "$REPO" ] || REPO_ARGS=(--repo "$REPO")
# Project .swarm/.env may set CI_REBASED_GREEN_MAX_CANDIDATES (env-reload rule).
PROJECT_DIR="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/_load-env.sh" "$PROJECT_DIR"
MAX_CANDIDATES="${CI_REBASED_GREEN_MAX_CANDIDATES:-5}"

no() { echo "ci-rebased-green: not applicable — $*" >&2; exit 1; }

PR_JSON="$(gh pr view "$PR" "${REPO_ARGS[@]}" --json state,isDraft,mergeable,headRefOid,baseRefName 2>/dev/null)" \
    || no "gh pr view $PR failed"
[ "$(jq -r .state <<<"$PR_JSON")" = "OPEN" ] || no "PR #$PR is not open"
[ "$(jq -r .isDraft <<<"$PR_JSON")" = "false" ] || no "PR #$PR is a draft"
[ "$(jq -r .mergeable <<<"$PR_JSON")" = "MERGEABLE" ] || no "PR #$PR is not MERGEABLE"
HEAD="$(jq -r .headRefOid <<<"$PR_JSON")"
BASE="$(jq -r .baseRefName <<<"$PR_JSON")"
[ -n "$HEAD" ] && [ "$HEAD" != null ] && [ -n "$BASE" ] || no "PR #$PR head/base unreadable"

# (b) current head must be pending: green/red is ci-wait.sh's verdict.
ci_fallback_run_state "$HEAD" "${REPO_ARGS[@]}" || no "could not read CI runs for ${HEAD:0:7}"
[ "$CI_FALLBACK_STATE" = "pending" ] \
    || no "current head ${HEAD:0:7} CI is '$CI_FALLBACK_STATE', not pending (ci-wait.sh decides)"

# (c) earlier heads from the PR's force-push events.
if [ -n "$REPO" ]; then OWNER="${REPO%%/*}"; NAME="${REPO#*/}"
else
    OWNER="$(gh repo view --json owner --jq .owner.login 2>/dev/null)" || no "could not resolve repo owner"
    NAME="$(gh repo view --json name --jq .name 2>/dev/null)" || no "could not resolve repo name"
fi
# shellcheck disable=SC2016  # $o/$n/$p are GraphQL variables, not shell
CANDS="$(gh api graphql -f query='
  query($o:String!,$n:String!,$p:Int!){repository(owner:$o,name:$n){pullRequest(number:$p){
    timelineItems(last:20,itemTypes:[HEAD_REF_FORCE_PUSHED_EVENT]){nodes{... on HeadRefForcePushedEvent{beforeCommit{oid}}}}}}}' \
    -F o="$OWNER" -F n="$NAME" -F p="$PR" \
    --jq '[.data.repository.pullRequest.timelineItems.nodes[].beforeCommit.oid // empty] | reverse | .[]' 2>/dev/null)" \
    || no "could not read PR #$PR's force-push history"
[ -n "$CANDS" ] || no "PR #$PR has no force-push history (nothing to reuse)"

# (d) PR-diff identity needs the objects locally.
git fetch -q origin "$BASE" "refs/pull/$PR/head" 2>/dev/null || no "could not fetch origin/$BASE and PR #$PR's head"
# fingerprint = git's stable patch-id AND a hash of the exact changed lines.
# patch-id ignores whitespace, so on its own a re-indent-only push (which
# changes YAML/Python meaning) would reuse the old green run; the changed-line
# hash is position-independent but whitespace-exact, so a clean rebase matches
# and a re-indent does not. Neither sees a file-mode flip (patch-id ignores
# mode lines, and the changed-line hash drops headers), so `git diff --summary`
# (mode changes, renames) is hashed in as a third part (#1124).
patch_id() {  # $1 = commit-ish; echoes the fingerprint of origin/<base>...<commit>
    local pid lines summ
    pid="$(git diff "origin/$BASE...$1" 2>/dev/null | git patch-id --stable | cut -d' ' -f1)"
    [ -n "$pid" ] || return 0
    lines="$(git diff -U0 --no-color "origin/$BASE...$1" 2>/dev/null \
        | awk '/^diff --git/{h=1;next} /^@@/{h=0;next} !h && /^[+-]/{print}' | git hash-object --stdin)"
    summ="$(git diff --summary "origin/$BASE...$1" 2>/dev/null | git hash-object --stdin)"
    echo "$pid-$lines-$summ"
}
HEAD_PID="$(patch_id "$HEAD")"
[ -n "$HEAD_PID" ] || no "current head ${HEAD:0:7} has an empty diff against origin/$BASE"

n=0
while IFS= read -r old; do
    [ -n "$old" ] || continue
    n=$((n + 1)); [ "$n" -le "$MAX_CANDIDATES" ] || break
    [ "$old" != "$HEAD" ] || continue
    ci_fallback_run_state "$old" "${REPO_ARGS[@]}" || continue
    [ "$CI_FALLBACK_STATE" = "pass" ] || continue
    # "pass" also covers a head whose runs were ALL skipped (e.g. draft pushes);
    # that is no verdict (#996 "no lane ran" guard). Require a real success run
    # in EVERY workflow that has runs: an unrelated green workflow (labeler,
    # lint) must not mask a test workflow whose runs were all skipped.
    jq -e '[.[]] | length > 0 and (group_by(.workflowName) | all(.[]; any(.[]; .status == "completed" and .conclusion == "success")))' <<<"$CI_FALLBACK_DETAIL" >/dev/null 2>&1 \
        || { echo "ci-rebased-green: ${old:0:7} has a workflow with no successful run (all skipped?), skipping" >&2; continue; }
    git fetch -q origin "$old" 2>/dev/null || { echo "ci-rebased-green: ${old:0:7} not fetchable, skipping" >&2; continue; }
    OLD_PID="$(patch_id "$old")"
    if [ -n "$OLD_PID" ] && [ "$OLD_PID" = "$HEAD_PID" ]; then
        echo "ci-rebased-green: ${HEAD:0:7} is a clean rebase of ${old:0:7} (same diff, patch-id ${HEAD_PID:0:12}), whose CI is green — accepting it, no new round."
        echo "ci-rebased-green: green-head=$old"
        echo "ci-rebased-green: verified-head=$HEAD"
        exit 0
    fi
done <<<"$CANDS"
no "no earlier head of PR #$PR with green CI and an identical diff (checked $((n > MAX_CANDIDATES ? MAX_CANDIDATES : n)))"
