#!/usr/bin/env bash
#
# merge-ci-gate.sh — the last CI check before any swarm merge: one snapshot
# read of the PR's current head, no waiting. Called by swarm-merge.sh (plain
# and every --auto-*) and worker-merge.sh, after their own gates and CI wait.
#
# Refuses when any check that actually ran on the current head has failed.
# Failed = FAILURE, TIMED_OUT, STARTUP_FAILURE, a CANCELLED job that had
# started, or a commit status of FAILURE/ERROR. SKIPPED, NEUTRAL,
# ACTION_REQUIRED, STALE and a job cancelled before it started never ran, so
# they are ignored. The repos' plan returns 403 on the branch-protection API,
# so this gate is the only thing between a red check and the default branch.
# corpusminder-spring PR #3204: "Integration (Testcontainers)" was FAILURE on
# its final head and a plain swarm-merge.sh merged it 39 minutes later.
#
#   Flaky failure: re-run the failed job on the same head
#   (`gh run rerun <run-id> --failed`). Checks are grouped by workflow + job
#   name and the latest attempt decides (a newer run that SKIPPED the job also
#   supersedes earlier CANCELLED attempts, #1177), so a re-run that passes clears the
#   failure; while the re-run is still going the failure still blocks. A new
#   push clears it too (the gate only ever reads the current head).
#
# CI age: per #1053 a clean rebase may merge on the last green CI, so an old
# green run is fine by itself. It is refused (result=stale-ci, exit 1) only
# when the default branch changed the CI definition itself after that run
# was created: any commit touching a path in MERGE_CI_GATE_CI_PATHS (space-separated,
# default ".github/workflows"; corpusminder sets ".github/workflows scripts/ci")
# newer than the oldest passing check on the head. The age is the workflow
# run's created_at, which `gh run rerun` does not move (a re-run keeps the old
# commit's old checks but refreshes the check start times); a check that is
# not an Actions run keeps its own start time. The stale check runs whenever
# a check has passed, also while others are pending. Passed checks with no
# readable time fail closed (exit 4). (#1291: corpusminder-spring
# PR #5206 merged on a 12-27 green run after new structure checks reached
# master on 12-29, and master went red). Fix: merge the default branch into the
# PR and let CI run again. Humans may pass --allow-stale-ci (swarm-merge.sh
# --override-stale-ci); the unattended --auto-* paths never do.
# Interim protection until merging moves into corpusminder
# (corpusminder-spring #3620, llm-swarm-runner #1086).
#
# Usage: merge-ci-gate.sh <PR#> [--head <sha>] [--repo <owner/repo>] [--allow-stale-ci]
#   --head   refuse (exit 4) unless the PR's current head starts with <sha>
#   --allow-stale-ci  do not refuse a green run older than a CI-path change
#
# Output: human lines on stderr/stdout, then one machine line on stdout:
#   merge-ci-gate: result=<pass|no-ci|pending|failed|stale-ci|error> head=<sha> ...
#
# Exit codes:
#   0  nothing failed (passed, still running, or no CI ran)
#   1  a check that ran on the current head failed
#   4  could not read what the gate needs (fails closed: callers refuse)
set -uo pipefail

PR="" WANT_HEAD="" REPO="" ALLOW_STALE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --head) WANT_HEAD="${2:-}"; shift 2 ;;
        --head=*) WANT_HEAD="${1#*=}"; shift ;;
        --allow-stale-ci) ALLOW_STALE=1; shift ;;
        --repo) REPO="${2:-}"; shift 2 ;;
        --repo=*) REPO="${1#*=}"; shift ;;
        -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        -*) echo "merge-ci-gate: unknown option $1" >&2; exit 4 ;;
        *) [ -z "$PR" ] || { echo "merge-ci-gate: one PR number only" >&2; exit 4; }; PR="$1"; shift ;;
    esac
done
[[ "$PR" =~ ^[0-9]+$ ]] || { echo "usage: merge-ci-gate.sh <PR#> [--head <sha>] [--repo <owner/repo>] [--allow-stale-ci]" >&2; exit 4; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# CI_ROLLUP_DROP_LIVENESS_JQ: the swarm/worker liveness status is not CI (#536/#919).
# shellcheck source=_ci-fallback.sh
. "$SCRIPT_DIR/_ci-fallback.sh"
R=(); [ -n "$REPO" ] && R=(--repo "$REPO")

HEAD=""
out() { echo "merge-ci-gate: $*"; }
finish() {  # <rc> <result> [k=v ...]
    local rc="$1" result="$2"; shift 2
    echo "merge-ci-gate: result=$result head=${HEAD:-unknown} $*"
    exit "$rc"
}

# jq: normalise the rollup into per-check verdicts. Input: an array of rollup
# entries (CheckRun / StatusContext, as `gh pr view --json statusCheckRollup`
# gives them). Output: an array of {name, verdict: pass|fail|pending, url},
# one per workflow+job (or status context), the latest attempt deciding.
# A pending attempt after a failed one is still "fail": the failure is only
# cleared once a re-run has passed.
# shellcheck disable=SC2016
VERDICT_JQ="$CI_ROLLUP_DROP_LIVENESS_JQ"'

def ts: if (. // "") == "" then null else (try fromdateiso8601 catch null) end;
[ ci_real[]? |
  if (.__typename // "") == "StatusContext" or has("context") then
    { key: ("status:" + (.context // "?")), name: (.context // "?"),
      state: (if (.state == "PENDING" or .state == "EXPECTED") then "pending"
              elif .state == "SUCCESS" then "pass" else "fail" end),
      start: ((.startedAt // .createdAt) | ts), url: (.targetUrl // ""), runid: "" }
  else
    (.workflowName // .checkSuite.workflowRun.workflow.name // "") as $wf |
    { key: ("check:" + $wf + "/" + (.name // "?")),
      name: ((if $wf != "" then $wf + " / " else "" end) + (.name // "?")),
      state: ((.conclusion // "" | ascii_upcase) as $c |
              if (.status // "" | ascii_upcase) != "COMPLETED" then "pending"
              elif $c == "SUCCESS" then "pass"
              elif ($c == "FAILURE" or $c == "TIMED_OUT" or $c == "STARTUP_FAILURE") then "fail"
              elif $c == "CANCELLED" then
                  (if ((.startedAt // "") == "" or (.startedAt == .completedAt)) then "skip" else "fail" end)
              else "skip" end),
      start: ((.startedAt // .completedAt) | ts), url: (.detailsUrl // ""),
      runid: ([(.detailsUrl // "") | capture("/actions/runs/(?<r>[0-9]+)").r][0] // ""),
      canc: ((.conclusion // "" | ascii_upcase) == "CANCELLED"),
      skipped: ((.conclusion // "" | ascii_upcase) == "SKIPPED") }
  end ]
| group_by(.key)
| map( sort_by(.start // 0) as $g
       | ([$g[] | select(.state != "skip")]) as $ran
       | ($g[-1]) as $newest
       # A newer attempt that skipped the job (e.g. docs-only second run) supersedes
       # earlier CANCELLED attempts (replaced by concurrency, #1177); a real failure stays.
       | (if ($newest.skipped // false) then [$ran[] | select((.canc // false) | not)] else $ran end) as $g
       | select($g | length > 0)
       | ($g[-1]) as $last
       | { name: $last.name, url: $last.url, start: $last.start, runid: $last.runid,
           verdict: (if $last.state == "fail" then "fail"
                     elif $last.state == "pending" and ([$g[] | select(.state == "fail")] | length > 0) then "fail"
                     else $last.state end) } )
'

PR_JSON="$(gh pr view "$PR" "${R[@]}" --json headRefOid,baseRefName,statusCheckRollup 2>/dev/null)" \
    || { out "could not read PR #$PR (gh pr view failed); failing closed."; finish 4 error; }
HEAD="$(jq -r '.headRefOid // ""' <<<"$PR_JSON" 2>/dev/null)"
[[ "$HEAD" =~ ^[0-9a-f]{40}$ ]] \
    || { out "PR #$PR's head could not be read; failing closed."; finish 4 error; }
if [ -n "$WANT_HEAD" ]; then
    WANT_LC="$(tr 'A-F' 'a-f' <<<"$WANT_HEAD")"
    [ "${HEAD#"$WANT_LC"}" != "$HEAD" ] \
        || { out "PR #$PR's head is ${HEAD:0:12}, not $WANT_HEAD: it moved; re-run the gates."; finish 4 error; }
fi
V="$(jq -c "(.statusCheckRollup // []) | $VERDICT_JQ" <<<"$PR_JSON" 2>/dev/null)" \
    || { out "could not parse PR #$PR's check rollup; failing closed."; finish 4 error; }

FAILS="$(jq -r '.[] | select(.verdict == "fail") | "  - \(.name)\(if .url != "" then " (" + .url + ")" else "" end)"' <<<"$V")"
N_PASS="$(jq '[.[] | select(.verdict == "pass")] | length' <<<"$V")"
N_PEND="$(jq '[.[] | select(.verdict == "pending")] | length' <<<"$V")"

if [ -n "$FAILS" ]; then
    echo "merge-ci-gate: REFUSED (failed check) — PR #$PR has a failed check on its current head ${HEAD:0:12}:" >&2
    printf '%s\n' "$FAILS" >&2
    echo "  If it is flaky, re-run the failed job on this same head (gh run rerun <run-id> --failed, run id from the link above) and merge again once it passes; otherwise fix and push." >&2
    finish 1 failed "failed=$(grep -c . <<<"$FAILS")"
fi
# #1291: refuse a green run older than a change to the CI definition on the base.
# Runs whenever a check has passed, pending checks or not.
if [ "$N_PASS" -gt 0 ]; then
    RP="{owner}/{repo}"; [ -z "$REPO" ] || RP="$REPO"
    RUNS="{}"
    if [ "$(jq '[.[] | select(.verdict == "pass" and .runid != "")] | length' <<<"$V")" -gt 0 ]; then
        # created_at of each workflow run on this head: a re-run keeps it.
        RUNS="$(gh api "repos/$RP/actions/runs?head_sha=$HEAD&per_page=100" \
            --jq '[.workflow_runs[] | {key: (.id | tostring), value: .created_at}] | from_entries' 2>/dev/null)" \
            && jq -e 'type == "object"' <<<"$RUNS" >/dev/null 2>&1 \
            || { out "could not list the workflow runs of ${HEAD:0:12} (gh api failed); failing closed."; finish 4 error; }
    fi
    # A passing Actions check must map to a run; its own start time is only for non-Actions checks.
    CI_START="$(jq -r --argjson runs "$RUNS" '
        def ts: if (. // "") == "" then null else (try fromdateiso8601 catch null) end;
        [.[] | select(.verdict == "pass")
         | if .runid != "" then (($runs[.runid] // "") | ts) else .start end
         | select(. != null)]
        | if length > 0 then min | todate else "" end' <<<"$V" 2>/dev/null)"
    UNMAPPED="$(jq -r --argjson runs "$RUNS" '[.[] | select(.verdict == "pass" and .runid != "" and (($runs[.runid] // "") == ""))] | length' <<<"$V" 2>/dev/null)"
    if [ -z "$CI_START" ] || [ "${UNMAPPED:-1}" != 0 ]; then
        out "PR #$PR passed $N_PASS check(s) but their creation time could not be read; failing closed (cannot tell whether CI is older than a CI-definition change)."
        finish 4 error
    fi
    BASE="$(jq -r '.baseRefName // "master"' <<<"$PR_JSON")"
    STALE_PATHS=""
    for P in ${MERGE_CI_GATE_CI_PATHS:-.github/workflows}; do
        N="$(gh api "repos/$RP/commits?sha=$BASE&since=$CI_START&path=$P&per_page=1" --jq length 2>/dev/null)" \
            || { out "could not list $BASE commits touching $P (gh api failed); failing closed."; finish 4 error; }
        [[ "$N" =~ ^[0-9]+$ ]] \
            || { out "unreadable commit list for $BASE path $P; failing closed."; finish 4 error; }
        [ "$N" -eq 0 ] || STALE_PATHS="$STALE_PATHS $P"
    done
    if [ -n "$STALE_PATHS" ]; then
        if [ "$ALLOW_STALE" = 1 ]; then
            out "WARNING: PR #$PR's CI (created $CI_START) is older than a change to${STALE_PATHS} on $BASE; allowed by --allow-stale-ci."
        else
            echo "merge-ci-gate: REFUSED (stale CI) — PR #$PR's green CI was created $CI_START, but $BASE has changed${STALE_PATHS} since." >&2
            echo "  CI is older than the current checks (re-running old CI does not help); merge $BASE into the PR and let CI run again. (Human override: --allow-stale-ci / swarm-merge.sh --override-stale-ci.)" >&2
            finish 1 stale-ci "ci-created=$CI_START paths=$(echo $STALE_PATHS | tr ' ' ,)"
        fi
    fi
fi
if [ "$N_PEND" -gt 0 ]; then
    out "WARNING: PR #$PR's CI is still running on ${HEAD:0:12} ($N_PEND check(s) pending, $N_PASS passed); nothing has failed, so this gate does not refuse."
    finish 0 pending "pending=$N_PEND"
fi
if [ "$N_PASS" -gt 0 ]; then
    out "PR #$PR: $N_PASS check(s) passed on ${HEAD:0:12}, none failed."
    finish 0 pass
fi
out "WARNING: no CI check ran on PR #$PR's head ${HEAD:0:12}; nothing to fail."
finish 0 no-ci
