#!/usr/bin/env bash
#
# ci-wait.sh — the correct sequence for waiting on a PR's CI, so workers
# stop hand-rolling `until gh run list ... | grep -q <sha>; do sleep 5;
# done` loops (see prompts/worker.md "Run long commands in the foreground").
#
# Sequence:
#   1. Mergeability check first. `pull_request`-triggered workflows check
#      out the merge-preview ref (refs/pull/N/merge). When the PR is
#      CONFLICTING/DIRTY against its base, GitHub can't build that ref, so
#      no workflow run is EVER created — not pending, not failed, silence.
#      A poll loop watching for that run would spin until its timeout with
#      no failure signal. Catch this before waiting, not after.
#   2. One bounded foreground poll of `gh pr checks`, fixed interval, hard
#      deadline — never an unbounded loop.
#
# Fine-grained personal access tokens (see docs/gh-token-scoping.md): GitHub
# offers no "Checks" permission for this token type, so `gh pr checks` fails
# outright with "Resource not accessible by personal access token" — not a
# real/pending/failed result, a permission error. When that text is seen
# once, this script switches for the rest of the run to polling
# `gh run list --commit <sha>` instead (needs only Actions: read, which
# these tokens already have) and maps the runs itself: any completed run
# concluding failure/cancelled/timed_out/action_required/startup_failure/
# stale → fail; once every run has completed with success/skipped/neutral
# → pass; otherwise (anything still queued/in_progress, or no runs yet) →
# pending. Exit codes and the deadline are unchanged. Behaviour with a
# normal OAuth login token (which can read Checks) is unaffected — the
# fallback only engages on that exact permission-error text.
#
# Usage:
#   ci-wait.sh <PR#> [timeout-seconds] [--repo <owner/repo>]
#
#   --repo   target a PR in a different repo than the current directory's
#            (passed straight through to every `gh` call below; issue #473
#            "also noticed" — a worker's first call on fand-etl PR #1063
#            used --repo and hit "line 67: repo: unbound variable" because
#            the flag didn't exist yet).
#
# issue #596: a job whose `if:`/`needs:` makes it conditional on an earlier
# job in the SAME workflow run (e.g. a "detect changes" job gating a
# downstream "Integration" job) can take real wall-clock MINUTES — not
# seconds — to even become eligible to run, if the runner it needs is busy
# (corpusminder-spring's self-hosted runner serves five repos). A poll that
# lands anywhere in that window sees only the already-finished, already-
# green jobs — "all CURRENTLY KNOWN checks are green" is indistinguishable
# from "every check that will ever exist for this commit is green" from a
# single `gh pr checks` snapshot. corpusminder-spring PR #1126 (run
# 37944084110) is exactly this race: Fast finished 14:27:50, `--auto-low`
# merged at 14:32:02 with only Fast's check visible, Detect didn't even
# START until 14:39:16, and Integration (which `needs: [detect]`) ran
# 14:43:14-14:53:54 and failed. A time-based "wait N seconds and then trust
# it" guard was considered and rejected: the real gap here was over 11
# minutes, so any fixed settle short enough to not slow down every ordinary
# merge would have been too short to have caught this actual incident.
#
# What actually distinguishes "really done" from "looks done so far" is the
# workflow RUN's own top-level status, which GitHub does not flip to
# "completed" until every job in that run's DAG — however many there turn
# out to be, however late a conditional one registers — has reached a
# terminal state. That signal is already computed by
# ci_fallback_run_state() (the same helper this script already uses when
# `gh pr checks` is unreadable at all) from `gh run list --commit`, which
# needs only Actions:read — permission this script already requires for
# its fallback path, so cross-checking with it costs nothing new. So a
# `gh pr checks` exit 0 is now a candidate, not a verdict: it's confirmed
# against ci_fallback_run_state before ci-wait.sh will actually exit 0, and
# an unconfirmed (still-running, or uncheckable) run is treated as pending,
# same as any other in-progress check — it keeps polling, and times out
# (refuses) rather than merging on it. At 14:32:02 in the real incident,
# `gh run list` for this commit shows exactly this: one run, status
# "in_progress" (it stayed that way until 14:53:55) — the cross-check
# would have kept Gate 2 waiting right through it.
#
# Env:
#   CI_WAIT_TIMEOUT_SECONDS   default deadline if no arg given (default 570, under the 600s Bash tool max)
#   CI_WAIT_POLL_SECONDS      poll interval (default 15)
#
# Exit codes:
#   0  all required checks passing
#   1  one or more checks failed
#   2  timeout — still pending when the deadline hit. This is the ONLY exit
#      code that means "waited"; every other non-zero exit (1/3/4/5) is a
#      fast refusal reached on or near the first poll, with no deadline
#      involved at all. issue #629: a caller that sees exit 2 return in far
#      less than the configured timeout is NOT looking at a documented fast-
#      refusal case — the deadline check (`[ "$NOW" -lt "$DEADLINE" ]`) can
#      only fail once that many real wall-clock seconds have actually
#      elapsed, so a quick exit 2 means either the caller's OWN surrounding
#      timeout (a shell `timeout`, or a harness's default foreground limit —
#      see prompts/worker.md "Run long commands in the foreground") killed
#      the process before ci-wait.sh's internal deadline, with the kill then
#      misread as this script's own exit code, or TIMEOUT/CI_WAIT_TIMEOUT_SECONDS
#      resolved to something smaller than intended. To make this unambiguous
#      without needing to reproduce it, the timeout message below always
#      names the actual measured elapsed seconds next to the configured
#      deadline — a real timeout, those two numbers are close; a
#      caller-side kill misattributed as exit 2, they won't be.
#   3  PR is CONFLICTING/DIRTY against its base — no run will ever fire;
#      rebase onto the base branch and re-push before waiting again
#   4  usage / gh error
#   5  no CI checks are configured on this repo at all — distinct from a
#      real failure (1): nothing ran, so nothing failed. A caller that wants
#      "pass with a loud warning" instead of "refuse" for a CI-less project
#      (swarm-merge.sh --auto-low Gate 2 does exactly this) should treat 5
#      separately from 1; a caller that wants any non-green to refuse can
#      still treat 5 like any other non-zero exit.
#
#      `gh pr checks` reporting "no checks reported on the ... branch" is
#      NOT by itself proof of 5 — that same message also fires in the real,
#      ordinary race where CI *is* configured but this push's workflow run
#      hasn't been registered by GitHub yet (a window of seconds after
#      `git push`, sometimes longer). Trusting the message on its own would
#      recreate the exact failure this script exists to close (#452: PR #713
#      merged before its CI had actually run). So a "no checks reported"
#      reading is resolved against a repo-level, timing-independent signal —
#      the workflow count from `gh api .../actions/workflows` — instead of
#      the message text alone: zero workflows configured → 5, immediately.
#      One or more workflows configured but this snapshot still shows no
#      checks → treated as PENDING (keeps polling, same as gh pr checks
#      exit 8), not as absence; it either resolves to a real check result or
#      times out (2) like any other slow-to-start CI.
#
#      issue #639: one or more workflows configured is itself not quite
#      enough — a `pull_request`-triggered workflow with a `paths-ignore`
#      (or a `paths` allowlist this PR's changed files don't match) will
#      never produce a run for THIS commit, no matter how long this script
#      polls (civicstrata#602/#603: a docs-only PR in a repo whose CI
#      skips docs paths ran the full 595s timeout, exit 124, with zero runs
#      ever registering). So once the workflow count is confirmed nonzero,
#      `ci_fallback_workflows_relevant_to_pr` (`_ci-fallback.sh`) checks
#      the actual path filters against the changed files; only its
#      confident "no" is treated as absence (exit 5, same as zero
#      workflows) — anything it can't resolve confidently still falls
#      through to PENDING, same fail-toward-waiting posture as every other
#      ambiguous case in this script.
#
# Run this in the foreground with an explicit Bash timeout that covers the
# deadline below (e.g. timeout-seconds + ~30s of slack for gh calls).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_ci-fallback.sh
. "$SCRIPT_DIR/_ci-fallback.sh"

USAGE="Usage: $0 <PR#> [timeout-seconds] [--repo <owner/repo>]"

PR=""
TIMEOUT_ARG=""
REPO=""
while [ $# -gt 0 ]; do
    case "$1" in
        --repo)
            shift
            REPO="${1:-}"
            [ -n "$REPO" ] || { echo "$USAGE" >&2; exit 4; }
            ;;
        --repo=*) REPO="${1#--repo=}" ;;
        -h|--help) echo "$USAGE"; exit 0 ;;
        -*) echo "ci-wait: ERROR: unknown flag '$1'" >&2; echo "$USAGE" >&2; exit 4 ;;
        *)
            if [ -z "$PR" ]; then
                PR="$1"
            elif [ -z "$TIMEOUT_ARG" ]; then
                TIMEOUT_ARG="$1"
            else
                echo "ci-wait: ERROR: too many arguments" >&2; echo "$USAGE" >&2; exit 4
            fi
            ;;
    esac
    shift
done

[ -n "$PR" ] || { echo "$USAGE" >&2; exit 4; }
TIMEOUT="${TIMEOUT_ARG:-${CI_WAIT_TIMEOUT_SECONDS:-570}}"
POLL="${CI_WAIT_POLL_SECONDS:-15}"

REPO_ARGS=()
API_REPO_PATH="repos/{owner}/{repo}"
if [ -n "$REPO" ]; then
    REPO_ARGS=(--repo "$REPO")
    API_REPO_PATH="repos/$REPO"
fi

# issue #643: every `gh pr view` JSON read below keeps stdout and stderr
# apart (via GH_ERR_FILE), same as _ci-fallback.sh's `gh run list` read
# already does. `gh` exiting 0 but printing something to stderr (an update
# notice, a deprecation warning) used to land in the same variable the JSON
# came from (`2>&1`); jq then failed on the combined text with ITS OWN exit
# code 5, which `set -e` turned into ci-wait.sh's exit 5 — read downstream
# (swarm-merge.sh Gate 2) as "no CI configured on this repo", merging an
# unverified commit. jq_field fails closed with exit 4 instead, on either a
# `gh` failure or output that isn't parseable JSON, and never lets a parse
# problem masquerade as the one genuine exit 5 case (zero workflows
# configured, below).
GH_ERR_FILE="$(mktemp)"
trap 'rm -f "$GH_ERR_FILE"' EXIT

# jq_field <jq-filter> <json> — echoes the extracted value; propagates jq's
# own exit status so a caller's `|| { ...; exit 4; }` can fail closed. Must
# NOT call `exit` itself: this runs inside a `$(...)` command substitution,
# so `exit` there would only end that subshell, not the script.
jq_field() {
    jq -r "$1" <<<"$2" 2>/dev/null
}

MERGE_JSON="$(gh pr view "$PR" "${REPO_ARGS[@]}" --json mergeable,mergeStateStatus,headRefOid 2>"$GH_ERR_FILE")" \
    || { echo "ci-wait: gh pr view $PR failed: $(cat "$GH_ERR_FILE")" >&2; exit 4; }

MERGEABLE="$(jq_field '.mergeable' "$MERGE_JSON")" \
    || { echo "ci-wait: gh pr view $PR returned unparseable output: $MERGE_JSON" >&2; exit 4; }
MERGE_STATE="$(jq_field '.mergeStateStatus' "$MERGE_JSON")" \
    || { echo "ci-wait: gh pr view $PR returned unparseable output: $MERGE_JSON" >&2; exit 4; }

# GitHub computes mergeability asynchronously — a fresh push can read back
# UNKNOWN for a few seconds. One short retry before trusting it.
#
# issue #629: headRefOid must be re-read from this SAME retried response,
# never left over from the pre-retry one. A `mergeable` of UNKNOWN is GitHub
# still catching up to a just-landed push — the exact moment headRefOid is
# also most likely to still be reporting the PREVIOUS commit. Capturing SHA
# before this retry let it freeze on that stale, already-green commit for
# the rest of the run: every later ci_fallback_run_state "$SHA" call (the
# cross-check on a green `gh pr checks` reading, and the fine-grained-PAT
# fallback) then graded the OLD commit's already-passed CI instead of the
# new push's, while `gh pr checks` itself (keyed by the PR, not a frozen
# SHA) kept tracking the real new head — so once gh pr checks had any green
# reading at all, the stale-SHA cross-check rubber-stamped it instantly, no
# matter how far the real commit's CI still had to go. corpusminder-spring
# PR #1280: Gate 2 passed while the new commit's Integration (Testcontainers)
# job was still in_progress.
if [ "$MERGEABLE" = "UNKNOWN" ]; then
    sleep 3
    MERGE_JSON="$(gh pr view "$PR" "${REPO_ARGS[@]}" --json mergeable,mergeStateStatus,headRefOid 2>"$GH_ERR_FILE")" \
        || { echo "ci-wait: gh pr view $PR failed: $(cat "$GH_ERR_FILE")" >&2; exit 4; }
    MERGEABLE="$(jq_field '.mergeable' "$MERGE_JSON")" \
        || { echo "ci-wait: gh pr view $PR returned unparseable output: $MERGE_JSON" >&2; exit 4; }
    MERGE_STATE="$(jq_field '.mergeStateStatus' "$MERGE_JSON")" \
        || { echo "ci-wait: gh pr view $PR returned unparseable output: $MERGE_JSON" >&2; exit 4; }
fi
SHA="$(jq_field '.headRefOid' "$MERGE_JSON")" \
    || { echo "ci-wait: gh pr view $PR returned unparseable output: $MERGE_JSON" >&2; exit 4; }
[ -n "$SHA" ] && [ "$SHA" != "null" ] \
    || { echo "ci-wait: gh pr view $PR returned no headRefOid (empty or null): $MERGE_JSON" >&2; exit 4; }

if [ "$MERGEABLE" = "CONFLICTING" ] || [ "$MERGE_STATE" = "DIRTY" ]; then
    echo "ci-wait: PR #$PR is $MERGEABLE/$MERGE_STATE against its base — no pull_request run will ever fire. Rebase onto the base branch and re-push, then re-run ci-wait.sh." >&2
    exit 3
fi

echo "ci-wait: PR #$PR mergeable ($MERGE_STATE), watching checks on ${SHA:0:12} (deadline ${TIMEOUT}s, poll ${POLL}s)"

START=$(date -u +%s)
DEADLINE=$(( START + TIMEOUT ))
WORKFLOW_COUNT=""   # lazily resolved at most once, only if "no checks" is ever seen
PR_CI_RELEVANT=""   # lazily resolved at most once (issue #639): "no" means
                     # every pull_request/push workflow's path filter
                     # excludes this PR's changed files; anything else
                     # means keep treating "no checks reported" as the
                     # ordinary post-push race
PR_CI_RELEVANT_DETAIL=""
PR_CI_RELEVANT_REASON=""   # issue #670: "path" | "base-branch" (when RELEVANT=no)
FALLBACK=0          # set once "gh pr checks" proves unreadable by this token
while true; do
    PASS_NOW=0
    PASS_MSG=""

    # issue #629 follow-up: headRefOid can change DURING the wait — a new
    # push superseding the commit this loop started watching. SHA was
    # previously captured once, before the loop, and reused by every
    # ci_fallback_run_state "$SHA" call for the rest of the run: a late push
    # would silently keep grading the OLD commit's CI (which could already
    # be green) instead of the new, unverified one. Re-read it every
    # iteration instead, and track the move explicitly rather than quietly
    # carrying on with whichever commit happened to be current at the top.
    # issue #643 follow-up: a single transient `gh pr view` failure mid-poll
    # (a rate-limit blip, a flaky network hiccup) must not end the whole
    # wait — retry once, after a short sleep, before refusing. Exit 4 only
    # if it fails twice in a row. Never fall back to the previous SHA on
    # failure — a failed read means "unknown", not "unchanged".
    set +e
    HEAD_JSON="$(gh pr view "$PR" "${REPO_ARGS[@]}" --json headRefOid 2>"$GH_ERR_FILE")"
    HEAD_RC=$?
    set -e
    if [ "$HEAD_RC" -ne 0 ]; then
        echo "ci-wait: gh pr view $PR failed (retrying once): $(cat "$GH_ERR_FILE")" >&2
        sleep 3
        set +e
        HEAD_JSON="$(gh pr view "$PR" "${REPO_ARGS[@]}" --json headRefOid 2>"$GH_ERR_FILE")"
        HEAD_RC=$?
        set -e
        [ "$HEAD_RC" -eq 0 ] \
            || { echo "ci-wait: gh pr view $PR failed twice in a row: $(cat "$GH_ERR_FILE")" >&2; exit 4; }
    fi
    NEW_SHA="$(jq_field '.headRefOid' "$HEAD_JSON")" \
        || { echo "ci-wait: gh pr view $PR returned unparseable output: $HEAD_JSON" >&2; exit 4; }
    [ -n "$NEW_SHA" ] && [ "$NEW_SHA" != "null" ] \
        || { echo "ci-wait: gh pr view $PR returned no headRefOid (empty or null): $HEAD_JSON" >&2; exit 4; }
    if [ "$NEW_SHA" != "$SHA" ]; then
        echo "ci-wait: PR #$PR's head moved from ${SHA:0:12} to ${NEW_SHA:0:12} while waiting — now watching the new commit; the old one's CI result no longer counts." >&2
        SHA="$NEW_SHA"
    fi

    if [ "$FALLBACK" != "1" ]; then
        set +e
        ci_pr_checks "$PR" "${REPO_ARGS[@]}"   # drops the swarm/worker liveness status (#536)
        set -e

        if ci_fallback_is_token_error "$CHECKS_OUT"; then
            FALLBACK=1
            echo "ci-wait: gh pr checks is not readable by this token (fine-grained PATs have no Checks permission) — falling back to polling gh run list --commit ${SHA:0:12} for PR #$PR." >&2
        fi
    fi

    if [ "$FALLBACK" = "1" ]; then
        # --limit 100: gh run list defaults to 20, which on a commit with
        # many re-runs could drop a workflow's newest run before
        # ci_fallback_run_state's own dedup ever sees it. The dedup-by-
        # workflow, stdout/stderr-separation and conclusion-mapping logic
        # all live in _ci-fallback.sh now (shared with pr-ready.sh, #560),
        # not duplicated here.
        if ! ci_fallback_run_state "$SHA" "${REPO_ARGS[@]}"; then
            echo "ci-wait: $CI_FALLBACK_DETAIL" >&2
            exit 4
        fi
        case "$CI_FALLBACK_STATE" in
            pass) PASS_NOW=1; PASS_MSG="PR #$PR checks green (via Actions-runs fallback)." ;;
            fail)
                echo "ci-wait: PR #$PR has failing checks (via Actions-runs fallback):" >&2
                echo "$CI_FALLBACK_DETAIL" >&2
                exit 1 ;;
            pending) : ;; # fall through to deadline/sleep below
        esac
    else
        case "$CHECKS_RC" in
            0)
                # issue #793: exit 0 is also what gh returns for a CANCELLED-only
                # run, with a `fail` row in the output. Fail closed on any such row.
                if ci_checks_output_has_bad_row "$CHECKS_OUT"; then
                    echo "ci-wait: PR #$PR: gh pr checks exited 0 but shows a fail/cancel row — not green (a cancelled or timed-out run: re-run it with 'gh run rerun <run-id>'):" >&2
                    echo "$CHECKS_OUT" >&2
                    exit 1
                fi
                # issue #596: don't trust "every check gh pr checks currently
                # knows about is green" as "this commit's CI is really done" —
                # cross-check against the run-level signal (ci_fallback_run_state,
                # the same helper used on the fallback path below), which GitHub
                # only reports non-pending once every job in the run's DAG has
                # reached a terminal state, however late a conditional one
                # registers.
                if ci_fallback_run_state "$SHA" "${REPO_ARGS[@]}"; then
                    # issue #946: a repo with NO Actions workflows can never
                    # produce a run, so a "pending" run-level reading (an
                    # empty run list, or a phantom queued run from a GitHub
                    # App's check suite such as `claude`, oconeco-site #246)
                    # is not a late job still registering — it will stay
                    # pending forever. The green checks then come from
                    # external apps (e.g. Cloudflare Pages), which is all the
                    # CI this repo has. Only "pending" is overridden; a
                    # run-level "fail" still fails.
                    if [ "$CI_FALLBACK_STATE" = "pending" ]; then
                        if [ -z "$WORKFLOW_COUNT" ]; then
                            WORKFLOW_COUNT="$(gh api "$API_REPO_PATH/actions/workflows" --jq '.total_count' 2>/dev/null || true)"
                            [ -n "$WORKFLOW_COUNT" ] || WORKFLOW_COUNT="unknown"
                        fi
                        if [ "$WORKFLOW_COUNT" = "0" ]; then
                            # The count is read from the DEFAULT branch. A PR
                            # that adds the repo's first workflow (or touches
                            # any under .github/workflows/) will start its own
                            # Actions run, so "pending" is real there. Fail
                            # closed: an unreadable file list stays pending.
                            if PR_WF_FILES="$(gh api --paginate "$API_REPO_PATH/pulls/$PR/files" --jq '.[] | .filename, (.previous_filename // empty)' 2>/dev/null)"; then
                                if grep -q '^\.github/workflows/' <<<"$PR_WF_FILES"; then
                                    echo "ci-wait: PR #$PR: 0 workflows on the default branch, but this PR touches .github/workflows/ — its own run may still be registering; staying pending." >&2
                                else
                                    echo "ci-wait: PR #$PR: run-level cross-check is pending, but the repo has 0 Actions workflows, so no run can ever complete — trusting the green gh pr checks (external-app checks only)." >&2
                                    CI_FALLBACK_STATE="pass"
                                fi
                            else
                                echo "ci-wait: PR #$PR: could not read the PR's file list; staying pending (fail closed)." >&2
                            fi
                        fi
                    fi
                    case "$CI_FALLBACK_STATE" in
                        pass)
                            PASS_NOW=1; PASS_MSG="PR #$PR checks green."
                            # issue #617: a draft PR (e.g. a coordinator hold) may have
                            # lanes skipped by the project's draft guard; green here
                            # does not mean those lanes ever ran.
                            if grep -qP '\tskipping\t' <<<"$CHECKS_OUT"; then
                                if [ "$(gh pr view "$PR" "${REPO_ARGS[@]}" --json isDraft --jq .isDraft 2>/dev/null)" = "true" ]; then
                                    echo "ci-wait: WARNING: PR #$PR is a draft and some checks were skipping — a skipped check is not a pass. Re-ready the PR (and re-run ci-wait) or use the project's opt-in label for that lane before treating CI as green." >&2
                                else
                                    # issue #825: the PR was a draft when the runs we see
                                    # were created (draft guard skipped a lane), then marked
                                    # ready. The ready_for_review run may not be registered
                                    # yet, so this green is the OLD run's. Newest run older
                                    # than the latest ready event => keep waiting.
                                    READY_AT="$(gh api "$API_REPO_PATH/issues/$PR/events" --paginate \
                                        --jq '[.[] | select(.event == "ready_for_review") | .created_at] | max // empty' 2>/dev/null | sort | tail -1 || true)"
                                    NEWEST_RUN="$(jq -r '[.[].createdAt // empty] | max // empty' <<<"$CI_FALLBACK_DETAIL" 2>/dev/null || true)"
                                    READY_GRACE="${CI_WAIT_READY_GRACE_SECONDS:-300}"
                                    READY_EPOCH="$(date -u -d "$READY_AT" +%s 2>/dev/null || echo 0)"
                                    # Grace window: a repo whose workflows do not subscribe to
                                    # ready_for_review never registers a post-ready run, so only
                                    # hold while the ready event is recent enough that one would
                                    # have appeared by now (self-review of #838).
                                    if [ -n "$READY_AT" ] && [[ "$NEWEST_RUN" < "$READY_AT" ]] && [ $(( $(date -u +%s) - READY_EPOCH )) -lt "$READY_GRACE" ]; then
                                        PASS_NOW=0; PASS_MSG=""
                                        echo "ci-wait: PR #$PR has skipping checks and was marked ready at $READY_AT, after its newest run (${NEWEST_RUN:-none}) — that run predates the draft→ready transition, so its skipped lanes never ran. Treating as pending until the ready_for_review run registers." >&2
                                    fi
                                    # issue #996: past the grace window (or no ready event
                                    # seen) with NOTHING but skipping rows on a non-draft PR:
                                    # no lane ever ran on this head, so this is not green.
                                    # Seen when a worker's token-driven `gh pr ready` fails
                                    # to start the ready_for_review workflow.
                                    # issue #1075: gh pr checks shows only the newest (all-skipped) run's
                                    # rows; if an earlier run on this head really passed, CI ran.
                                    if [ "$PASS_NOW" = "1" ] && [ "${CI_FALLBACK_MASKED_SUCCESS:-0}" != "1" ] && ! grep -qP '\tpass\t' <<<"$CHECKS_OUT"; then
                                        echo "ci-wait: PR #$PR is not a draft but every check on the head is skipping — no CI lane ran (the draft-time run is all that exists). Re-ready to trigger CI: gh pr ready $PR --undo && gh pr ready $PR" >&2
                                        echo "$CHECKS_OUT" >&2
                                        exit 1
                                    fi
                                fi
                            fi
                            ;;
                        pending)
                            echo "ci-wait: gh pr checks shows every currently-known check on PR #$PR green, but the workflow run itself is still in progress (a later job — e.g. one gated on an earlier job's output — hasn't registered its check yet). Treating as pending." >&2
                            ;;
                        fail)
                            echo "ci-wait: PR #$PR's workflow run concluded with a failure gh pr checks' per-check view hadn't caught up to (via Actions-runs cross-check):" >&2
                            echo "$CI_FALLBACK_DETAIL" >&2
                            exit 1
                            ;;
                    esac
                else
                    echo "ci-wait: gh pr checks shows PR #$PR green, but the run-level cross-check failed ($CI_FALLBACK_DETAIL) — not trusting a bare green reading without it. Treating as pending." >&2
                fi
                ;;
            1)
                if grep -qi "no checks reported" <<<"$CHECKS_OUT"; then
                    if [ -z "$WORKFLOW_COUNT" ]; then
                        WORKFLOW_COUNT="$(gh api "$API_REPO_PATH/actions/workflows" --jq '.total_count' 2>/dev/null || true)"
                        # A failed lookup must still count as "resolved" (just
                        # not "0") — otherwise a persistently-failing `gh api`
                        # call gets re-run on every single poll instead of once.
                        [ -n "$WORKFLOW_COUNT" ] || WORKFLOW_COUNT="unknown"
                    fi
                    if [ "$WORKFLOW_COUNT" = "0" ]; then
                        echo "ci-wait: PR #$PR has no CI checks configured on this repo at all (0 workflows) — nothing ran, so nothing failed." >&2
                        exit 5
                    fi
                    # issue #639: workflows exist, but may all `paths-ignore`
                    # (or fail to match a `paths` allowlist) this PR's
                    # changed files — e.g. a docs-only PR in a repo whose CI
                    # skips docs paths. No run will EVER register for this
                    # commit, so this isn't the post-push race below; treat
                    # it the same as "no CI configured" (exit 5), not an
                    # unbounded pending wait. Resolved at most once per run.
                    if [ -z "$PR_CI_RELEVANT" ]; then
                        ci_fallback_workflows_relevant_to_pr "$PR" "${REPO_ARGS[@]}"
                        PR_CI_RELEVANT="$CI_FALLBACK_RELEVANT"
                        PR_CI_RELEVANT_DETAIL="$CI_FALLBACK_RELEVANT_DETAIL"
                        PR_CI_RELEVANT_REASON="${CI_FALLBACK_RELEVANT_REASON:-}"
                    fi
                    if [ "$PR_CI_RELEVANT" = "no" ]; then
                        if [ "$PR_CI_RELEVANT_REASON" = "path+base-branch" ]; then
                            echo "ci-wait: no CI applies to PR #$PR (path filter and base branch both exclude it): $PR_CI_RELEVANT_DETAIL — no check will ever register." >&2
                        elif [ "$PR_CI_RELEVANT_REASON" = "base-branch" ]; then
                            # issue #670: stacked PR whose base branch every
                            # pull_request workflow's branches filter excludes.
                            echo "ci-wait: no CI applies to PR #$PR (base branch excluded): $PR_CI_RELEVANT_DETAIL — no check will ever register." >&2
                        else
                            echo "ci-wait: PR #$PR's changed files are excluded by every pull_request/push workflow's path filter ($PR_CI_RELEVANT_DETAIL) — no check will ever register." >&2
                        fi
                        exit 5
                    fi
                    # Workflows exist (or the workflow-count lookup itself
                    # failed, in which case failing closed means NOT assuming
                    # absence) — this is the run-not-registered-yet race, not a
                    # CI-less repo. Treat as pending, same as exit 8 below.
                    echo "ci-wait: PR #$PR shows no checks yet, but the repo has CI configured for these files — treating as pending, not absent." >&2
                else
                    echo "ci-wait: PR #$PR has failing checks:"; echo "$CHECKS_OUT" >&2; exit 1
                fi
                ;;
            8) : ;; # pending — fall through to deadline/sleep below
            *) echo "ci-wait: gh pr checks $PR exited $CHECKS_RC:"; echo "$CHECKS_OUT" >&2; exit 4 ;;
        esac
    fi

    if [ "$PASS_NOW" = "1" ]; then
        echo "ci-wait: $PASS_MSG"
        # issue #629 self-review follow-up: a caller that merges some time
        # after this exit has no record of exactly which commit was just
        # verified (CI can finish on commit A, then a NEW push supersede
        # it before the merge call runs). Print it in a stable,
        # machine-parseable form so swarm-merge.sh can pin the actual
        # `gh pr merge --match-head-commit` to THIS commit — if a newer
        # push lands in between, the merge is refused instead of silently
        # merging an unverified commit under the old one's green CI.
        echo "ci-wait: verified-head=$SHA"
        exit 0
    fi

    NOW=$(date -u +%s)
    [ "$NOW" -lt "$DEADLINE" ] || {
        # issue #629: name the actual elapsed seconds, not just the
        # configured timeout — a real timeout has these two numbers close;
        # a fast refusal misattributed to this exit code (see the exit-code
        # table above) won't, and this is the only evidence that survives
        # to tell the two apart after the fact.
        echo "ci-wait: timed out after $(( NOW - START ))s (configured deadline ${TIMEOUT}s) waiting on PR #$PR (still pending)." >&2
        exit 2
    }
    sleep "$POLL"
done
