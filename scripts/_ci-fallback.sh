#!/usr/bin/env bash
#
# _ci-fallback.sh — shared Actions-runs fallback for when `gh pr checks` is
# unreadable by a fine-grained personal access token ("Resource not
# accessible by personal access token" — fine-grained PATs get Actions:read
# but no Checks permission, so `gh pr checks` fails outright instead of
# returning a real/pending/failed result).
#
# ci-wait.sh (#513/#540, inside its poll loop) and pr-ready.sh (#560, a
# single pre-ready snapshot) both hit this exact gap and need the identical
# run-state mapping, so it lives here once instead of as two copies that
# would drift.
#
# Sourced, not executed: `. "$SCRIPT_DIR/_ci-fallback.sh"`. Depends on `gh`
# and `jq` being on PATH, same as every caller already requires.
#
# Functions:
#
#   ci_fallback_is_token_error <text>
#       True (exit 0) if <text> contains the exact token-permission-error
#       string `gh pr checks` emits for a fine-grained PAT. Callers grep
#       their own captured `gh pr checks` output/stderr against this before
#       deciding whether to fall back at all.
#
#   ci_fallback_run_state <sha> [gh-repo-args...]
#       Queries `gh run list --commit <sha> [gh-repo-args...]` and maps the
#       newest run per workflow name to a verdict:
#         - any completed run concluding failure/cancelled/timed_out/
#           action_required/startup_failure/stale -> fail
#         - every run completed with success/skipped/neutral -> pass
#         - anything still queued/in_progress, or no runs yet -> pending
#       Dedupes by workflow name (keeping only the newest `createdAt`)
#       before mapping, so a re-run or a concurrency-cancelled older run
#       doesn't falsely fail a PR whose current run is green (#513/#540
#       self-review finding). stdout/stderr are kept apart so `gh`'s own
#       stderr noise can never corrupt the JSON parse (same finding).
#
#       Sets two globals for the caller to read immediately after calling
#       (not `local` — that's the point):
#         CI_FALLBACK_STATE   "pass" | "fail" | "pending" | "error"
#         CI_FALLBACK_MASKED_SUCCESS  1 when some workflow's newest real run
#                              succeeded but a LATER all-skipped run on the
#                              same head was ignored (#1075) AND no workflow
#                              is skipped-only (that one keeps the #996 guard), else 0
#         CI_FALLBACK_REAL_FAILURE  1 when state is "fail" because a newest
#                              run concluded failure/startup_failure (a bug to
#                              fix); 0 when "fail" is only cancelled, timed_out,
#                              action_required or stale (needs a re-run) (#1330)
#         CI_FALLBACK_DETAIL  raw runs JSON for pass/fail/pending, or the
#                              gh/jq error text for error
#
#       Returns 0 when a real verdict was reached (pass/fail/pending) — the
#       token-permission gap was successfully routed around. Returns 1 when
#       the fallback itself couldn't decide either (`gh run list` failed,
#       or returned unparseable output) — CI_FALLBACK_STATE is "error" in
#       that case. A caller MUST treat that 1 as "can't read CI status",
#       never silently as "failing CI": the whole reason this function
#       exists is to stop a permission gap from being misread as red CI
#       (issue #560).
#
#   ci_fallback_workflows_relevant_to_pr <pr> [gh-repo-args...]
#       issue #639: a repo can have `pull_request`-triggered workflows that
#       are configured but will NEVER run for a given PR — a `paths-ignore`
#       (or a `paths` allowlist none of the changed files match) means
#       GitHub creates no run at all, so "no checks reported" is a
#       permanent fact about this commit, not the ordinary post-push race
#       the "no checks reported" handling elsewhere in this file already
#       accounts for (a workflow count of 0 means nothing is configured at
#       all; this function instead asks "is anything configured that would
#       apply to THESE files"). Fetches the PR's changed files and every
#       active workflow's raw YAML, and farms the per-workflow trigger
#       decision out to `_workflow-path-filter.py` (a tiny stdlib-only
#       line scanner — no PyYAML dependency) since that parsing isn't
#       reliable in bash/jq. Only called once a caller has already
#       confirmed the repo has at least one workflow at all AND `gh pr
#       checks` reported "no checks reported" — this is not a substitute
#       for that cheaper check, only a refinement of it.
#
#       issue #644 round-3 self-review: before any of that YAML-fetch-and-
#       parse, if the PR's own changed files include anything under
#       .github/workflows/, this short-circuits straight to "yes" without
#       reading a single workflow file. GitHub evaluates a `pull_request`
#       event's workflow YAML from the PR's merge commit, not the base
#       branch, so a PR that removes a paths-ignore entry (or adds a new
#       workflow) gets a real run the base-branch YAML — which is all this
#       function can read — says will never happen. That's the fail-open
#       direction this whole function exists to avoid, so a workflow-file
#       edit is never read as path-filtered, full stop.
#
#       Sets two globals:
#         CI_FALLBACK_RELEVANT         "yes" | "no" | "unknown"
#         CI_FALLBACK_RELEVANT_DETAIL  one-line explanation
#         CI_FALLBACK_RELEVANT_REASON  when RELEVANT=no: "path" (path filter)
#                                      or "path+base-branch" (both kinds of
#                                      exclusion across workflows)
#                                      or "base-branch" (issue #670: the
#                                      PR's base branch is excluded by every
#                                      pull_request `branches` filter); else ""
#
#       "no" means at least one active workflow's pull_request/push trigger
#       is CONFIDENTLY path-filtered-excluded for every one of the PR's
#       changed files, and no workflow came back "triggers" or "unknown" —
#       positive evidence that a real exclusion decision was made, not
#       merely the absence of a relevant trigger. "yes" means at least one
#       workflow would run, OR nothing could be determined confidently
#       (fails toward "yes": the safe direction is to keep treating this as
#       a real, awaitable CI gap, same posture as every other ambiguous
#       case in this file). "unknown" is set alongside "yes" so a caller
#       that wants to say WHY can still tell the two "yes" paths apart;
#       callers that don't care just check for "no".
#
#       issue #644 final round: every workflow file is fetched at the PR's
#       OWN base branch (`?ref=<baseRefName>`, via `gh api -X GET -f
#       ref=...`, which also takes care of percent-encoding a ref that
#       contains slashes). `-X GET` is mandatory: `gh api` silently
#       switches its default method to POST whenever a `-f`/`-F` parameter
#       is given, which 404s this read-only content fetch every time on
#       live GitHub (issue #644 follow-up) — fails toward "yes" per the
#       posture below, but defeats the whole point of this fetch. Never the
#       repo's default branch, either. Before the base-ref fix below, a PR
#       opened against a non-default base branch with different
#       `paths-ignore` filters than the default branch got evaluated
#       against the WRONG filters — "excluded" could come out of reading
#       the default branch's copy even though the PR's actual base branch
#       would run CI for real. ci-wait.sh turns a wrongly-"excluded"
#       verdict into an early non-polling exit, so this was a real
#       fail-closed-when-it-should-wait bug, not just a cosmetic one. If
#       the base-ref lookup itself fails, this folds into the same
#       fail-toward-"yes" posture as every other error path in this
#       function — it never reports "excluded" off of an unreadable base
#       branch.
#
#       issue #644 third follow-up: a workflow whose only triggers are
#       things like `schedule`/`workflow_dispatch` returns "no-trigger"
#       from the per-workflow filter script, not "excluded" — and
#       "no-trigger" must NEVER be folded into the same bucket as
#       "excluded". An all-"no-trigger" result means nothing confirms a
#       path-filter exclusion actually happened, only that this function
#       found nothing relevant to check; that is not evidence CI will
#       never register, so it also falls to "yes". A workflow whose only
#       PR-type/push trigger is itself unfiltered (`on: push` with no
#       `paths`/`paths-ignore` at all) is "triggers", never "no-trigger" —
#       GitHub still creates a real run on the PR's head commit for it.
#
#       issue #644 round-4 (coordinator review on this same PR): a `push`
#       trigger's `paths`/`paths-ignore` are evaluated by GitHub against
#       THAT PUSH'S OWN diff, never against `pulls/<pr>/files` — a docs-only
#       PR branch that later merges master in carries source files on its
#       next push, so a push-triggered run can attach to the PR head even
#       though this function's only view of "the changed files" (the PR's
#       own diff) is docs-only. Reading a push trigger's path filter at all
#       was therefore unsound in the fail-OPEN direction opposite the one
#       this function exists to prevent: it could read "excluded" for a
#       push trigger that GitHub will actually fire a real run for. Fixed by
#       never evaluating a push trigger's path filter, in either direction
#       — `_workflow-path-filter.py` now evaluates only its branch filter
#       (`branches`/`branches-ignore`, against the PR's own head branch
#       name, fetched below alongside the base branch) and reports
#       "no-trigger" when the branch filter rules out this head branch
#       (legitimate: no push run can ever attach to it), never "excluded".
#       `pull_request`/`pull_request_target` path filtering is unaffected.
#
#       Always returns 0 (never fails the caller's `set -e`) — every
#       failure mode (an unreadable PR, an unreadable workflow list, an
#       unreadable workflow file, a parse the Python helper couldn't
#       confidently make) is folded into CI_FALLBACK_RELEVANT=yes/unknown,
#       not a nonzero return, so callers never need their own try/catch
#       around this call.
_CI_FALLBACK_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ci_fallback_workflows_relevant_to_pr() {
    local pr="$1"; shift
    local repo_args=("$@")
    local repo_path="repos/{owner}/{repo}"
    local i
    for ((i = 0; i < ${#repo_args[@]}; i++)); do
        # `gh` itself treats --repo and -R as the exact same flag; a caller
        # passing repo_args straight through from its own -R should get the
        # same repo_path this function already builds from --repo.
        if [ "${repo_args[$i]}" = "--repo" ] || [ "${repo_args[$i]}" = "-R" ]; then
            repo_path="repos/${repo_args[$((i + 1))]}"
        fi
    done

    # `gh pr view --json files` truncates at 100 files (cli/cli#5366) — a
    # large PR past that cap would silently drop files from the relevance
    # check, so this goes through the REST files endpoint with --paginate
    # instead, which follows every Link header.
    #
    # issue #644 round-5 (coordinator review): a renamed file's OLD path
    # (`.previous_filename`) must be in this set too, not just its new
    # `.filename` — a PR that moves `src/Foo.kt` to `docs/Foo.kt` is a real
    # source change, but with only the new path collected it reads as
    # docs-only and a paths-ignore filter on docs/ can wrongly return
    # "excluded". Adding the old path only ever ADDS an entry to the
    # changed-file set this function checks, which can only push a
    # per-workflow verdict from "excluded" toward "triggers" — the safe
    # direction — never the other way.
    local files_list files_rc
    set +e
    files_list="$(gh api --paginate "$repo_path/pulls/$pr/files" --jq '.[] | .filename, (.previous_filename // empty)' 2>&1)"
    files_rc=$?
    set -e
    if [ "$files_rc" -ne 0 ] || [ -z "$files_list" ]; then
        CI_FALLBACK_RELEVANT="yes"
        CI_FALLBACK_RELEVANT_DETAIL="couldn't read PR #$pr's changed file list"
        return 0
    fi

    # issue #644 round-3 self-review: for `pull_request` events GitHub runs
    # the workflow YAML from the PR's MERGE COMMIT, not the base branch —
    # so a PR that itself edits a workflow (removes a paths-ignore entry,
    # adds a new workflow) can get a real run the base-branch YAML this
    # function fetches below says will never happen. Parsing the head-ref
    # YAML instead would just move the trust problem (a PR could edit the
    # workflow to claim a filter it won't actually run under), so this
    # takes the cheap, safe-direction fix instead: any changed file under
    # .github/workflows/ makes CI relevance unconditional, no YAML read or
    # parse at all. This can never be reached via the "excluded" return
    # path below with a workflow-editing PR, closing the fail-open.
    if grep -q '^\.github/workflows/' <<<"$files_list"; then
        CI_FALLBACK_RELEVANT="yes"
        CI_FALLBACK_RELEVANT_DETAIL="PR #$pr changes a workflow file itself (.github/workflows/) — GitHub runs the merge-commit version of that workflow, not the base branch's, so path-filter exclusions can't be trusted"
        return 0
    fi

    local wf_json wf_rc
    set +e
    wf_json="$(gh api "$repo_path/actions/workflows" --jq '[.workflows[] | select(.state == "active") | .path]' 2>&1)"
    wf_rc=$?
    set -e
    if [ "$wf_rc" -ne 0 ] || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$wf_json"; then
        CI_FALLBACK_RELEVANT="yes"
        CI_FALLBACK_RELEVANT_DETAIL="couldn't list this repo's active workflows"
        return 0
    fi
    if ! jq -e 'length > 0' >/dev/null 2>&1 <<<"$wf_json"; then
        # A caller only reaches this function after confirming the repo's
        # workflow count is nonzero, so an empty active-workflow list here
        # is itself a surprise (a race between the two separate `gh api`
        # calls, a state filter mismatch, ...) — fail toward "yes" rather
        # than silently concluding "nothing is configured, so nothing can
        # be relevant."
        CI_FALLBACK_RELEVANT="yes"
        CI_FALLBACK_RELEVANT_DETAIL="this repo's active-workflow list came back empty, inconsistent with its own nonzero workflow count"
        return 0
    fi

    # issue #644 final round: the PR's own base branch, not the repo
    # default — a workflow's path filters can differ by target branch, and
    # reading the wrong branch's copy can produce a false "excluded".
    # issue #644 round-4: also the PR's own head branch, needed below to
    # evaluate a push trigger's branches/branches-ignore filter (never its
    # path filter — see the round-4 comment above). One call, one --jq
    # expression, so there's no second round trip for it.
    # issue #644 follow-up: stderr kept apart from the refs themselves (a
    # separate temp file, same isolation #643 applied to ci-wait.sh's gh pr
    # view reads) — an exit-0 call that still writes to stderr (an update
    # notice, a deprecation warning) must never land inside a ref name this
    # gets percent-encoded and fetched with below.
    local pr_refs pr_refs_rc pr_refs_err base_ref head_ref
    pr_refs_err="$(mktemp)"
    set +e
    pr_refs="$(gh api "$repo_path/pulls/$pr" --jq '[.base.ref, .head.ref] | @tsv' 2>"$pr_refs_err")"
    pr_refs_rc=$?
    set -e
    if [ "$pr_refs_rc" -ne 0 ] || [ -z "$pr_refs" ]; then
        CI_FALLBACK_RELEVANT="yes"
        CI_FALLBACK_RELEVANT_DETAIL="couldn't read PR #$pr's base/head branch: $(cat "$pr_refs_err")$pr_refs"
        rm -f "$pr_refs_err"
        return 0
    fi
    rm -f "$pr_refs_err"
    base_ref="$(cut -f1 <<<"$pr_refs")"
    head_ref="$(cut -f2 <<<"$pr_refs")"
    if [ -z "$base_ref" ] || [ "$base_ref" = "null" ] || [ -z "$head_ref" ] || [ "$head_ref" = "null" ]; then
        CI_FALLBACK_RELEVANT="yes"
        CI_FALLBACK_RELEVANT_DETAIL="PR #$pr's base/head branch came back empty or null"
        return 0
    fi

    local tmp_files tmp_wf
    tmp_files="$(mktemp)"
    tmp_wf="$(mktemp)"
    printf '%s\n' "$files_list" > "$tmp_files"

    local path content content_rc verdict saw_excluded saw_path_excluded saw_base_excluded
    saw_excluded=0
    saw_path_excluded=0
    saw_base_excluded=0
    CI_FALLBACK_RELEVANT_REASON=""
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        set +e
        # -f ref=... (not a hand-built query string) so `gh` percent-encodes
        # a base ref containing slashes itself. -X GET is mandatory: `gh
        # api` defaults to POST whenever ANY -f/-F is present, and this is a
        # read-only content fetch (issue #644 follow-up).
        content="$(gh api -H "Accept: application/vnd.github.raw" -X GET "$repo_path/contents/$path" -f ref="$base_ref" 2>&1)"
        content_rc=$?
        set -e
        if [ "$content_rc" -ne 0 ]; then
            CI_FALLBACK_RELEVANT="yes"
            CI_FALLBACK_RELEVANT_DETAIL="couldn't read workflow file $path"
            rm -f "$tmp_files" "$tmp_wf"
            return 0
        fi
        printf '%s' "$content" > "$tmp_wf"
        verdict="$(python3 "$_CI_FALLBACK_SCRIPT_DIR/_workflow-path-filter.py" "$tmp_wf" "$tmp_files" "$head_ref" "$base_ref" 2>/dev/null || echo unknown)"
        case "$verdict" in
            triggers)
                CI_FALLBACK_RELEVANT="yes"
                CI_FALLBACK_RELEVANT_DETAIL="$path has a pull_request/push trigger matching at least one changed file"
                rm -f "$tmp_files" "$tmp_wf"
                return 0
                ;;
            unknown)
                CI_FALLBACK_RELEVANT="yes"
                CI_FALLBACK_RELEVANT_DETAIL="couldn't confidently parse $path's trigger (or it has a workflow_run trigger, which this scanner never clears)"
                rm -f "$tmp_files" "$tmp_wf"
                return 0
                ;;
            excluded)
                # Positive evidence: this workflow DOES have a
                # pull_request/push trigger, and its path filter
                # confidently excludes every changed file. Keep checking
                # the remaining workflows before concluding "no".
                saw_excluded=1
                saw_path_excluded=1
                ;;
            excluded-base)
                # issue #670: excluded only because the workflow's
                # pull_request branches/branches-ignore filter rules out
                # this PR's base branch (a stacked PR). Same "positive
                # evidence of a permanent exclusion" as "excluded", but
                # tracked separately so the message can name the fix.
                saw_excluded=1
                saw_base_excluded=1
                ;;
            no-trigger)
                # issue #644 third follow-up: this workflow has no
                # pull_request/pull_request_target/push/workflow_run
                # trigger at all (e.g. schedule/workflow_dispatch-only) —
                # that is NOT the same as a confident path-filter
                # exclusion, and must never be folded into "excluded".
                # Keep checking; it contributes no evidence either way.
                : ;;
        esac
    done < <(jq -r '.[]' <<<"$wf_json")
    rm -f "$tmp_files" "$tmp_wf"

    if [ "$saw_excluded" -eq 1 ]; then
        CI_FALLBACK_RELEVANT="no"
        if [ "$saw_path_excluded" -eq 1 ] && [ "$saw_base_excluded" -eq 1 ]; then
            CI_FALLBACK_RELEVANT_REASON="path+base-branch"
            CI_FALLBACK_RELEVANT_DETAIL="some pull_request/push workflows' path filters exclude all of PR #$pr's changed files, and the rest' branches filters exclude its base branch '$base_ref' (a stacked PR?)"
        elif [ "$saw_path_excluded" -eq 1 ]; then
            CI_FALLBACK_RELEVANT_REASON="path"
            CI_FALLBACK_RELEVANT_DETAIL="every pull_request/push-triggered workflow's path filter excludes all of PR #$pr's changed files"
        else
            CI_FALLBACK_RELEVANT_REASON="base-branch"
            CI_FALLBACK_RELEVANT_DETAIL="PR #$pr targets base branch '$base_ref', which every pull_request workflow's branches filter excludes (a stacked PR?) — retarget it to the default branch once its parent merges, or run 'gh workflow run' on its head branch"
        fi
    else
        # No workflow was even confidently "excluded" — every one was
        # "no-trigger" (nothing checked applies to this PR at all). That's
        # the absence of evidence, not evidence of absence: fail toward
        # "yes" rather than concluding no CI will ever register.
        CI_FALLBACK_RELEVANT="yes"
        CI_FALLBACK_RELEVANT_DETAIL="no active workflow has a confidently path-filtered pull_request/push trigger for PR #$pr — can't confirm no CI will ever register"
    fi
    return 0
}

ci_fallback_is_token_error() {
    grep -qi "resource not accessible by personal access token" <<<"$1"
}

ci_fallback_run_state() {
    local sha="$1"; shift
    local repo_args=("$@")
    local runs_json runs_rc err_file
    err_file="$(mktemp)"
    set +e
    runs_json="$(gh run list --commit "$sha" "${repo_args[@]}" --json status,conclusion,workflowName,createdAt --limit 100 2>"$err_file")"
    runs_rc=$?
    set -e
    if [ "$runs_rc" -ne 0 ] || ! jq -e . >/dev/null 2>&1 <<<"$runs_json"; then
        CI_FALLBACK_STATE="error"
        CI_FALLBACK_DETAIL="gh run list --commit $sha failed or returned unparseable output: $(cat "$err_file")$runs_json"
        rm -f "$err_file"
        return 1
    fi
    rm -f "$err_file"

    CI_FALLBACK_DETAIL="$runs_json"
    # issue #629: plain max_by(.createdAt) breaks a tie (two runs of the same
    # workflow created in the same second-resolution timestamp — e.g. a
    # concurrency-cancelled run and the one that superseded it, landing in
    # the same second) by keeping whichever element is LAST in gh's own
    # response order, which is not guaranteed to be the one that's actually
    # still running. Sort by createdAt first, then — only to break an exact
    # tie — put a non-"completed" run after a "completed" one, so `last`
    # always prefers "still active" over "finished" when recency alone can't
    # tell them apart; a real (non-tied) createdAt difference still decides
    # it on its own, same as before.
    # issue #1075: a later run that skipped every job (fired by a
    # ready_for_review/label event whose jobs the lane rules skip) carries no
    # verdict and must not mask an earlier real run on the same head. Per
    # workflow, drop completed-skipped runs before taking the newest — unless
    # nothing else exists. A newer pending run is not skipped, so it still wins
    # over an older pass.
    # Per workflow: a workflow whose runs are ALL completed-skipped is counted
    # as "pass" by the state below on skipped runs alone, with no verdict. Such a
    # workflow must keep the #996 "no lane ran" guard armed, so another
    # workflow's masked success never lifts it (review of PR #1094).
    CI_FALLBACK_MASKED_SUCCESS="$(jq -r '
        (group_by(.workflowName) | map(sort_by(.createdAt))) as $wfs |
        ([$wfs[] |
            (map(select(.status != "completed" or .conclusion != "skipped")) | last) as $real |
            select($real != null and $real.conclusion == "success" and
                any(.[]; .status == "completed" and .conclusion == "skipped" and .createdAt > $real.createdAt))
        ] | length > 0) and
        ([$wfs[] | select(all(.[]; .status == "completed" and .conclusion == "skipped"))] | length == 0)' <<<"$runs_json" 2>/dev/null || echo false)"
    [ "$CI_FALLBACK_MASKED_SUCCESS" = "true" ] && CI_FALLBACK_MASKED_SUCCESS=1 || CI_FALLBACK_MASKED_SUCCESS=0
    CI_FALLBACK_REAL_FAILURE="$(jq -r '
        (group_by(.workflowName) | map(
            sort_by([.createdAt, (if .status == "completed" then 0 else 1 end)]) as $all |
            ($all | map(select(.status != "completed" or .conclusion != "skipped"))) as $real |
            (if ($real | length) > 0 then $real else $all end) | last)) as $latest |
        if ($latest | map(select(.status == "completed" and (.conclusion == "failure" or .conclusion == "startup_failure"))) | length) > 0 then 1 else 0 end' <<<"$runs_json" 2>/dev/null)" || CI_FALLBACK_REAL_FAILURE=0
    CI_FALLBACK_STATE="$(jq -r '
        (group_by(.workflowName) | map(
            sort_by([.createdAt, (if .status == "completed" then 0 else 1 end)]) as $all |
            ($all | map(select(.status != "completed" or .conclusion != "skipped"))) as $real |
            (if ($real | length) > 0 then $real else $all end) | last)) as $latest |
        ($latest | map(select(.status == "completed"))) as $done |
        if ($done | map(select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out" or .conclusion == "action_required" or .conclusion == "startup_failure" or .conclusion == "stale")) | length) > 0 then "fail"
        elif (($latest | length) > 0) and (($done | length) == ($latest | length)) and (($done | map(select(.conclusion == "success" or .conclusion == "skipped" or .conclusion == "neutral")) | length) == ($done | length)) then "pass"
        else "pending"
        end' <<<"$runs_json" 2>/dev/null)" || {
        # Valid JSON that isn't an array (e.g. `{}`) passes the parse check
        # above but fails group_by here; without this, the function returned
        # 0 with an empty state and ci-wait.sh polled until its timeout.
        CI_FALLBACK_STATE="error"
        CI_FALLBACK_DETAIL="gh run list --commit $sha returned JSON that isn't a list of runs: $runs_json"
        return 1
    }
    return 0
}

# issue #793: `gh pr checks` exits 0 when the only check concluded CANCELLED
# (GitHub cancels a run after 24h queued, e.g. an offline self-hosted runner)
# yet still prints a `fail` row. Exit 0 is therefore a candidate, not a
# verdict. Non-TTY rows are tab-separated: name<TAB>state<TAB>elapsed<TAB>url.
#
#   ci_checks_output_has_bad_row <gh-pr-checks-output>
#       True (exit 0) if any row's state column is fail or cancel.
ci_checks_output_has_bad_row() {
    grep -Eq $'\t(fail|cancel)\t' <<<"$1"
}

#   ci_checks_output_all_skipping <gh-pr-checks-output>
#       issue #1315: True (exit 0) only when the output has at least one row
#       and EVERY row's state column is `skipping`. gh exits 0 for that, but no
#       test ran on the commit (e.g. a draft guard skipped every lane), so it
#       is "not tested yet", never green. A mix of pass and skipping is false.
ci_checks_output_all_skipping() {
    local out="$1"
    [ -n "$out" ] || return 1
    ! grep -qvP '^[^\t]*\tskipping\t' <<<"$out"
}

#   ci_rollup_cancelled_only <pr> [gh-repo-args...]
#       True (exit 0) only when the PR's statusCheckRollup holds at least one
#       CANCELLED/TIMED_OUT/STARTUP_FAILURE entry and no genuine failure
#       (FAILURE/ERROR/ACTION_REQUIRED/STALE). A re-run fixes that case, a fix
#       push does not. Unreadable rollup -> false (callers treat as failing).
ci_rollup_cancelled_only() {
    local pr="$1"; shift
    local json
    json="$(gh pr view "$pr" "$@" --json statusCheckRollup 2>/dev/null)" || return 1
    jq -e "$CI_ROLLUP_DROP_LIVENESS_JQ"'[(.statusCheckRollup // [] | ci_real)[] | (.conclusion // .state // "")] as $c
        | ($c | any(test("^(CANCELLED|TIMED_OUT|STARTUP_FAILURE)$")))
          and ($c | any(test("^(FAILURE|ERROR|ACTION_REQUIRED|STALE)$")) | not)' \
        <<<"$json" >/dev/null 2>&1
}

# ─── issue #536/#919: the swarm/worker liveness status is not CI ─────────────
# coordinator-watch.sh posts a `swarm/worker` commit status on every worker
# PR's head (busy/idle/held = pending, dead = failure). It reports whether a
# worker is alive, never whether the code passes, so every reader of CI state
# must drop it: a pending or failed liveness status must never read as CI
# pending or red. This is the one place that knows the context name; each
# reader (pr-ready.sh, ci-wait.sh and so swarm-merge.sh's CI gate, ready-sweep.sh,
# coordinator-watch.sh's pr_ci_state) goes through one of the three forms below.
CI_LIVENESS_CONTEXT="swarm/worker"

# jq defs for statusCheckRollup readers (entries are CheckRun .name or
# StatusContext .context): `$CI_ROLLUP_DROP_LIVENESS_JQ ... | ci_real`.
CI_ROLLUP_DROP_LIVENESS_JQ='def ci_real: map(select((.context // .name // "") != "swarm/worker"));'

# jq filter over a `gh pr checks --json name,...` array.
CI_CHECKS_DROP_LIVENESS_JQ='map(select((.name // "") != "swarm/worker"))'

#   ci_pr_checks <pr> [gh-repo-args...]
#       Drop-in for `CHECKS_OUT="$(gh pr checks ...)"; CHECKS_RC=$?`. Sets
#       CHECKS_OUT / CHECKS_RC the way gh would have for the same checks
#       minus the liveness context: tab-separated rows
#       name<TAB>bucket<TAB><TAB>link, rc 1 if any row is `fail`, else 8 if
#       any is `pending`, else 0 (a `cancel` row stays rc 0 so the #793
#       bad-row check still sees it). A payload that was only the liveness
#       context reads as "no checks reported" (rc 1), the CI-less case. Only gh's
#       stdout is parsed (stderr warnings are kept apart). Output that is not a
#       JSON array (a gh error, the token-permission message, "no checks
#       reported") passes through with gh's own non-zero exit code; if gh exited 0
#       with a non-array, or rejected --json ("unknown flag", an old gh), rc is 2
#       (unreadable, never green and never a CI failure).
ci_pr_checks() {
    local pr="$1"; shift
    local raw rc=0 kept errf err
    # stdout only: a gh warning on stderr next to the JSON must not corrupt it.
    errf="$(mktemp)"
    raw="$(gh pr checks "$pr" "$@" --json name,bucket,link,startedAt,workflow 2>"$errf")" || rc=$?
    err="$(cat "$errf" 2>/dev/null)"; rm -f "$errf"
    CHECKS_OUT="$raw"; CHECKS_RC=$rc
    if ! jq -e 'type == "array"' <<<"$raw" >/dev/null 2>&1; then
        # Not a JSON array: a gh error, token-permission message or "no checks
        # reported". Keep gh's own non-zero rc; never let it read green. An old gh
        # that rejects --json ("unknown flag") is unreadable, not red.
        [ -n "$raw" ] || CHECKS_OUT="$err"
        if [ "$rc" -eq 0 ]; then
            CHECKS_RC=2
            CHECKS_OUT="unreadable gh pr checks output: ${raw:-$err}"
        elif grep -qi 'unknown flag' <<<"$raw$err"; then
            CHECKS_RC=2
            CHECKS_OUT="unreadable: this gh does not support pr checks --json (${err:-$raw})"
        fi
        return 0
    fi
    kept="$(jq -c "$CI_CHECKS_DROP_LIVENESS_JQ" <<<"$raw")"
    # issue #991: a concurrency-cancelled run stays attached to the commit next to
    # the run that superseded it. Drop a `cancel` row only when a LATER non-cancel
    # row of the same name exists (needs startedAt on both; else keep it, so the
    # worst case is still a false red, never a false green).
    # Match on workflow+name (job names repeat across workflows) and ignore gh's
    # zero-time startedAt (a run that never started); both sides need a real time.
    kept="$(jq -c 'def t: (.startedAt // "") | if startswith("0001") then "" else . end;
        . as $all | map(. as $r | select(($r.bucket == "cancel" and ($r|t) != ""
        and any($all[]; (.workflow // "") == ($r.workflow // "") and .name == $r.name and .bucket != "cancel" and (t) != "" and (t) > ($r|t))) | not))' <<<"$kept")"
    if [ "$(jq 'length' <<<"$kept")" = "0" ]; then
        CHECKS_OUT="no checks reported (only the $CI_LIVENESS_CONTEXT liveness status is on this commit)"
        CHECKS_RC=1
        return 0
    fi
    CHECKS_OUT="$(jq -r '.[] | [.name, .bucket, "", (.link // "")] | @tsv' <<<"$kept")"
    CHECKS_RC="$(jq -r 'if any(.[]; .bucket == "fail") then 1 elif any(.[]; .bucket == "pending") then 8 else 0 end' <<<"$kept")"
}
