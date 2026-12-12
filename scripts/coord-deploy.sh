#!/usr/bin/env bash
#
# coord-deploy.sh — a coordinator redeploys ITS OWN app, with the guards (issue #1169).
#
#   coord-deploy.sh run m [--commit SHA40] [--dry-run] [--project DIR]
#   coord-deploy.sh run k --commit SHA --approval <cminder_answer inbox file> [--dry-run] [--project DIR]
#   coord-deploy.sh suggest --commit SHA --result TEXT [--url U] [--project DIR]
#
# m = minti9 (dev): the coordinator may deploy without asking.
# k = kdeyoga: only after the operator approved the "Restart suggested" item. The
#     approval is the operator's answer (an Admin/Owner posting without an API key),
#     which cminder-answers.sh delivers as a *-cminder_answer-* inbox file naming that
#     item. The item names one commit and --commit must be it. A file that is not one of those, names no open restart item for this app or another commit, answers anything but approve/yes/go,
#     has no plain yes in it, or was already used once, is refused.
#
# The app is never an argument: it is SWARM_DEPLOY_APP from <project>/.swarm/.env
# (e.g. fand-app). Unset = no deploys for this swarm. One swarm, one app.
# corpusminder (the web app) never runs a restart; it only carries the answer.
# Workers (Docker) never deploy: the script refuses inside a container.
#
# Knobs: SWARM_DEPLOY_APP, SWARM_DEPLOY_CMD (default /opt/work/sysadmin/deploy-app.sh;
# called as: CMD <m|k> <app> [--commit=<40-char SHA>] [--dry-run]; it waits for healthy and rolls back itself),
# SWARM_DEPLOY_STATUS_CMD (called as: CMD <m|k> <app>; prints the deployed commit and
# exits 0 when the app is healthy. Needed by `suggest` for its --check, and by `run k`,
# which refuses unless minti9 reports exactly the approved 40-char commit).
#
# Prints the deploy script's output, then one line: DEPLOY RESULT: verified | rolled-back | failed.
# rolled-back needs the host script's rollback line "==> rolling <app> on <host> back to <bak>" (printed BEFORE it
# copies the jar and restarts), then a verify "OK (http ...)" line AFTER it (the old build is live), and no "NOT roll"
# line. A rollback line with a FAILED verify or nothing after it (the rollback itself failed), an OK that only
# precedes the rollback line (the first deploy's own verify), "failed to start ... rolling back" alone,
# "left running, NOT rolled back", "NOT rolling back" and anything unrecognised are failed.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "coord-deploy.sh: $*" >&2; exit 2; }
case "${1:-}" in -h|--help|"") sed -n '3,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; [ -n "${1:-}" ]; exit $? ;; esac

cmd="$1"; shift
target=""
[ "$cmd" != run ] || { target="${1:-}"; [ $# -gt 0 ] && shift; }
approval=""; dry=0; commit=""; result=""; url=""; project="${CLAUDE_PROJECT_DIR:-$PWD}"
while [ $# -gt 0 ]; do
    case "$1" in
        --approval) approval="${2-}"; shift 2 ;;
        --dry-run)  dry=1; shift ;;
        --commit)   commit="${2-}"; shift 2 ;;
        --result)   result="${2-}"; shift 2 ;;
        --url)      url="${2-}"; shift 2 ;;
        --project)  project="${2-}"; shift 2 ;;
        *) die "unknown argument $1 (the app is never an argument: it is SWARM_DEPLOY_APP)" ;;
    esac
done
project="$(cd "$project" && pwd)" || die "no such project $project"

# shellcheck source=scripts/_load-env.sh
. "$SELF_DIR/_load-env.sh" "$project"

[ -z "${COORD_DEPLOY_IN_CONTAINER-$( [ -f /.dockerenv ] && echo 1 )}" ] || die "workers never deploy (running in a container)"
app="${SWARM_DEPLOY_APP:-}"
[ -n "$app" ] || die "SWARM_DEPLOY_APP is not set in $project/.swarm/.env: this swarm has no app to redeploy"
[[ "$app" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || die "SWARM_DEPLOY_APP '$app' is not a plain app name"
deploy_cmd="${SWARM_DEPLOY_CMD:-/opt/work/sysadmin/deploy-app.sh}"
store="$project/.swarm/needs-you.jsonl"

case "$cmd" in
run)
    case "$target" in m|k) ;; *) die "target is m (minti9) or k (kdeyoga), not '${target}'" ;; esac
    if [ "$target" = k ]; then
        [ -n "$approval" ] && [ -n "$commit" ] || die "kdeyoga needs the operator's approval of one commit: file a Restart suggested item (suggest), then pass --commit SHA --approval <the cminder_answer inbox file>"
        [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "kdeyoga needs --commit as the full 40-character SHA (a short one can match another build)"
        [ -n "${SWARM_DEPLOY_STATUS_CMD:-}" ] || die "SWARM_DEPLOY_STATUS_CMD is not set: cannot confirm minti9 runs ${commit:0:9}"
        case "$(basename "$approval")" in *-cminder_answer-*.md) ;; *) die "--approval must be a *-cminder_answer-* inbox file (an operator instruction); a cminder_info file is not approval" ;; esac
        [ -f "$approval" ] || die "approval file $approval not found"
        label="$(sed -n 's/^Operator answer from corpusminder to needs-you item \([^ ]*\) .*/\1/p' "$approval")"; label="${label%%$'\n'*}"
        [ -n "$label" ] || die "$approval does not name a needs-you item"
        [ -s "$store" ] || die "no needs-you store at $store"
        title="$(jq -r --arg l "$label" 'select(.label == $l and (.done | not)) | .title' "$store" | tail -n 1)"
        case "$title" in "Restart suggested: $app "*|"Restart suggested: $app") ;; *) die "item $label ('$title') is not an open Restart suggested item for $app" ;; esac
        case "$title" in *"(commit ${commit:0:9})") ;; *) die "item $label ('$title') approves a different commit than ${commit:0:9}: not deploying" ;; esac
        # The operator's words must be a plain yes: "no", a question or anything else is not approval.
        reply="$(sed -n '/This is an instruction from the operator:$/,$p' "$approval" | sed '1d' | grep -v '^[[:space:]]*$' | sed -n 1p)"
        grep -qiE '^[[:space:]]*(approve[d]?|yes|y|go|ok|okay|deploy)[[:space:]]*[.!]?[[:space:]]*$' <<<"$reply" || die "the operator's answer ('$reply') is not a plain approval (approve / yes / go): not deploying"
        used="$project/.swarm/deploy-approvals-used"
        ! grep -qxF "$(basename "$approval")" "$used" 2>/dev/null || die "approval $(basename "$approval") was already used"
    fi
    if [ "$target" = k ]; then
        m_sha="$("$SWARM_DEPLOY_STATUS_CMD" m "$app" 2>/dev/null)" || m_sha=""
        [ "$m_sha" = "$commit" ] || die "minti9 does not run ${commit:0:9} (status says '${m_sha:0:40}'): deploy it there first; not deploying to kdeyoga"
    fi
    [ -x "$deploy_cmd" ] || die "deploy script $deploy_cmd is not executable here (it lives on the host, not in a worker container)"
    [ "$target" = m ] && [ -n "$commit" ] && { [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "--commit must be the full 40-character SHA"; }
    args=("$target" "$app"); [ -z "$commit" ] || args+=("--commit=$commit"); [ "$dry" = 0 ] || args+=(--dry-run)
    out="$("$deploy_cmd" "${args[@]}" 2>&1)"; ec=$?
    printf '%s\n' "$out"
    [ "$target" != k ] || [ "$dry" = 1 ] || printf '%s\n' "$(basename "$approval")" >> "$project/.swarm/deploy-approvals-used"
    if [ "$ec" = 0 ]; then echo "DEPLOY RESULT: verified ($target $app)"
    elif ! grep -qE 'NOT roll' <<<"$out" && awk '/==> rolling [^[:space:]]+ on [^[:space:]]+ back to /{ok=0; seen=1; next} seen && /^[[:space:]]*OK \(http/{ok=1} END{exit !ok}' <<<"$out"; then echo "DEPLOY RESULT: rolled-back ($target $app, exit $ec)"
    else echo "DEPLOY RESULT: failed ($target $app, exit $ec)"; fi
    exit "$ec"
    ;;
suggest)
    [ -n "$commit" ] || die "suggest needs --commit SHA"
    [ -n "$result" ] || die "suggest needs --result TEXT (what minti9 reported)"
    [[ "$commit" =~ ^[0-9a-f]{7,40}$ ]] || die "--commit must be a hex SHA"
    [ -n "${SWARM_DEPLOY_STATUS_CMD:-}" ] || die "SWARM_DEPLOY_STATUS_CMD is not set: suggest cannot build its --check"
    short="${commit:0:9}"
    check="[ \"\$($SWARM_DEPLOY_STATUS_CMD m $app 2>/dev/null)\" = \"$commit\" ] && [ \"\$($SWARM_DEPLOY_STATUS_CMD k $app 2>/dev/null)\" != \"$commit\" ]"
    exec "$SELF_DIR/needs-you.sh" add --kind decision --project "$project" \
        --title "Restart suggested: $app on kdeyoga (commit $short)" \
        --background "Commit $short of $app merged and was redeployed on minti9, the dev host: $result. kdeyoga (the test host) is still on the older build. Approving lets this swarm's coordinator run the deploy script for $app on kdeyoga, which waits for healthy and rolls back by itself if it fails. Saying no leaves kdeyoga on the old build." \
        --risk "kdeyoga restarts $app for about a minute; automatic rollback if unhealthy" \
        --rec "Approve once minti9 looks right" \
        --default "kdeyoga stays on the old build" \
        ${url:+--url "$url"} \
        --check "$check" \
        --do "Answer this item in the corpusminder forum (https://corpusminder.oconeco.com) with approve"
    ;;
*) die "unknown command $cmd (run | suggest)" ;;
esac
