#!/usr/bin/env bash
#
# test-shape-coordinator-authorship.sh — Non-LLM shape tests for the
# coordinator auto-merge safety gates added in #452 (carved from #450
# finding 4: corpusminder-spring PR #713 was coordinator-authored and
# coordinator-merged 10 seconds after its CI run *started*, with no
# authorship check and no real CI wait):
#
#   - check-coordinator-authorship.sh   Gate 0: refuses a PR whose head
#                                        carries a `Swarm-Role: coordinator`
#                                        commit trailer; clean PR passes;
#                                        fail-closed on gh/git error.
#   - swarm-merge.sh --auto-low         wires Gate 0 and a real CI wait
#                                        (Gate 2, via ci-wait.sh) ahead of
#                                        the merge; a plain `swarm-merge.sh
#                                        <N>` (no --auto-low) is unaffected
#                                        — this only guards the unattended
#                                        SWARM_AUTOMERGE_LOW path.
#
# #454 (follow-up to #452) mechanizes the rest of the 8-gate list from
# prompts/coordinator.md that was still prose-only after #452 landed:
#   - Gate 1 (rating marker), Gate 3 (review decision), Gate 4 (base
#     branch), Gate 5 (draft) — each a hard, non-overridable refusal.
#   - Gate 2 (CI wait) on a repo with NO checks configured at all: a
#     pass-with-loud-warning, not a refusal (ci-wait.sh exit 5) — logged as
#     a `merge.gate` event, since "no checks exist" isn't evidence of a
#     failure and refusing here would silently strand every CI-less
#     project's auto-merge path.
#   - --auto-low refuses outright (usage error) if combined with
#     --override-review or --override-migration-gate — the unattended path
#     must never accept an override flag.
#
# Uses a REAL git fixture repo (bare "origin" + a clone) for the trailer
# scan, same reasoning as test-shape-migration-check.sh: a commit trailer
# only exists in real git commit objects, not something worth faking.
# `gh` is stubbed via PATH override, combining the pr-table shape from
# test-shape-migration-check.sh with the mergeable/checks shape from
# test-shape-ci-wait.sh, since swarm-merge.sh --auto-low exercises both
# scripts' `gh pr view` call shapes in one run.
set -euo pipefail

green()  { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()    { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
heading(){ printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# merge-ci-gate.sh (failed-check gate) is tested in test-merge-ci-gate.sh; this suite's gh stub has no statusCheckRollup.
export SWARM_MERGE_TEST_HOOKS=1 MERGE_CI_GATE_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fixtures/merge-ci-gate-pass.sh"
# issue #731: this test is about other gates — stub the risk floor (Gate 1b) to "rating is fine".
export RISK_FLOOR_SCRIPT="$SCRIPT_DIR/fixtures/risk-floor-ok.sh"
AUTH="$SCRIPT_DIR/../scripts/check-coordinator-authorship.sh"
MERGE="$SCRIPT_DIR/../scripts/swarm-merge.sh"
for s in "$AUTH" "$MERGE"; do
    [ -x "$s" ] || red "not executable: $s"
done

TEST_DIR=$(mktemp -d -t shape-coordinator-authorship-XXXXXX)
cleanup() {
    if [ "${KEEP:-0}" = "1" ]; then
        yellow "KEEP=1: leaving $TEST_DIR for inspection"
    else
        rm -rf "$TEST_DIR"
    fi
}
trap cleanup EXIT

# ─────────────────────── real git fixture repo ─────────────────────────────

ORIGIN="$TEST_DIR/origin.git"
CLONE="$TEST_DIR/clone"
git init -q --bare -b master "$ORIGIN"
git init -q -b master "$CLONE"
git -C "$CLONE" remote add origin "$ORIGIN"

git -C "$CLONE" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$CLONE" push -q origin master

# PR 501 / issue 501: an ordinary worker branch, no coordinator commit.
git -C "$CLONE" checkout -q -b fix/issue-501 master
git -C "$CLONE" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "worker fix"
git -C "$CLONE" push -q origin fix/issue-501

# PR 502 / issue 502: carries a coordinator-authored trailer commit, like
# the migration-renumber path in prompts/coordinator.md.
git -C "$CLONE" checkout -q -b fix/issue-502 master
git -C "$CLONE" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "worker fix"
git -C "$CLONE" -c user.email=t@t -c user.name=t commit -q --allow-empty \
    --trailer "Swarm-Role: coordinator" -m "fix(migration): mechanical renumber"
git -C "$CLONE" push -q origin fix/issue-502

# PR 503 / issue 503: the SAME trailer given twice on one commit — a
# regression fixture for a self-review finding on this PR: `%(trailers:
# key=...,valueonly)` emits one line per occurrence, so a naive
# `[ "$val" = "coordinator" ]` string-equality check would miss this commit
# (the captured value is "coordinator\ncoordinator", not "coordinator").
git -C "$CLONE" checkout -q -b fix/issue-503 master
git -C "$CLONE" -c user.email=t@t -c user.name=t commit -q --allow-empty \
    --trailer "Swarm-Role: coordinator" --trailer "Swarm-Role: coordinator" \
    -m "fix(migration): duplicate-trailer edge case"
git -C "$CLONE" push -q origin fix/issue-503

# PR 504 / issue 504: authorship-clean, but targets a non-default branch —
# fixture for Gate 4 (base branch). "feature-x" must exist in origin too, or
# Gate 0's fetch of base/head would fail closed (exit 2) before Gate 4 ever runs.
git -C "$CLONE" checkout -q -b feature-x master
git -C "$CLONE" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "feature branch base"
git -C "$CLONE" push -q origin feature-x
git -C "$CLONE" checkout -q -b fix/issue-504 feature-x
git -C "$CLONE" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "worker fix targeting a feature branch"
git -C "$CLONE" push -q origin fix/issue-504

# ─────────────────────────── gh stub ────────────────────────────────────────

export GH_PR_TABLE="$TEST_DIR/pr-table.json"   # {"<N>": {"baseRefName":..,"headRefName":..}}
export GH_COMMENTS_DIR="$TEST_DIR/comments"    # $GH_COMMENTS_DIR/<N>.json
export GH_LOG="$TEST_DIR/gh.log"
export GH_PR_LIST="$TEST_DIR/pr-list.json"
echo '[]' > "$GH_PR_LIST"
mkdir -p "$GH_COMMENTS_DIR"
cat > "$GH_PR_TABLE" <<'JSON'
{"501": {"baseRefName": "master", "headRefName": "fix/issue-501"},
 "502": {"baseRefName": "master", "headRefName": "fix/issue-502"},
 "503": {"baseRefName": "master", "headRefName": "fix/issue-503"},
 "504": {"baseRefName": "feature-x", "headRefName": "fix/issue-504"}}
JSON

mkdir -p "$TEST_DIR/bin"
cat > "$TEST_DIR/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
pr_num=""
for a in "$@"; do [[ "$a" =~ ^[0-9]+$ ]] && pr_num="$a" && break; done
comments_file="$GH_COMMENTS_DIR/$pr_num.json"
[ -f "$comments_file" ] || echo '{"comments":[]}' > "$comments_file"

# issue #1011: protected-paths-check.sh lists files via the pulls/N/files API (filename + previous_filename).
if [[ "$*" == *"/pulls/"*"/files"* ]]; then
    if [ "${GH_DIFF_FAIL:-0}" = "1" ]; then echo "gh: simulated diff failure" >&2; exit 1; fi
    printf "%s\n" "${GH_DIFF_NAMES:-src/App.kt}"
    [ -z "${GH_DIFF_PREV:-}" ] || printf "%s\n" "$GH_DIFF_PREV"
    exit 0
fi

case "$1 $2" in
    "api repos/{owner}/{repo}/issues/"*) echo "false"; exit 0 ;;
    "pr view")
        if [[ "$*" == *"mergeable,mergeStateStatus,headRefOid"* ]]; then
            # ci-wait.sh's initial call shape.
            echo "{\"mergeable\":\"${GH_MERGEABLE:-MERGEABLE}\",\"mergeStateStatus\":\"${GH_MERGE_STATE:-CLEAN}\",\"headRefOid\":\"deadbeef\"}"
        elif [[ "$*" == *"--json labels" ]]; then
            # issue #612: swarm-merge.sh's hold-label re-read under the action lock.
            echo '{"labels":[]}'
        elif [[ "$*" == *"--json state,headRefOid"* ]]; then
            # issue #766: swarm-merge.sh's re-read under the action lock.
            echo "{\"state\":\"${GH_LOCK_STATE:-OPEN}\",\"headRefOid\":\"${GH_HEAD_LIVE:-deadbeef}\"}"
        elif [[ "$*" == *"--json headRefOid"* ]]; then
            # issue #629 follow-up: ci-wait.sh's own per-poll-iteration
            # re-read, and swarm-merge.sh's fresh-read fallback when Gate 2
            # produced no verified SHA. GH_HEAD_LIVE lets a test simulate a
            # push landing mid-wait (differs from the "deadbeef" the initial
            # read above always returns); defaults to "deadbeef" so every
            # pre-existing test is unaffected. Real `gh --jq` extracts the
            # bare value instead of the JSON object — swarm-merge.sh's
            # fallback call relies on exactly that, so mimic it here too.
            if [[ "$*" == *"--jq"* ]]; then
                # PR #643 follow-up: GH_HEAD_READ_FAIL=1 simulates
                # swarm-merge.sh's own fallback read failing (transient gh
                # error). Scoped to the `--jq` variant only, which is unique
                # to swarm-merge.sh's fallback call — ci-wait.sh's own
                # per-poll re-read (no --jq) is unaffected, so this can't be
                # mistaken for a mid-wait gh outage.
                if [ "${GH_HEAD_READ_FAIL:-0}" = "1" ]; then
                    echo "gh: simulated transient failure" >&2
                    exit 1
                fi
                echo "${GH_HEAD_LIVE:-deadbeef}"
            else
                echo "{\"headRefOid\":\"${GH_HEAD_LIVE:-deadbeef}\"}"
            fi
        elif [[ "$*" == *state,mergeable* ]]; then
            # swarm-merge.sh's main PR_JSON call shape. Defaults make every
            # gate-1/3/4/5 check pass unless a test explicitly overrides one
            # of the GH_PR_* env vars below.
            base_head="$(jq -c --arg n "$pr_num" '.[$n]' "$GH_PR_TABLE")"
            head="$(jq -r '.headRefName' <<<"$base_head")"
            base="$(jq -r '.baseRefName' <<<"$base_head")"
            jq -n -c \
                --arg head "$head" --arg base "$base" \
                --arg body "${GH_PR_BODY:-<!-- BLIND_MERGE_RISK: low -->}" \
                --arg review "${GH_PR_REVIEW_DECISION:-}" \
                --argjson draft "${GH_PR_IS_DRAFT:-false}" \
                '{state:"OPEN", mergeable:"MERGEABLE", headRefName:$head, baseRefName:$base, title:"fake", body:$body, isDraft:$draft, reviewDecision:$review}'
        elif [[ "$*" == *baseRefName,headRefName* ]]; then
            # check-coordinator-authorship.sh's call shape (Gate 0 only).
            jq -c --arg n "$pr_num" '.[$n]' "$GH_PR_TABLE"
        elif [[ "$*" == *comments* ]]; then
            cat "$comments_file"
        fi
        exit 0 ;;
    "pr checks")
        if [ "${GH_CHECKS_NO_CHECKS:-0}" = "1" ]; then
            echo "no checks reported on the 'fix/issue-501' branch" >&2
            exit 1
        fi
        case "${GH_CHECKS_RC:-0}" in 8) B=pending;; 0) B=pass;; *) B=fail;; esac
        printf '[{"name":"build","bucket":"%s","link":"u"}]\n' "$B"
        exit "${GH_CHECKS_RC:-0}" ;;
    "api repos/{owner}/{repo}/actions/workflows")
        echo "${GH_WORKFLOW_COUNT:-1}"
        exit 0 ;;
    "run list")
        # issue #596: ci-wait.sh's Gate 2 now cross-checks every green `gh pr
        # checks` reading against `gh run list --commit` before trusting it
        # (ci_fallback_run_state) — default to a single completed/success run
        # so the existing GH_CHECKS_RC=0 fixtures here still resolve to a
        # pass instead of pending forever. (Built via a plain variable, not
        # a `${VAR:-default}` default containing a brace: bash's parameter
        # expansion treats the first unescaped `}` in the default as the
        # expansion's own terminator, truncating embedded JSON.)
        runlist_json="${GH_RUNLIST_JSON:-}"
        [ -n "$runlist_json" ] || runlist_json='[{"status":"completed","conclusion":"success"}]'
        echo "$runlist_json"
        exit "${GH_RUNLIST_RC:-0}" ;;
    "pr diff")
        # issue #1011: protected-paths-check.sh reads the file list and the patch.
        if [ "${GH_DIFF_FAIL:-0}" = "1" ]; then echo "gh: simulated diff failure" >&2; exit 1; fi
        if [[ "$*" == *--name-only* ]]; then printf "%s\n" "${GH_DIFF_NAMES:-src/App.kt}"; elif [ -n "${GH_DIFF_FILE:-}" ]; then cat "$GH_DIFF_FILE"; fi
        exit 0 ;;
    "pr merge")
        # issue #629 self-review follow-up: swarm-merge.sh now pins this
        # call to the exact commit ci-wait.sh verified via
        # --match-head-commit. Mimic real `gh`'s own behavior (refuses,
        # nonzero exit, no merge) when that pinned SHA no longer matches
        # the PR's real current head — GH_TRUE_HEAD lets a test simulate
        # a push landing after ci-wait.sh's verification but before this
        # call. Default matches ci-wait.sh's fixture headRefOid
        # ("deadbeef"), so every pre-existing test above is unaffected.
        match=""
        args=("$@")
        for i in "${!args[@]}"; do
            [ "${args[$i]}" = "--match-head-commit" ] && match="${args[$((i+1))]}"
        done
        if [ -n "$match" ] && [ "$match" != "${GH_TRUE_HEAD:-deadbeef}" ]; then
            echo "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)" >&2
            exit 1
        fi
        exit 0 ;;
    "pr list")
        cat "$GH_PR_LIST"; exit 0 ;;
    "issue view")
        case "$*" in
            *closedByPullRequestsReferences*) echo "$pr_num"; exit 0 ;;
            *"--json url"*)
                # Gate 9 follow-up check: only numbers in GH_ISSUES exist.
                if [[ " ${GH_ISSUES:-} " == *" $pr_num "* ]]; then
                    jq -n -c --arg u "https://github.com/o/r/issues/$pr_num" --arg s "${GH_ISSUE_STATE:-OPEN}" --arg b "${GH_ISSUE_BODY-Follow-up to #501}" --arg l "${GH_ISSUE_LABELS:-}" '{url:$u,state:$s,title:"follow-up",body:$b,labels:($l|split(",")|map(select(length>0)|{name:.}))}'; exit 0
                fi
                echo "GraphQL: Could not resolve to an issue or pull request with the number of $pr_num." >&2
                exit 1 ;;
            *state*) echo "OPEN"; exit 0 ;;
        esac
        exit 0 ;;
esac
exit 0
EOF
cat > "$TEST_DIR/bin/tmux" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$TEST_DIR/bin/gh" "$TEST_DIR/bin/tmux"
export PATH="$TEST_DIR/bin:$PATH"

cd "$CLONE"

# ============================================================================
heading "Test 1: check-coordinator-authorship.sh — clean PR → exit 0"
# ============================================================================
if OUT=$("$AUTH" 501 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "expected exit 0 for clean PR, got $RC (output: $OUT)"
echo "$OUT" | grep -q "clean" || red "clean verdict line missing"
green "clean PR (no coordinator trailer) → exit 0"

# ============================================================================
heading "Test 2: check-coordinator-authorship.sh — coordinator-trailer PR → exit 1"
# ============================================================================
if OUT=$("$AUTH" 502 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "expected exit 1 for coordinator-authored PR, got $RC (output: $OUT)"
echo "$OUT" | grep -q "REFUSED (Gate 0" || red "refusal must name Gate 0"
echo "$OUT" | grep -q "mechanical renumber" || red "refusal must cite the offending commit"
green "coordinator-trailer PR → exit 1, names Gate 0 and the commit"

# ============================================================================
heading "Test 2b: check-coordinator-authorship.sh — trailer repeated on one commit → still refused"
# ============================================================================
if OUT=$("$AUTH" 503 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "expected exit 1 for duplicate-trailer commit, got $RC (output: $OUT)"
echo "$OUT" | grep -q "REFUSED (Gate 0" || red "refusal must name Gate 0"
green "duplicate-trailer-on-one-commit edge case still refused (exit 1, not missed by string equality)"

# ============================================================================
heading "Test 3: check-coordinator-authorship.sh — unresolvable PR → exit 2 (fail closed)"
# ============================================================================
if OUT=$("$AUTH" 9999 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2 for unresolvable PR, got $RC (output: $OUT)"
green "unresolvable PR → exit 2, fail closed"

# ============================================================================
heading "Test 4: check-coordinator-authorship.sh — no args → usage error, exit 2"
# ============================================================================
if OUT=$("$AUTH" 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2 with no args, got $RC"
green "no PR# argument → exit 2"

# ============================================================================
heading "Test 5: swarm-merge.sh --auto-low refuses a coordinator-authored PR (Gate 0)"
# ============================================================================
: > "$GH_LOG"
if OUT=$("$MERGE" 502 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse PR #502"
echo "$OUT" | grep -qi "gate 0" || red "refusal must name Gate 0"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite Gate 0 refusal"
green "--auto-low refuses coordinator-authored PR, gh pr merge never called"

# ============================================================================
heading "Test 6: swarm-merge.sh <N> (no --auto-low) merges the same PR anyway"
# ============================================================================
# Confirms scope: Gate 0 only guards the unattended --auto-low path. A
# human-invoked plain merge of a coordinator-authored PR (e.g. the
# migration-renumber fix) is unaffected.
: > "$GH_LOG"
if OUT=$("$MERGE" 502 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "plain swarm-merge.sh should still merge PR #502 (rc=$RC, output: $OUT)"
grep -q "pr merge 502" "$GH_LOG" || red "gh pr merge 502 was not called"
green "plain swarm-merge.sh (no --auto-low) is unaffected by Gate 0"

# ============================================================================
heading "Test 7: swarm-merge.sh --auto-low refuses on failing CI (Gate 2), no merge"
# ============================================================================
: > "$GH_LOG"
if OUT=$(GH_CHECKS_RC=1 "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse on failing checks"
echo "$OUT" | grep -qi "gate 2" || red "refusal must name Gate 2"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite failing CI"
green "--auto-low refuses on failing CI (Gate 2), gh pr merge never called"


# ============================================================================
heading "Test 7b: --auto-low Gate 1b (risk floor, issue #731) — a 🟢 below the diff's floor is refused, fail-closed"
# ============================================================================
FLOOR_BUMP="$TEST_DIR/floor-bump.sh"
printf '#!/usr/bin/env bash\necho "floor: medium"\necho "rule: migrations — touches a database migration (db/migration/V9__x.sql)"\nexit 10\n' > "$FLOOR_BUMP"
FLOOR_BROKEN="$TEST_DIR/floor-broken.sh"
printf '#!/usr/bin/env bash\necho "ERROR: boom" >&2\nexit 1\n' > "$FLOOR_BROKEN"
chmod +x "$FLOOR_BUMP" "$FLOOR_BROKEN"
: > "$GH_LOG"
if OUT=$(RISK_FLOOR_SCRIPT="$FLOOR_BUMP" "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse a bumped PR"
echo "$OUT" | grep -qi "gate 1b" || red "refusal must name Gate 1b: $OUT"
echo "$OUT" | grep -q "rule: migrations" || red "refusal must show the rule that fired: $OUT"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite the risk-floor refusal"
: > "$GH_LOG"
if OUT=$(RISK_FLOOR_SCRIPT="$FLOOR_BROKEN" "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "a failing risk-floor.sh must fail closed"
echo "$OUT" | grep -qi "gate 1b" || red "fail-closed refusal must name Gate 1b: $OUT"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called after risk-floor.sh errored"
: > "$GH_LOG"
# CI forced red so the run still ends in a refusal (at Gate 2) instead of merging PR 501 for later tests
if OUT=$(GH_CHECKS_RC=1 RISK_FLOOR=0 RISK_FLOOR_SCRIPT="$FLOOR_BUMP" "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
echo "$OUT" | grep -qi "gate 2" || red "with the floor off the run should reach Gate 2: $OUT"
echo "$OUT" | grep -qi "gate 1b" && red "RISK_FLOOR=0 must skip Gate 1b: $OUT"
green "Gate 1b refuses a bump and a script failure; RISK_FLOOR=0 skips it"
# ============================================================================
heading "Test 8: swarm-merge.sh --auto-low refuses while CI is still pending (real wait, not a snapshot)"
# ============================================================================
: > "$GH_LOG"
if OUT=$(GH_CHECKS_RC=8 CI_WAIT_TIMEOUT_SECONDS=2 CI_WAIT_POLL_SECONDS=1 \
        "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse while checks are still pending past the deadline"
echo "$OUT" | grep -qi "gate 2" || red "refusal must name Gate 2"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called while CI was still pending"
green "--auto-low never merges on a pending/timed-out CI wait"

# ============================================================================
heading "Test 9: swarm-merge.sh --auto-low proceeds once authorship is clean and CI is green"
# ============================================================================
: > "$GH_LOG"
if OUT=$(GH_CHECKS_RC=0 "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "swarm-merge --auto-low should succeed once both gates pass (rc=$RC, output: $OUT)"
echo "$OUT" | grep -qi "gate 0" || red "Gate 0 should still be reported as checked"
echo "$OUT" | grep -qi "gate 2" || red "Gate 2 should still be reported as checked"
grep -q "pr merge 501" "$GH_LOG" || red "gh pr merge 501 was not called"
grep -q -- "pr merge 501 --squash --match-head-commit deadbeef" "$GH_LOG" \
    || red "gh pr merge was not pinned to the commit ci-wait.sh actually verified (--match-head-commit). gh log: $(cat "$GH_LOG")"
green "--auto-low merges once authorship is clean and CI is verified green, pinned to the verified commit"
# issue #489: the merge no longer uses gh's --delete-branch (it removes the
# live worker worktree); swarm-merge.sh deletes the REMOTE branch itself.
# Prove that happened against the fixture remote, then re-seed the branch
# for the later tests that reuse PR 501.
if git -C "$CLONE" ls-remote --exit-code --heads origin fix/issue-501 >/dev/null 2>&1; then
    red "origin/fix/issue-501 still exists — swarm-merge.sh did not delete the remote branch after merge (#489)"
fi
green "remote branch deleted explicitly after merge (no --delete-branch)"
# issue #465: swarm-merge.sh now reaps immediately via kill-worktree.sh,
# which also deletes the LOCAL branch (not just the remote one) as part of
# its ordinary cleanup — $CLONE is this fixture's "main worktree", so the
# local fix/issue-501 branch is gone too by now. Recreate it before
# re-pushing, for the later tests that reuse PR 501.
git -C "$CLONE" checkout -q -b fix/issue-501 master
git -C "$CLONE" push -q origin fix/issue-501

# ============================================================================
heading "Test 9b: swarm-merge.sh --auto-low refuses the merge, not silently merges the wrong commit, if the PR's real head moved after ci-wait.sh verified it"
# ============================================================================
# issue #629 self-review follow-up: simulate a push landing in the narrow
# window between ci-wait.sh's own "verified-head=deadbeef" and this script's
# `gh pr merge` call. GH_TRUE_HEAD makes the gh stub's "pr merge" refuse
# exactly like the real API does on a stale --match-head-commit, instead of
# the test silently merging a commit nobody actually checked.
: > "$GH_LOG"
if OUT=$(GH_CHECKS_RC=0 GH_TRUE_HEAD=newlyracedpush "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low must refuse, not merge, once --match-head-commit no longer matches the real head (rc=$RC, output: $OUT)"
grep -q -- "pr merge 501 --squash --match-head-commit deadbeef" "$GH_LOG" \
    || red "gh pr merge should still have been attempted, pinned to the verified (now-stale) commit"
echo "$OUT" | grep -qi "nothing merged" || red "refusal must say nothing was merged (output: $OUT)"
green "--auto-low refuses rather than merging an unverified commit when the real head moved after ci-wait.sh's check"

# ============================================================================
heading "Test 10: swarm-merge.sh --auto-low distinguishes a Gate 0 error (exit 2) from a refusal (exit 1)"
# ============================================================================
# A self-review finding on this PR: the refusal message used to say "carries
# a coordinator-authored commit" even when check-coordinator-authorship.sh
# had actually errored (exit 2, e.g. an unresolvable PR) rather than found a
# trailer (exit 1) — misleading for whoever reads the log. PR 999 is absent
# from GH_PR_TABLE, so check-coordinator-authorship.sh can't resolve a base
# ref and fails closed with exit 2.
: > "$GH_LOG"
if OUT=$("$MERGE" 999 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse on a Gate 0 error"
echo "$OUT" | grep -qi "gate 0.*exit 2" || red "must name Gate 0 and the exit 2 error, not a false refusal"
echo "$OUT" | grep -q "carries a coordinator-authored commit" && red "must not claim a trailer was found when Gate 0 actually errored"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite a Gate 0 error"
green "Gate 0 error (exit 2) reported distinctly from a Gate 0 refusal (exit 1)"

# ============================================================================
heading "Test 11: swarm-merge.sh --auto-low — Gate 2 (CI wait) runs last, not before cheaper gates"
# ============================================================================
# A self-review finding on this PR: Gate 2 originally ran right after Gate 0,
# ahead of the already-existing self-review/migration gates — so a PR that
# was going to be refused anyway (e.g. a self-review BLOCK verdict) still
# burned ci-wait.sh's full poll first. Reordered so Gate 2 is the very last
# check before `gh pr merge`. Prove it: seed PR 501 (authorship-clean) with
# a SWARM_SELF_REVIEW: BLOCK marker comment and confirm swarm-merge.sh
# refuses WITHOUT ever calling `gh pr checks` (i.e. ci-wait.sh never ran).
echo '{"comments":[{"body":"<!-- SWARM_SELF_REVIEW: BLOCK -->\nblocked for test"}]}' \
    > "$GH_COMMENTS_DIR/501.json"
: > "$GH_LOG"
if OUT=$(GH_CHECKS_RC=0 "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse on a self-review BLOCK verdict"
echo "$OUT" | grep -qi "self-review BLOCK" || red "must name the self-review BLOCK gate"
grep -q "pr checks" "$GH_LOG" && red "gh pr checks (ci-wait.sh) ran despite an earlier, cheaper gate already refusing"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite a self-review BLOCK verdict"
green "Gate 2 (CI wait) never runs when a cheaper gate already refused"
echo '{"comments":[]}' > "$GH_COMMENTS_DIR/501.json"

# ============================================================================
heading "Test 12: swarm-merge.sh --auto-low refuses a PR with no rating marker (Gate 1)"
# ============================================================================
: > "$GH_LOG"
if OUT=$(GH_PR_BODY="no marker here" "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse a PR with no rating marker"
echo "$OUT" | grep -qi "gate 1" || red "refusal must name Gate 1"
grep -q "pr checks" "$GH_LOG" && red "gh pr checks ran despite an earlier, cheaper gate already refusing"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite a missing rating marker"
green "--auto-low refuses a PR with no rating marker (Gate 1), gh pr merge never called"

# ============================================================================
heading "Test 13: swarm-merge.sh --auto-low refuses a medium-rated PR (Gate 1)"
# ============================================================================
: > "$GH_LOG"
if OUT=$(GH_PR_BODY="<!-- BLIND_MERGE_RISK: medium -->" "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse a medium-rated PR"
echo "$OUT" | grep -qi "gate 1" || red "refusal must name Gate 1"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite a medium rating"
green "--auto-low refuses a medium-rated PR (Gate 1), gh pr merge never called"

# ============================================================================
heading "Test 13b: swarm-merge.sh --auto-low refuses a medium PR whose prose elsewhere quotes the low marker"
# ============================================================================
# Self-review finding on this PR: an earlier cut of Gate 1 used an unanchored
# substring grep, so a PR whose real (first, top-of-body) marker is medium
# but which quotes the exact low marker text somewhere later in prose (this
# PR's own body does exactly this, in its Follow-up and Findings sections)
# would incorrectly clear the gate. Only the FIRST marker occurrence counts.
: > "$GH_LOG"
BODY_MEDIUM_THEN_LOW_PROSE="<!-- BLIND_MERGE_RISK: medium -->
Bottom line: some PR.

## Follow-up suggestions
1. Mechanize gate 1 — grep the body for the exact \`<!-- BLIND_MERGE_RISK: low -->\` marker."
if OUT=$(GH_PR_BODY="$BODY_MEDIUM_THEN_LOW_PROSE" "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse when the REAL marker is medium, even if the low marker text appears later in prose"
echo "$OUT" | grep -qi "gate 1" || red "refusal must name Gate 1"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite the real marker being medium"
green "--auto-low refuses on the first marker occurrence (medium), not a later prose mention of 'low' (Gate 1)"

# ============================================================================
heading "Test 13c: swarm-merge.sh --auto-low refuses a malformed first marker, not a later correctly-cased mention"
# ============================================================================
# Self-review finding: an earlier cut of the fix used grep -oE '[a-z]+' to
# capture the marker's rating word, which is restrictive enough to skip
# right over a malformed/uppercase FIRST marker and match a later, correctly
# lowercase 'low' mentioned in prose — reproducing the exact "wrong
# occurrence wins" class of bug Test 13b already closed, just via the
# character class instead of an unanchored substring search.
: > "$GH_LOG"
BODY_MALFORMED_THEN_LOW_PROSE="<!-- BLIND_MERGE_RISK: Medium -->
Bottom line: some PR.

## Follow-up suggestions
1. Mechanize gate 1 — grep the body for the exact \`<!-- BLIND_MERGE_RISK: low -->\` marker."
if OUT=$(GH_PR_BODY="$BODY_MALFORMED_THEN_LOW_PROSE" "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse when the FIRST marker is malformed/uppercase, even if a correctly-cased low marker appears later in prose"
echo "$OUT" | grep -qi "gate 1" || red "refusal must name Gate 1"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite a malformed first marker"
green "--auto-low refuses on a malformed first marker, not a later well-formed 'low' mention (Gate 1)"

# ============================================================================
heading "Test 13d: swarm-merge.sh --auto-low refuses a first marker with non-canonical spacing, not a later well-formed mention"
# ============================================================================
# Self-review finding (round 5): the malformed-marker fix still anchored the
# capture pattern to '<!-- BLIND_MERGE_RISK: ... -->' with exact delimiter
# spacing, so a first marker written WITHOUT the interior spaces (e.g.
# '<!--BLIND_MERGE_RISK: medium-->') wouldn't match the pattern at all and
# the capture would fall through to a later, correctly-spaced 'low' mention
# in prose — the same "wrong occurrence wins" bug in a third costume. Fixed
# by matching on the literal token alone (first line containing it, trimmed)
# and exact-comparing that whole line, so a malformed marker fails the
# comparison directly instead of being invisible to the search.
: > "$GH_LOG"
BODY_NOSPACE_MARKER_THEN_LOW_PROSE="<!--BLIND_MERGE_RISK: medium-->
Bottom line: some PR.

## Follow-up suggestions
1. Mechanize gate 1 — grep the body for the exact \`<!-- BLIND_MERGE_RISK: low -->\` marker."
if OUT=$(GH_PR_BODY="$BODY_NOSPACE_MARKER_THEN_LOW_PROSE" "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse when the FIRST marker has non-canonical spacing, even if a correctly-formed low marker appears later in prose"
echo "$OUT" | grep -qi "gate 1" || red "refusal must name Gate 1"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite a non-canonically-spaced first marker"
green "--auto-low refuses on a non-canonically-spaced first marker, not a later well-formed 'low' mention (Gate 1)"

# ============================================================================
heading "Test 14: swarm-merge.sh --auto-low refuses on CHANGES_REQUESTED (Gate 3)"
# ============================================================================
: > "$GH_LOG"
if OUT=$(GH_PR_REVIEW_DECISION=CHANGES_REQUESTED "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse a PR with CHANGES_REQUESTED"
echo "$OUT" | grep -qi "gate 3" || red "refusal must name Gate 3"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite CHANGES_REQUESTED"
green "--auto-low refuses a PR with reviewDecision=CHANGES_REQUESTED (Gate 3), gh pr merge never called"

# ============================================================================
heading "Test 15: swarm-merge.sh --auto-low refuses a PR targeting a non-default branch (Gate 4)"
# ============================================================================
# PR 504: authorship-clean, base is 'feature-x', not the repo's resolved
# default branch ('master'). Never auto-merge feature-to-feature.
: > "$GH_LOG"
if OUT=$("$MERGE" 504 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse a PR targeting a non-default branch"
echo "$OUT" | grep -qi "gate 4" || red "refusal must name Gate 4"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite a non-default base branch"
green "--auto-low refuses feature-to-feature (Gate 4: base != default branch), gh pr merge never called"

# ============================================================================
heading "Test 16: swarm-merge.sh --auto-low refuses a draft PR (Gate 5)"
# ============================================================================
: > "$GH_LOG"
if OUT=$(GH_PR_IS_DRAFT=true "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse a draft PR"
echo "$OUT" | grep -qi "gate 5" || red "refusal must name Gate 5"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite the PR still being a draft"
green "--auto-low refuses a draft PR (Gate 5), gh pr merge never called"

# ============================================================================
heading "Test 17: swarm-merge.sh --auto-low treats 'no CI checks configured' as pass-with-warning (Gate 2)"
# ============================================================================
# Coordinator's call on the reviewer's zero-configured-checks finding: a
# CI-less repo shouldn't silently lose auto-merge (gh pr checks exits
# non-zero with "no checks reported..." when nothing is configured at all,
# indistinguishable by exit code alone from a real failure) — proceed, but
# log it loudly as a merge.gate event rather than refuse. GH_WORKFLOW_COUNT=0
# is the repo-level, timing-independent signal ci-wait.sh actually keys
# this on (see ci-wait.sh's own race-condition test) — "no checks reported"
# alone isn't enough, since that same text also fires mid-race for a repo
# that DOES have CI configured.
: > "$GH_LOG"
EVENTS_LOG="$CLONE/.swarm/events.log"
rm -f "$EVENTS_LOG"
if OUT=$(GH_CHECKS_NO_CHECKS=1 GH_WORKFLOW_COUNT=0 "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "swarm-merge --auto-low should proceed on a CI-less repo (rc=$RC, output: $OUT)"
echo "$OUT" | grep -qi "no ci checks configured" || red "must warn loudly about the CI absence"
grep -q "pr merge 501" "$GH_LOG" || red "gh pr merge 501 was not called despite the CI-less pass-with-warning"
[ -f "$EVENTS_LOG" ] || red "no .swarm/events.log written"
grep -q "merge.gate.*pr=501.*no-checks-configured" "$EVENTS_LOG" || red "merge.gate event for the CI absence was not logged"
green "--auto-low proceeds on a CI-less repo (Gate 2 pass-with-warning), merge.gate event logged"

# ============================================================================
heading "Test 18: --auto-low + --override-review is a hard usage error, no gh calls at all"
# ============================================================================
: > "$GH_LOG"
if OUT=$("$MERGE" 501 --auto-low --override-review 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2 (usage error) for --auto-low + --override-review, got $RC"
echo "$OUT" | grep -qi "override" || red "usage error must name the override flag"
[ ! -s "$GH_LOG" ] || red "gh was called despite the usage error (should fail before any gate runs)"
green "--auto-low + --override-review is refused as a usage error before any gate runs"

# ============================================================================
heading "Test 19: --auto-low + --override-migration-gate is a hard usage error, no gh calls at all"
# ============================================================================
: > "$GH_LOG"
if OUT=$("$MERGE" 501 --auto-low --override-migration-gate 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2 (usage error) for --auto-low + --override-migration-gate, got $RC"
echo "$OUT" | grep -qi "override" || red "usage error must name the override flag"
[ ! -s "$GH_LOG" ] || red "gh was called despite the usage error (should fail before any gate runs)"
green "--auto-low + --override-migration-gate is refused as a usage error before any gate runs"

# ============================================================================
# ============================================================================
heading "Test 20: swarm-merge.sh --auto-low refuses the merge if Gate 2 passes but names no verified commit, rather than falling back to a fresh read"
# ============================================================================
# Test 17's pass-with-warning merged and deleted fix/issue-501's remote
# branch too (same as Test 9), with nothing reseeding it since — needed here
# so Gate 0 (authorship) can resolve the branch before this test's refusal
# ever gets exercised.
if ! git -C "$CLONE" ls-remote --exit-code --heads origin fix/issue-501 >/dev/null 2>&1; then
    git -C "$CLONE" checkout -q -B fix/issue-501 master
    git -C "$CLONE" push -q origin fix/issue-501
fi
# issue #629 coordinator follow-up (brief 2): if ci-wait.sh exits 0 (a real
# pass) but its output carries no "verified-head=" line, that's a broken
# log-capture, not a case safe to merge through on an unrelated fresh read —
# refuse instead. Exercised via the CI_WAIT_SCRIPT test hook with a fake
# ci-wait.sh that passes silently, standing in for a real ci-wait.sh whose
# "verified-head=" line got lost or never printed.
FAKE_CI_WAIT="$TEST_DIR/fake-ci-wait-no-verified-head.sh"
cat > "$FAKE_CI_WAIT" <<'FAKE'
#!/usr/bin/env bash
echo "ci-wait: fake pass, deliberately no verified-head= line"
exit 0
FAKE
chmod +x "$FAKE_CI_WAIT"
: > "$GH_LOG"
if OUT=$(SWARM_MERGE_TEST_HOOKS=1 CI_WAIT_SCRIPT="$FAKE_CI_WAIT" "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse when Gate 2 passes but names no verified commit (rc=$RC, output: $OUT)"
echo "$OUT" | grep -qi "never named the commit it verified" || red "refusal must explain why: Gate 2 passed but named no verified commit (output: $OUT)"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite Gate 2 naming no verified commit"
green "--auto-low refuses rather than falling back to an unrelated fresh read when Gate 2 passes but names no verified commit"

# ============================================================================
heading "Test 21: CI_WAIT_SCRIPT is ignored without SWARM_MERGE_TEST_HOOKS=1 (no production bypass, PR #643 follow-up)"
# ============================================================================
# A caller pointing CI_WAIT_SCRIPT at a stub that always exits 0 would let
# --auto-low merge unattended with no real CI check ever run. Without the
# explicit test-hook flag the override must be ignored outright — proved
# here by a fake ci-wait.sh that would PASS instantly (dropping a marker
# file so we can tell if it ran at all), while the real ci-wait.sh, with
# failing checks, must still be the one that actually runs and refuses.
FAKE_CI_WAIT_MARKER="$TEST_DIR/fake-ci-wait-bypass-invoked"
rm -f "$FAKE_CI_WAIT_MARKER"
FAKE_CI_WAIT_BYPASS="$TEST_DIR/fake-ci-wait-bypass.sh"
cat > "$FAKE_CI_WAIT_BYPASS" <<FAKE
#!/usr/bin/env bash
touch "$FAKE_CI_WAIT_MARKER"
echo "verified-head=deadbeef"
exit 0
FAKE
chmod +x "$FAKE_CI_WAIT_BYPASS"
: > "$GH_LOG"
if OUT=$(SWARM_MERGE_TEST_HOOKS=0 CI_WAIT_SCRIPT="$FAKE_CI_WAIT_BYPASS" GH_CHECKS_RC=1 "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse via the REAL ci-wait.sh's failing checks, not bypass through the fake (rc=$RC, output: $OUT)"
echo "$OUT" | grep -qi "gate 2" || red "refusal must still name Gate 2 (i.e. the real ci-wait.sh ran)"
[ ! -f "$FAKE_CI_WAIT_MARKER" ] || red "CI_WAIT_SCRIPT override was honored without SWARM_MERGE_TEST_HOOKS=1 — production bypass"
echo "$OUT" | grep -qi "SWARM_MERGE_TEST_HOOKS" || red "must warn that CI_WAIT_SCRIPT was ignored"
grep -q "pr checks" "$GH_LOG" || red "real ci-wait.sh never ran (no 'gh pr checks' call seen)"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite the real (failing) ci-wait.sh"
green "CI_WAIT_SCRIPT is ignored without SWARM_MERGE_TEST_HOOKS=1; the real ci-wait.sh runs instead, with a warning"

# ============================================================================
heading "Test 22: plain merge warns and logs a merge.gate event, but still proceeds, when the --match-head-commit fallback read fails"
# ============================================================================
# No --auto-low here, so Gate 2 never runs and MATCH_SHA comes straight from
# swarm-merge.sh's own fallback `gh pr view --json headRefOid` read.
# GH_HEAD_READ_FAIL=1 makes that one call fail, as a transient gh error
# would — the merge must still go through (a human is driving it), but loud.
# Test 6 already merged PR 502 once and deleted its remote branch; re-seed it
# so migration-collision-check.sh's own git fetch of it has something real.
if ! git -C "$CLONE" ls-remote --exit-code --heads origin fix/issue-502 >/dev/null 2>&1; then
    git -C "$CLONE" checkout -q -B fix/issue-502 master
    git -C "$CLONE" -c user.email=t@t -c user.name=t commit -q --allow-empty \
        --trailer "Swarm-Role: coordinator" -m "fix(migration): mechanical renumber"
    git -C "$CLONE" push -q origin fix/issue-502
fi
: > "$GH_LOG"
rm -f "$EVENTS_LOG"
if OUT=$(GH_HEAD_READ_FAIL=1 "$MERGE" 502 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "plain swarm-merge.sh should still proceed when the fallback head-read fails (rc=$RC, output: $OUT)"
echo "$OUT" | grep -qi "merging WITHOUT --match-head-commit" || red "must warn loudly about merging unpinned"
grep -qx "pr merge 502 --squash" "$GH_LOG" || red "gh pr merge should have run with no --match-head-commit args at all (gh log: $(cat "$GH_LOG"))"
[ -f "$EVENTS_LOG" ] || red "no .swarm/events.log written"
grep -q "merge.gate.*pr=502.*fallback-read-failed.*proceed-unpinned" "$EVENTS_LOG" || red "merge.gate event for the failed fallback read was not logged"
green "plain merge warns + logs merge.gate, then proceeds unpinned, when the fallback head-read fails"

# ============================================================================
heading "Test 23: --auto-low refuses outright when the --match-head-commit fallback read fails (no checks configured)"
# ============================================================================
# GH_CHECKS_NO_CHECKS=1 drives Gate 2 to its own pass-with-warning (exit 5,
# no verified commit), which is exactly the case that falls through to the
# same fallback read as Test 22 above. --auto-low has no human watching, so
# it must refuse rather than merge unpinned.
if ! git -C "$CLONE" ls-remote --exit-code --heads origin fix/issue-501 >/dev/null 2>&1; then
    git -C "$CLONE" checkout -q -B fix/issue-501 master
    git -C "$CLONE" push -q origin fix/issue-501
fi
: > "$GH_LOG"
rm -f "$EVENTS_LOG"
if OUT=$(GH_CHECKS_NO_CHECKS=1 GH_WORKFLOW_COUNT=0 GH_HEAD_READ_FAIL=1 "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse when the fallback head-read fails (rc=$RC, output: $OUT)"
echo "$OUT" | grep -qi "refusing to merge --auto-low unpinned" || red "refusal must explain why: fallback head-read failed (output: $OUT)"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite the failed fallback head-read"
[ -f "$EVENTS_LOG" ] || red "no .swarm/events.log written"
grep -q "merge.gate.*pr=501.*fallback-read-failed.*refuse-auto-low" "$EVENTS_LOG" || red "merge.gate event for the refused fallback read was not logged"
green "--auto-low refuses rather than merging unpinned when the fallback head-read fails"

# ============================================================================
# --auto-medium: the --auto-low gates with the medium marker, plus Gate 8
# (no COORDINATOR HOLD banner) and Gate 9 (latest coordinator/operator
# self-review is a bare APPROVE recorded against the current head).
# ============================================================================
MEDIUM_BODY='<!-- BLIND_MERGE_RISK: medium -->'
set_reviews() {   # set_reviews <headRefOid> <marker-body>... (ASSOC= sets authorAssociation)
    local head="$1"; shift
    printf '%s\n' "$@" | jq -R -s -c --arg h "$head" \
        --arg a "${ASSOC:-OWNER}" '{headRefOid:$h, comments: (split("\n") | map(select(length>0)) | to_entries | map({body:.value, authorAssociation:$a, url:("https://example.test/c/" + (.key|tostring))}))}' \
        > "$GH_COMMENTS_DIR/501.json"
}
run_medium() {   # run_medium [env assignments...] — sets OUT/RC
    : > "$GH_LOG"
    # A successful merge deletes the remote branch; Gate 0's fetch needs it.
    if ! git -C "$CLONE" ls-remote --exit-code --heads origin fix/issue-501 >/dev/null 2>&1; then
        git -C "$CLONE" checkout -q -B fix/issue-501 master
        git -C "$CLONE" push -q origin fix/issue-501
    fi
    if OUT=$(env GH_CHECKS_RC=0 GH_PR_BODY="$MEDIUM_BODY" SWARM_AUTOMERGE_MEDIUM=1 "$@" "$MERGE" 501 --auto-medium 2>&1); then RC=0; else RC=$?; fi
}
if ! git -C "$CLONE" ls-remote --exit-code --heads origin fix/issue-501 >/dev/null 2>&1; then
    git -C "$CLONE" checkout -q -B fix/issue-501 master
    git -C "$CLONE" push -q origin fix/issue-501
fi

heading "Test M1: --auto-medium refused unless SWARM_AUTOMERGE_MEDIUM=1"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef -->'
run_medium SWARM_AUTOMERGE_MEDIUM=0
[ "$RC" -ne 0 ] || red "--auto-medium must refuse without the opt-in (output: $OUT)"
echo "$OUT" | grep -q "SWARM_AUTOMERGE_MEDIUM is not 1" || red "refusal must name the knob (output: $OUT)"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called without the opt-in"
green "--auto-medium needs the per-project opt-in"

heading "Test M2: --auto-low and --auto-medium together → usage error"
if OUT=$("$MERGE" 501 --auto-low --auto-medium 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2 for both flags, got $RC (output: $OUT)"
green "only one unattended mode at a time"

heading "Test M3: --auto-medium on a low-rated PR → Gate 1"
run_medium GH_PR_BODY='<!-- BLIND_MERGE_RISK: low -->'
[ "$RC" -ne 0 ] || red "--auto-medium must refuse a non-medium marker"
echo "$OUT" | grep -q "auto-medium Gate 1" || red "refusal must name Gate 1 (output: $OUT)"
green "Gate 1 expects the exact medium marker"

heading "Test M4: COORDINATOR HOLD banner → Gate 8"
run_medium GH_PR_BODY="$MEDIUM_BODY
> ⛔ **COORDINATOR HOLD** — fix queued"
[ "$RC" -ne 0 ] || red "--auto-medium must refuse a held PR"
echo "$OUT" | grep -q "Gate 8" || red "refusal must name Gate 8 (output: $OUT)"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called on a held PR"
green "Gate 8 refuses a held PR"

heading "Test M5: only the worker's own APPROVE → Gate 9"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=deadbeef -->'
run_medium
[ "$RC" -ne 0 ] || red "a worker-only review must not satisfy Gate 9"
echo "$OUT" | grep -q "Gate 9" || red "refusal must name Gate 9 (output: $OUT)"
green "Gate 9 ignores the author's own review"

heading "Test M6: coordinator APPROVE on an older head → Gate 9"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=0ldc0de -->'
run_medium
[ "$RC" -ne 0 ] || red "an APPROVE for another commit must not satisfy Gate 9"
echo "$OUT" | grep -q "Gate 9" || red "refusal must name Gate 9 (output: $OUT)"
green "Gate 9 requires the review to be on the current head"

heading "Test M7: newer coordinator APPROVE_WITH_CAVEATS supersedes an APPROVE → Gate 9"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef -->' \
    '<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=deadbeef -->'
run_medium
[ "$RC" -ne 0 ] || red "caveats must not satisfy Gate 9"
echo "$OUT" | grep -q "Gate 9" || red "refusal must name Gate 9 (output: $OUT)"
green "Gate 9 wants a bare APPROVE, latest marker wins"

heading "Test M8: marker with no head= (pre-change review) → Gate 9"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator -->'
run_medium
[ "$RC" -ne 0 ] || red "a marker with no head= must not satisfy Gate 9"
green "Gate 9 fails closed on a marker that doesn't name its commit"

heading "Test M8b: APPROVE marker from an outside commenter → Gate 9"
ASSOC=NONE set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef -->'
run_medium
[ "$RC" -ne 0 ] || red "a marker from a non-collaborator must not satisfy Gate 9"
echo "$OUT" | grep -q "Gate 9" || red "refusal must name Gate 9 (output: $OUT)"
green "Gate 9 ignores markers from outside commenters"

heading "Test M9: coordinator APPROVE on head, CI green → merges pinned to the reviewed commit"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=deadbeef -->' \
    '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef -->'
run_medium
[ "$RC" -eq 0 ] || red "--auto-medium should merge once every gate passes (rc=$RC, output: $OUT)"
echo "$OUT" | grep -q "auto-medium gate 9" || red "Gate 9 should be reported as checked"
grep -q -- "pr merge 501 --squash --match-head-commit deadbeef" "$GH_LOG" \
    || red "merge was not pinned to the reviewed commit. gh log: $(cat "$GH_LOG")"
green "--auto-medium merges a reviewed 🟡 PR, pinned to the reviewed commit"

CAV='<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=deadbeef -->'
NB='<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=deadbeef caveats=nonblocking followup=900 -->'

heading "Test M10: non-blocking caveats + existing follow-up issue → merges, logs the branch"
set_reviews deadbeef "$CAV" "$NB"
rm -f "$EVENTS_LOG"
run_medium GH_ISSUES=900
[ "$RC" -eq 0 ] || red "non-blocking caveats with a real follow-up should pass Gate 9 (rc=$RC, output: $OUT)"
grep -q -- "pr merge 501 --squash --match-head-commit deadbeef" "$GH_LOG" \
    || red "merge was not pinned to the reviewed commit. gh log: $(cat "$GH_LOG")"
grep -q "merge.gate.*pr=501 gate=9-independent-review result=caveats-nonblocking followup=900.*action=proceed" "$EVENTS_LOG" \
    || red "merge.gate event for the caveats branch was not logged"
green "Gate 9 accepts recorded non-blocking caveats with a filed follow-up"

heading "Test M11: non-blocking caveats but no followup= → Gate 9"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=deadbeef caveats=nonblocking -->'
rm -f "$EVENTS_LOG"
run_medium GH_ISSUES=900
[ "$RC" -ne 0 ] || red "caveats without a follow-up must not satisfy Gate 9"
echo "$OUT" | grep -q "Gate 9" || red "refusal must name Gate 9 (output: $OUT)"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called without a follow-up"
grep -q "gate=9-independent-review result=refused.*action=refuse-auto-medium" "$EVENTS_LOG" \
    || red "merge.gate refusal event was not logged"
green "Gate 9 refuses caveats with no follow-up"

heading "Test M12: follow-up issue does not exist → Gate 9"
set_reviews deadbeef "$NB"
run_medium GH_ISSUES=
[ "$RC" -ne 0 ] || red "a follow-up that isn't a real issue must not satisfy Gate 9"
echo "$OUT" | grep -q "Gate 9" || red "refusal must name Gate 9 (output: $OUT)"
green "Gate 9 checks the follow-up issue exists"

heading "Test M12b: follow-up issue is closed → Gate 9"
set_reviews deadbeef "$NB"
rm -f "$EVENTS_LOG"
run_medium GH_ISSUES=900 GH_ISSUE_STATE=CLOSED
[ "$RC" -ne 0 ] || red "a closed follow-up must not satisfy Gate 9"
echo "$OUT" | grep -q "Gate 9" || red "refusal must name Gate 9 (output: $OUT)"
echo "$OUT" | grep -q "not OPEN" || red "refusal must give the reason (output: $OUT)"
grep -q "gate=9-independent-review result=refused.*followup_reason=not-open.*action=refuse-auto-medium" "$EVENTS_LOG" \
    || red "merge.gate refusal event lacks the reason. events: $(cat "$EVENTS_LOG" 2>/dev/null)"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called with a closed follow-up"
green "Gate 9 refuses a closed follow-up and logs the reason"

heading "Test M12c: follow-up issue does not reference the PR → Gate 9"
set_reviews deadbeef "$NB"
rm -f "$EVENTS_LOG"
run_medium GH_ISSUES=900 GH_ISSUE_BODY="Old issue; mentions #5010 and #50 only"
[ "$RC" -ne 0 ] || red "an unrelated follow-up must not satisfy Gate 9"
echo "$OUT" | grep -q "does not mention #501" || red "refusal must give the reason (output: $OUT)"
grep -q "gate=9-independent-review result=refused.*followup_reason=no-pr-reference.*action=refuse-auto-medium" "$EVENTS_LOG" \
    || red "merge.gate refusal event lacks the reason. events: $(cat "$EVENTS_LOG" 2>/dev/null)"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called with an unrelated follow-up"
green "Gate 9 refuses an unrelated follow-up and logs the reason"

heading "Test M12d: from-pr-N label without #N text → Gate 9 passes if OPEN, refused if CLOSED"
set_reviews deadbeef "$NB"
rm -f "$EVENTS_LOG"
run_medium GH_ISSUES=900 GH_ISSUE_BODY="Unrelated text" GH_ISSUE_LABELS="swarm-followup,from-pr-501" GH_ISSUE_STATE=CLOSED
[ "$RC" -ne 0 ] || red "a CLOSED from-pr-501 follow-up must not satisfy Gate 9"
echo "$OUT" | grep -q "not OPEN" || red "refusal must say not OPEN (output: $OUT)"
set_reviews deadbeef "$NB"
run_medium GH_ISSUES=900 GH_ISSUE_BODY="Unrelated text" GH_ISSUE_LABELS="swarm-followup,from-pr-501"
[ "$RC" -eq 0 ] || red "an OPEN from-pr-501 follow-up with no #501 text should pass Gate 9 (rc=$RC, output: $OUT)"
set_reviews deadbeef "$NB"
run_medium GH_ISSUES=900 GH_ISSUE_BODY="Unrelated text" GH_ISSUE_LABELS="from-pr-5010"
[ "$RC" -ne 0 ] || red "label from-pr-5010 must not match PR 501"
green "Gate 9 accepts an open from-pr-N-labelled follow-up, refuses closed or other-PR labels"

heading "Test M13: non-blocking caveats recorded on an older head → Gate 9"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=0ldc0de caveats=nonblocking followup=900 -->'
run_medium GH_ISSUES=900
[ "$RC" -ne 0 ] || red "non-blocking caveats on another commit must not satisfy Gate 9"
echo "$OUT" | grep -q "Gate 9" || red "refusal must name Gate 9 (output: $OUT)"
green "Gate 9 requires the caveats record to be on the current head"

heading "Test M14: worker-recorded non-blocking caveats → Gate 9"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=worker head=deadbeef caveats=nonblocking followup=900 -->'
run_medium GH_ISSUES=900
[ "$RC" -ne 0 ] || red "a worker's own caveats record must not satisfy Gate 9"
green "Gate 9 ignores a worker-recorded caveats marker"

heading "Test M15: newer BLOCK supersedes a non-blocking caveats record → Gate 9"
set_reviews deadbeef "$NB" '<!-- SWARM_SELF_REVIEW: BLOCK actor=operator head=deadbeef -->'
run_medium GH_ISSUES=900
[ "$RC" -ne 0 ] || red "a later BLOCK must win over a caveats record"
echo "$OUT" | grep -q "Gate 9" || red "refusal must name Gate 9 (output: $OUT)"
green "latest independent marker still wins"

heading "Test M16: APPROVE with excluded=2 → --auto-medium refused by Gate 10, plain merge allowed (#789)"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef excluded=2 -->'
run_medium
[ "$RC" -ne 0 ] || red "an APPROVE that excluded files must not auto-merge (output: $OUT)"
echo "$OUT" | grep -q "Gate 10" || red "refusal must name Gate 10 (output: $OUT)"
echo "$OUT" | grep -q "left out 2 file" || red "refusal must name the excluded count (output: $OUT)"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite Gate 10 refusal"
: > "$GH_LOG"
if OUT=$("$MERGE" 501 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "plain operator merge must still work (rc=$RC, output: $OUT)"
green "excluded>0 blocks unattended merge only"

heading "Test M17: excluded= carried on a non-blocking caveats marker → Gate 10"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=deadbeef caveats=nonblocking followup=900 excluded=1 -->'
run_medium GH_ISSUES=900
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "Gate 10" || red "caveats marker with excluded must hit Gate 10 (rc=$RC, output: $OUT)"
green "excluded survives --caveats-nonblocking"

heading "Test L1: --auto-low refused by Gate 10 on a worker marker with excluded; clean marker passes"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=deadbeef excluded=3 -->'
: > "$GH_LOG"
if OUT=$(GH_CHECKS_RC=0 "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "Gate 10" || red "--auto-low must hit Gate 10 (rc=$RC, output: $OUT)"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=deadbeef -->'
git -C "$CLONE" ls-remote --exit-code --heads origin fix/issue-501 >/dev/null 2>&1 || { git -C "$CLONE" checkout -q -B fix/issue-501 master; git -C "$CLONE" push -q origin fix/issue-501; }
: > "$GH_LOG"
if OUT=$(GH_CHECKS_RC=0 "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "--auto-low with a clean marker should merge (rc=$RC, output: $OUT)"
green "--auto-low honours Gate 10"

heading "Test M18: coordinator excluded=1 then a later clean worker marker on the same head → Gate 10 (#789)"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef excluded=1 -->' \
    '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=deadbeef -->'
run_medium
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "Gate 10" || red "a clean worker marker must not mask the coordinator's excluded=1 (rc=$RC, output: $OUT)"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite Gate 10 refusal"
green "Gate 10 also checks the marker Gate 9 trusts"

heading "Test M19: latest marker head=unknown excluded=1 after an older clean one → Gate 10 (#789)"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef -->' \
    '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=unknown excluded=1 -->'
run_medium
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "Gate 10" || red "head=unknown marker must win and refuse (rc=$RC, output: $OUT)"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=deadbeef -->' \
    '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=unknown excluded=1 -->'
: > "$GH_LOG"
if OUT=$(GH_CHECKS_RC=0 "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "Gate 10" || red "--auto-low: head=unknown marker must win (rc=$RC, output: $OUT)"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=deadbeef -->' \
    '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=deadbeef excluded=x -->'
if OUT=$(GH_CHECKS_RC=0 "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "unparseable" || red "unparseable latest marker must fail closed (rc=$RC, output: $OUT)"
green "latest marker always wins; unparseable fails closed"

heading "Test M20: a later trusted comment that quotes a marker in prose does not change Gate 10 (#833)"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef -->' \
    'Note: the old marker SWARM_SELF_REVIEW: BLOCK was superseded; see SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef excluded=4 above'
run_medium
echo "$OUT" | grep -q "Gate 10" && red "prose quoting a marker must not hit Gate 10 (rc=$RC, output: $OUT)"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=deadbeef -->' \
    'quoting SWARM_SELF_REVIEW: APPROVE actor=worker head=unknown excluded=1 in a note'
git -C "$CLONE" ls-remote --exit-code --heads origin fix/issue-501 >/dev/null 2>&1 || { git -C "$CLONE" checkout -q -B fix/issue-501 master; git -C "$CLONE" push -q origin fix/issue-501; }
: > "$GH_LOG"
if OUT=$(GH_CHECKS_RC=0 "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
echo "$OUT" | grep -q "Gate 10" && red "--auto-low: quoted marker must not hit Gate 10 (rc=$RC, output: $OUT)"
[ "$RC" -eq 0 ] || red "--auto-low with a clean marker plus a quoted one should merge (rc=$RC, output: $OUT)"
green "Gate 10 reads only '<!-- ' markers"

# ============================================================================
# --auto-high (#1011): every --auto-low gate with the high marker, Gate 8, plus
# Gate 11 (bare APPROVE on the exact head from two different named models) and
# Gate 12 (protected paths). Opt-in SWARM_AUTOMERGE_HIGH=1; policy can force off.
# ============================================================================
HIGH_BODY='<!-- BLIND_MERGE_RISK: high -->'
run_high() {   # run_high [env assignments...] — sets OUT/RC
    : > "$GH_LOG"
    if ! git -C "$CLONE" ls-remote --exit-code --heads origin fix/issue-501 >/dev/null 2>&1; then
        git -C "$CLONE" checkout -q -B fix/issue-501 master
        git -C "$CLONE" push -q origin fix/issue-501
    fi
    if OUT=$(env GH_CHECKS_RC=0 GH_PR_BODY="$HIGH_BODY" SWARM_AUTOMERGE_HIGH=1 "$@" "$MERGE" 501 --auto-high 2>&1); then RC=0; else RC=$?; fi
}
no_merge() { ! grep -q -- "pr merge" "$GH_LOG"; }
OPUS='<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef model=claude-opus-5-5 -->'
SONNET='<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef model=claude-sonnet-5-5 -->'

heading "Test H1: --auto-high refused unless SWARM_AUTOMERGE_HIGH=1"
set_reviews deadbeef "$OPUS" "$SONNET"
run_high SWARM_AUTOMERGE_HIGH=0
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "SWARM_AUTOMERGE_HIGH is not 1" && no_merge || red "--auto-high must refuse without the opt-in (rc=$RC, output: $OUT)"
green "--auto-high needs the per-project opt-in"

heading "Test H2: .swarm-policy.md forces it off even with the env on"
printf '# policy\nSWARM_AUTOMERGE_HIGH: off\n' > "$CLONE/.swarm-policy.md"
run_high
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "swarm-policy.md forces" && no_merge || red "policy force-off must refuse (rc=$RC, output: $OUT)"
printf '# policy\nSWARM_AUTOMERGE_HIGH: on\n' > "$CLONE/.swarm-policy.md"
run_high
[ "$RC" -eq 0 ] || red "a policy that does not say off must not block (rc=$RC, output: $OUT)"
rm -f "$CLONE/.swarm-policy.md"
green "policy off refuses; the other policy text does not"

heading "Test H3: only one model approved → Gate 11"
set_reviews deadbeef "$OPUS"
run_high
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 11" && no_merge || red "one model must not satisfy Gate 11 (rc=$RC, output: $OUT)"
set_reviews deadbeef "$OPUS" "$OPUS"
run_high
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 11" && no_merge || red "the same model twice must not satisfy Gate 11 (rc=$RC, output: $OUT)"
set_reviews deadbeef "$OPUS" '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef model=default -->'
run_high
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 11" && no_merge || red "model=default must not count as a second model (rc=$RC, output: $OUT)"
set_reviews deadbeef "$OPUS" '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef -->'
run_high
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 11" && no_merge || red "a marker with no model= must not count (rc=$RC, output: $OUT)"
set_reviews deadbeef "$OPUS" '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef model=opus -->'
run_high
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 11" && no_merge || red "opus and claude-opus-5-5 are one model, not two (rc=$RC, output: $OUT)"
set_reviews deadbeef "$OPUS" '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef model=Claude-Opus-5-5[1m] -->'
run_high
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 11" && no_merge || red "a [1m] / mixed-case spelling must normalise to the same model (rc=$RC, output: $OUT)"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=deadbeef model=opus -->' "$SONNET"
run_high
[ "$RC" -eq 0 ] || red "opus alias plus sonnet are two models and should pass Gate 11 (rc=$RC, output: $OUT)"
green "Gate 11 needs two different named models"
heading "Test H4: a caveat or a BLOCK from the second model → Gate 11"
set_reviews deadbeef "$OPUS" '<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=deadbeef model=claude-sonnet-5-5 -->'
run_high
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 11" && echo "$OUT" | grep -q "APPROVE_WITH_CAVEATS" && no_merge || red "a caveat must refuse (rc=$RC, output: $OUT)"
set_reviews deadbeef "$OPUS" "$SONNET" '<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=deadbeef caveats=nonblocking followup=900 model=claude-sonnet-5-5 -->'
run_high GH_ISSUES=900
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 11" && no_merge || red "non-blocking caveats must NOT be an escape hatch for high (rc=$RC, output: $OUT)"
set_reviews deadbeef "$OPUS" '<!-- SWARM_SELF_REVIEW: BLOCK actor=coordinator head=deadbeef model=claude-sonnet-5-5 -->'
run_high
[ "$RC" -ne 0 ] && no_merge || red "a BLOCK must refuse (rc=$RC, output: $OUT)"
set_reviews deadbeef "$OPUS" "$SONNET" '<!-- SWARM_SELF_REVIEW: BLOCK actor=coordinator head=deadbeef model=default -->'
run_high
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 11" && no_merge || red "a BLOCK from an unnamed-model review must still refuse (rc=$RC, output: $OUT)"
green "Gate 11 wants bare APPROVEs only; any non-APPROVE latest review refuses"

heading "Test H5: approvals for another commit, or from the worker only → Gate 11"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=cafef00d model=claude-opus-5-5 -->' \
    '<!-- SWARM_SELF_REVIEW: APPROVE actor=coordinator head=cafef00d model=claude-sonnet-5-5 -->'
run_high
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 11" && no_merge || red "reviews of an older head must not count (rc=$RC, output: $OUT)"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=deadbeef model=claude-opus-5-5 -->' \
    '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=deadbeef model=claude-sonnet-5-5 -->'
run_high
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 11" && no_merge || red "worker reviews must not count (rc=$RC, output: $OUT)"
ASSOC=NONE set_reviews deadbeef "$OPUS" "$SONNET"
run_high
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 11" && no_merge || red "reviews from an outside commenter must not count (rc=$RC, output: $OUT)"
green "Gate 11 needs independent, current-head, collaborator reviews"

set_reviews deadbeef "$OPUS" "$SONNET"

heading "Test H6: protected path in the diff → Gate 12"
for P in scripts/swarm-merge.sh scripts/_hold-label.sh prompts/coordinator-work.md .swarm-policy.md src/main/resources/application-secrets.yml app/AuthConfig.kt; do
    run_high GH_DIFF_NAMES=$'src/App.kt\n'"$P"
    [ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 12" && echo "$OUT" | grep -qF "$P" && no_merge || red "$P must be protected (rc=$RC, output: $OUT)"
done
# A rename lists only the new path in `gh pr diff --name-only`; the files API also gives the old one.
for OLD in scripts/swarm-merge.sh scripts/protected-paths.txt prompts/coordinator-work.md; do
    run_high GH_DIFF_NAMES=tmp/moved-guardrail GH_DIFF_PREV="$OLD"
    [ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 12" && echo "$OUT" | grep -qF "$OLD" && no_merge || red "a guardrail renamed away from $OLD must be protected (rc=$RC, output: $OUT)"
done
green "Gate 12 refuses the guardrail scripts, merge prompts, policy, secrets and auth, naming the path"
heading "Test H7: data-dropping migration → Gate 12; add-only migration passes it"
cat > "$TEST_DIR/drop.diff" <<'DIFF'
diff --git a/src/main/resources/db/migration/V9__x.sql b/src/main/resources/db/migration/V9__x.sql
--- /dev/null
+++ b/src/main/resources/db/migration/V9__x.sql
@@ -0,0 +1,2 @@
+ALTER TABLE t ADD COLUMN c int;
+DROP TABLE old_things;
DIFF
cat > "$TEST_DIR/add.diff" <<'DIFF'
diff --git a/src/main/resources/db/migration/V9__x.sql b/src/main/resources/db/migration/V9__x.sql
--- /dev/null
+++ b/src/main/resources/db/migration/V9__x.sql
@@ -0,0 +1,2 @@
+ALTER TABLE t ADD COLUMN c int;
+CREATE INDEX IF NOT EXISTS i ON t(c);
DIFF
run_high GH_DIFF_NAMES=src/main/resources/db/migration/V9__x.sql GH_DIFF_FILE="$TEST_DIR/drop.diff"
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 12" && echo "$OUT" | grep -qi "data-dropping" && no_merge || red "DROP TABLE migration must be protected (rc=$RC, output: $OUT)"
run_high GH_DIFF_NAMES=src/main/resources/db/migration/V9__x.sql GH_DIFF_FILE="$TEST_DIR/add.diff"
echo "$OUT" | grep -q "Gate 12" && [ "$RC" -ne 0 ] && red "an add-only migration must pass Gate 12 (rc=$RC, output: $OUT)"
printf 'diff --git a/prisma/migrations/20261119_x/migration.sql b/prisma/migrations/20261119_x/migration.sql\n--- /dev/null\n+++ b/prisma/migrations/20261119_x/migration.sql\n@@ -0,0 +1 @@\n+DROP TABLE "User";\n' > "$TEST_DIR/prisma.diff"
run_high GH_DIFF_NAMES=prisma/migrations/20261119_x/migration.sql GH_DIFF_FILE="$TEST_DIR/prisma.diff"
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 12" && no_merge || red "a nested Prisma migration with DROP must be protected (rc=$RC, output: $OUT)"
printf 'diff --git a/db/migrate/20261119_x.rb b/db/migrate/20261119_x.rb\n--- /dev/null\n+++ b/db/migrate/20261119_x.rb\n@@ -0,0 +1 @@\n+    drop_table :users\n' > "$TEST_DIR/rails.diff"
run_high GH_DIFF_NAMES=db/migrate/20261119_x.rb GH_DIFF_FILE="$TEST_DIR/rails.diff"
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 12" && no_merge || red "a Rails drop_table migration must be protected (rc=$RC, output: $OUT)"
for LB in src/main/resources/db/changelog/changes/0007-drop.yaml src/main/resources/db/changelog/db.changelog-master.yaml; do
  for LINE in "  - dropTable: {tableName: users}" "<dropTable tableName=\"users\"/>"; do
    printf 'diff --git a/%s b/%s\n--- /dev/null\n+++ b/%s\n@@ -0,0 +1 @@\n+%s\n' "$LB" "$LB" "$LB" "$LINE" > "$TEST_DIR/lb.diff"
    run_high GH_DIFF_NAMES="$LB" GH_DIFF_FILE="$TEST_DIR/lb.diff"
    [ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 12" && no_merge || red "a Liquibase dropTable in $LB must be protected (rc=$RC, output: $OUT)"
  done
done
for LINE in "delete from users where active = false;" "DELETE FROM users;" "TRUNCATE TABLE users;" "truncate users;"; do
    printf 'diff --git a/db/migration/V10__d.sql b/db/migration/V10__d.sql\n--- /dev/null\n+++ b/db/migration/V10__d.sql\n@@ -0,0 +1 @@\n+%s\n' "$LINE" > "$TEST_DIR/del.diff"
    run_high GH_DIFF_NAMES=db/migration/V10__d.sql GH_DIFF_FILE="$TEST_DIR/del.diff"
    [ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 12" && no_merge || red "raw SQL '$LINE' must be protected (rc=$RC, output: $OUT)"
done
for LINE in "  - delete: {tableName: users}" "- delete:" "<delete tableName=\"users\">" "<delete>" "{\"delete\": {\"tableName\": \"users\"}}" "  \"delete\": {" "{\"changeSet\": {\"changes\": [{\"delete\": {\"tableName\": \"users\"}}]}}"; do
    LB=src/main/resources/db/changelog/changes/0008-del.yaml
    printf 'diff --git a/%s b/%s\n--- /dev/null\n+++ b/%s\n@@ -0,0 +1 @@\n+%s\n' "$LB" "$LB" "$LB" "$LINE" > "$TEST_DIR/lbd.diff"
    run_high GH_DIFF_NAMES="$LB" GH_DIFF_FILE="$TEST_DIR/lbd.diff"
    [ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 12" && no_merge || red "Liquibase row delete '$LINE' must be protected (rc=$RC, output: $OUT)"
done
# an add-only Liquibase change with ON DELETE / deleteCascade is not a row delete
LB=src/main/resources/db/changelog/changes/0009-fk.yaml
printf 'diff --git a/%s b/%s\n--- /dev/null\n+++ b/%s\n@@ -0,0 +1 @@\n+      onDelete: CASCADE\n' "$LB" "$LB" "$LB" > "$TEST_DIR/fk.diff"
run_high GH_DIFF_NAMES="$LB" GH_DIFF_FILE="$TEST_DIR/fk.diff"
echo "$OUT" | grep -q "Gate 12" && [ "$RC" -ne 0 ] && red "onDelete: CASCADE is not a row delete (rc=$RC, output: $OUT)"
green "Gate 12 scans added migration lines for destructive SQL only"
heading "Test H8: protected-paths check errors → fails closed; project list extends the default"
run_high GH_DIFF_FAIL=1
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 12" && no_merge || red "an unreadable diff must refuse (rc=$RC, output: $OUT)"
printf 'path: ^src/billing/\n' > "$TEST_DIR/extra-paths.txt"
run_high GH_DIFF_NAMES=src/billing/Charge.kt PROTECTED_PATHS_EXTRA="$TEST_DIR/extra-paths.txt"
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 12" && no_merge || red "a project-extended path must be protected (rc=$RC, output: $OUT)"
green "Gate 12 fails closed and honours the project extension"

heading "Test H9: --auto-high on a medium-rated PR → Gate 1"
run_high GH_PR_BODY='<!-- BLIND_MERGE_RISK: medium -->'
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 1" && no_merge || red "--auto-high must refuse a non-high marker (rc=$RC, output: $OUT)"
run_high GH_PR_BODY=$'<!-- BLIND_MERGE_RISK: high -->\n> ⛔ **COORDINATOR HOLD** — reason'
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "auto-high Gate 8" && no_merge || red "--auto-high must refuse a held PR (rc=$RC, output: $OUT)"
run_high GH_CHECKS_RC=1
[ "$RC" -ne 0 ] && no_merge || red "--auto-high must refuse red CI (rc=$RC, output: $OUT)"
green "--auto-high keeps the --auto-low gates (rating, hold, CI)"

heading "Test H10: two clean APPROVEs from different models, clean diff, green CI → merges pinned to the head"
rm -f "$EVENTS_LOG"
run_high
[ "$RC" -eq 0 ] || red "--auto-high should merge (rc=$RC, output: $OUT)"
echo "$OUT" | grep -q "https://example.test/c/0" && echo "$OUT" | grep -q "https://example.test/c/1" || red "the output must carry both review links (output: $OUT)"
echo "$OUT" | grep -q "claude-opus-5-5" && echo "$OUT" | grep -q "claude-sonnet-5-5" || red "the output must name both models (output: $OUT)"
grep -q -- "pr merge 501 --squash --match-head-commit deadbeef" "$GH_LOG" || red "merge was not pinned to the reviewed commit. gh log: $(cat "$GH_LOG")"
grep -q "merge.gate.*pr=501 gate=11-two-model-review result=approve.*models=claude-opus-5-5,claude-sonnet-5-5" "$EVENTS_LOG" || red "merge.gate event for Gate 11 was not logged"
green "--auto-high merges a two-model-approved 🔴 PR with both review links"

heading "Test H11: a later BLOCK by one of the two models (latest per model wins) → Gate 11"
set_reviews deadbeef "$OPUS" "$SONNET" '<!-- SWARM_SELF_REVIEW: BLOCK actor=coordinator head=deadbeef model=claude-sonnet-5-5 -->'
run_high
[ "$RC" -ne 0 ] && no_merge || red "a later BLOCK from one model must refuse (rc=$RC, output: $OUT)"
set_reviews deadbeef '<!-- SWARM_SELF_REVIEW: BLOCK actor=coordinator head=deadbeef model=claude-sonnet-5-5 -->' "$OPUS" "$SONNET"
run_high
[ "$RC" -eq 0 ] || red "a model's later APPROVE supersedes its earlier BLOCK (rc=$RC, output: $OUT)"
green "latest review per model wins"

heading "Test R1: MERGE_ACCEPT_REBASED_GREEN=1 lets Gate 2 accept a rebased-green head without a new CI round (#1053)"
if ! git -C "$CLONE" ls-remote --exit-code --heads origin fix/issue-501 >/dev/null 2>&1; then
    git -C "$CLONE" checkout -q -B fix/issue-501 master
    git -C "$CLONE" push -q origin fix/issue-501
fi
FAKE_RG="$TEST_DIR/fake-rebased-green.sh"
cat > "$FAKE_RG" <<'FAKE'
#!/usr/bin/env bash
if [ "${FAKE_RG_MODE:-ok}" = ok ]; then
  echo "ci-rebased-green: green-head=cafef00d"; echo "ci-rebased-green: verified-head=deadbeef"; exit 0
fi
echo "ci-rebased-green: not applicable — fake" >&2; exit 1
FAKE
chmod +x "$FAKE_RG"
FAKE_RED_CIW="$TEST_DIR/fake-ci-wait-red.sh"
printf '#!/usr/bin/env bash\necho "ci-wait: fake red"\nexit 1\n' > "$FAKE_RED_CIW"; chmod +x "$FAKE_RED_CIW"
rm -f "$EVENTS_LOG"; : > "$GH_LOG"
if OUT=$(SWARM_MERGE_TEST_HOOKS=1 MERGE_ACCEPT_REBASED_GREEN=1 CI_REBASED_GREEN_SCRIPT="$FAKE_RG" CI_WAIT_SCRIPT="$FAKE_RED_CIW" "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "rebased-green accept should merge without running ci-wait (rc=$RC, output: $OUT)"
echo "$OUT" | grep -q "fake red" && red "ci-wait ran although the rebased-green shortcut accepted"
grep -q -- "pr merge 501 --squash --match-head-commit deadbeef" "$GH_LOG" || red "merge was not pinned to the accepted head. gh log: $(cat "$GH_LOG")"
grep -q "merge.gate.*pr=501 gate=2-ci-wait result=rebased-green" "$EVENTS_LOG" || red "merge.gate rebased-green event not logged"
green "rebased-green accepted at Gate 2, merge pinned to the current head"

heading "Test R2: shortcut declines → ci-wait decides; flag unset → shortcut never consulted"
git -C "$CLONE" checkout -q -B fix/issue-501 master 2>/dev/null; git -C "$CLONE" push -q -f origin fix/issue-501 2>/dev/null || true
: > "$GH_LOG"
if OUT=$(SWARM_MERGE_TEST_HOOKS=1 MERGE_ACCEPT_REBASED_GREEN=1 FAKE_RG_MODE=no CI_REBASED_GREEN_SCRIPT="$FAKE_RG" CI_WAIT_SCRIPT="$FAKE_RED_CIW" "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "declined shortcut + red ci-wait must refuse (output: $OUT)"
echo "$OUT" | grep -qi "gate 2" || red "refusal must name Gate 2 (output: $OUT)"
: > "$GH_LOG"
if OUT=$(SWARM_MERGE_TEST_HOOKS=1 CI_REBASED_GREEN_SCRIPT="$FAKE_RG" CI_WAIT_SCRIPT="$FAKE_RED_CIW" "$MERGE" 501 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "without MERGE_ACCEPT_REBASED_GREEN the shortcut must not apply (output: $OUT)"
grep -q "pr merge" "$GH_LOG" && red "merged despite red ci-wait and no opt-in"
green "decline and no-opt-in both fall through to ci-wait.sh"

heading "All coordinator-authorship shape tests passed"
green "Gates 0/1/2/3/4/5 refusal/pass/fail-closed, no-CI-configured pass-with-warning, --auto-low scoping vs plain merge, override-flag rejection"
echo ""
yellow "Run with KEEP=1 to leave $TEST_DIR for inspection."
