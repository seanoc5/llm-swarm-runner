#!/usr/bin/env bash
#
# test-merge-ci-gate.sh — scripts/merge-ci-gate.sh (failed-check gate) on its
# own, then wired into swarm-merge.sh (plain merge, the #3204 path) and
# worker-merge.sh. gh is a PATH stub driven by fixture files; no network.
#
#   A check that ran on the head and failed refuses (exit 1); SKIPPED,
#   NEUTRAL, a job cancelled before it started, and the swarm/worker liveness
#   status never count; a re-run that passes on the same head clears it; a
#   re-run still in progress does not. Old CI is never refused (#1053).
set -euo pipefail

green()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()     { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
heading() { printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$SCRIPT_DIR/.."
GATE="$ROOT/scripts/merge-ci-gate.sh"
[ -x "$GATE" ] || red "merge-ci-gate.sh not executable"
T=$(mktemp -d -t merge-ci-gate-XXXXXX)
trap '[ "${KEEP:-0}" = 1 ] || rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/s"

H=7d75ce97c9b89350587335c7a287ee4711cc8709      # #3204's real final head
# gh stub. State files in $T/s: rollup.json (the pr view answer), view-fails.
# Every call is logged.
cat > "$T/bin/gh" <<STUB
#!/usr/bin/env bash
S="$T/s"; echo "\$*" >> "\$S/gh.log"
case "\$*" in
  *"statusCheckRollup"*)
      [ -e "\$S/view-fails" ] && exit 1; cat "\$S/rollup.json"; exit 0 ;;
  "api repos/"*"/commits?"*)
      [ -e "\$S/api-fails" ] && exit 1
      a="\$*"; p="\${a#*path=}"; p="\${p%%&*}"; echo "\$*" >> "\$S/api.log"
      if grep -qxF "\$p" "\$S/base-changed" 2>/dev/null; then echo 1; else echo 0; fi; exit 0 ;;
  "api repos/"*"/actions/runs?"*)
      [ -e "\$S/runs-fail" ] && exit 1
      echo "\$*" >> "\$S/runs.log"
      a="\$*"; jq -r "\${a##*--jq }" "\$S/runs.json"; exit \$? ;;
  "pr update-branch"*) touch "\$S/updated"; exit 0 ;;
  "pr merge"*) touch "\$S/merged"; exit 0 ;;
esac
[ -n "\${GH_FALLBACK:-}" ] && exec "\$GH_FALLBACK" "\$@"
exit 0
STUB
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH"
NOW_ISO=2026-11-29T02:36:00Z                     # #3204 merged at 02:36:45Z
ago() { date -u -d "$NOW_ISO - $1 min" +%Y-%m-%dT%H:%M:%SZ; }

reset() { rm -f "$T/s"/*; }
# rollup <head> <entry-json>...  (entries are statusCheckRollup items)
rollup() { local h="$1"; shift; printf '%s\n' "$@" | jq -s --arg h "$h" '{headRefOid:$h, baseRefName:"master", statusCheckRollup:.}' > "$T/s/rollup.json"; }
run_() {  # name status conclusion startedAgoMin completedAgoMin
    jq -nc --arg n "$1" --arg s "$2" --arg c "$3" --arg st "$( [ -n "$4" ] && ago "$4" || true)" --arg ct "$( [ -n "$5" ] && ago "$5" || true)" \
      '{__typename:"CheckRun", workflowName:"CI", name:$n, status:$s, conclusion:(if $c=="" then null else $c end), startedAt:(if $st=="" then null else $st end), completedAt:(if $ct=="" then null else $ct end), detailsUrl:"https://example.invalid/\($n)"}'
}
ctx() { jq -nc --arg c "$1" --arg s "$2" --arg t "$(ago "$3")" '{__typename:"StatusContext", context:$c, state:$s, startedAt:$t, targetUrl:""}'; }

# rerun_ name status conclusion startedAgoMin completedAgoMin runid — a check of an Actions run
rerun_() { run_ "$1" "$2" "$3" "$4" "$5" | jq -c --arg u "https://github.com/o/r/actions/runs/$6/job/9" '.detailsUrl=$u'; }
# runs <id> <createdAgoMin>...  (the head's workflow runs, as the API lists them)
runs() { local a=(); while [ $# -gt 0 ]; do a+=("{\"id\":$1,\"created_at\":\"$(ago "$2")\"}"); shift 2; done
         printf '%s\n' "${a[@]}" | jq -s '{workflow_runs:.}' > "$T/s/runs.json"; }

# gate <want-rc> <desc> [args...]
gate() {
    local want="$1" desc="$2" rc=0; shift 2
    "$GATE" 3204 "$@" > "$T/out" 2>&1 || rc=$?
    [ "$rc" = "$want" ] || red "$desc: expected exit $want, got $rc. Output: $(cat "$T/out")"
    green "$desc"
}

heading "Failed checks on the current head"
reset; cp "$SCRIPT_DIR/fixtures/merge-ci-gate-pr3204.json" "$T/s/rollup.json"
gate 1 "#3204's real final-head rollup (Integration FAILURE among SKIPPED duplicates) → refused"
grep -q 'Integration (Testcontainers)' "$T/out" || red "refusal must name the failed check: $(cat "$T/out")"
grep -q 'gh run rerun' "$T/out" || red "refusal must say how to clear a flaky failure"
grep -q 'result=failed' "$T/out" || red "machine line missing"

reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 60 50)" "$(run_ Integ COMPLETED FAILURE 50 40)" "$(run_ Integ COMPLETED SUCCESS 30 20)"
gate 0 "flaky failure re-run on the same head and passed → cleared"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 60 50)" "$(run_ Integ COMPLETED FAILURE 50 40)" "$(run_ Integ IN_PROGRESS "" 30 "")"
gate 1 "re-run of the failed job still in progress → still refused"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 60 50)" "$(run_ Integ COMPLETED SUCCESS 50 40)" "$(run_ Integ COMPLETED FAILURE 30 20)"
gate 1 "a later attempt failed after an earlier pass → refused"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 60 50)" "$(run_ Integ COMPLETED CANCELLED 50 40)"
gate 1 "job cancelled after it started → refused"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 60 50)" "$(run_ Integ COMPLETED CANCELLED 50 40)" "$(run_ Fast COMPLETED SUCCESS 30 20)" "$(run_ Integ COMPLETED SKIPPED 30 30)"
gate 0 "cancelled run 1, run 2 skipped the same job (#1177) → pass"
grep -q "result=pass" "$T/out" || red "expected result=pass (#1177): $(cat "$T/out")"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 60 50)" "$(run_ Integ COMPLETED FAILURE 50 40)" "$(run_ Integ COMPLETED SKIPPED 30 30)"
gate 1 "real failure then a skipped re-run stays refused"
reset; rollup "$H" "$(run_ Integ COMPLETED CANCELLED 50 40)" "$(run_ Integ COMPLETED CANCELLED "" 30)"
gate 1 "cancelled then cancelled-before-start stays refused"
reset; rollup "$H" "$(run_ Integ COMPLETED FAILURE 60 50)" "$(run_ Integ COMPLETED SUCCESS 50 40)" "$(run_ Integ COMPLETED SKIPPED 30 30)"
gate 0 "failure, passing re-run, then skipped → pass"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 60 50)" "$(run_ Integ COMPLETED CANCELLED "" 40)" "$(run_ Other COMPLETED TIMED_OUT 45 41)"
gate 1 "TIMED_OUT → refused"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 60 50)" "$(run_ Integ COMPLETED CANCELLED "" 40)" "$(run_ Lint COMPLETED SKIPPED 59 59)" "$(run_ Doc COMPLETED NEUTRAL 58 57)"
gate 0 "SKIPPED, NEUTRAL and cancelled-before-start never count"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 60 50)" "$(ctx swarm/worker FAILURE 55)"
gate 0 "swarm/worker liveness status FAILURE is not CI (#536)"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 60 50)" "$(ctx ext/ci ERROR 55)"
gate 1 "a commit status ERROR → refused"

heading "Old CI is not refused (#1053)"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 1500 1440)"
gate 0 "passing CI that finished a day ago → pass (a clean rebase may merge on the last green)"
grep -q 'result=pass' "$T/out" || red "expected result=pass: $(cat "$T/out")"

heading "Stale CI (#1291): green run older than a CI-definition change on the base"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 1500 1440)"; echo ".github/workflows" > "$T/s/base-changed"
gate 1 "green run older than a workflow change on the base → refused"
grep -q 'result=stale-ci' "$T/out" || red "machine line must say stale-ci: $(cat "$T/out")"
grep -q 'CI is older than the current checks' "$T/out" || red "refusal must tell how to fix: $(cat "$T/out")"
gate 0 "same, with --allow-stale-ci (human override) → allowed" --allow-stale-ci
grep -q 'allowed by --allow-stale-ci' "$T/out" || red "override must be announced"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 1500 1440)"; : > "$T/s/base-changed"
gate 0 "green run older than an ordinary code change (no CI path touched) → allowed (#1053)"
grep -q 'result=pass' "$T/out" || red "expected result=pass: $(cat "$T/out")"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 1500 1440)"; echo "scripts/ci" > "$T/s/base-changed"
gate 0 "scripts/ci changed but it is not a configured path → allowed"
MERGE_CI_GATE_CI_PATHS=".github/workflows scripts/ci" gate 1 "configured extra path scripts/ci changed → refused"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 1500 1440)"; touch "$T/s/api-fails"
gate 4 "base-branch lookup fails → fail closed"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 1500 1440)"; echo ".github/workflows" > "$T/s/base-changed"
gate 1 "since= check setup" ; grep -q 'since=' "$T/s/api.log" || red "the since= filter must be passed to the commits lookup"

heading "Stale CI (#1291): re-runs, pending checks, unreadable times"
reset; rollup "$H" "$(rerun_ Fast COMPLETED SUCCESS 20 10 555)"; runs 555 1500; echo ".github/workflows" > "$T/s/base-changed"
gate 1 "re-run of an old run (fresh start, old run created_at) → still refused"
grep -q 'result=stale-ci' "$T/out" || red "re-run must read as stale-ci: $(cat "$T/out")"
reset; rollup "$H" "$(rerun_ Fast COMPLETED SUCCESS 20 10 555)"; runs 555 1500
gate 0 "re-run of an old run, no CI-path change → allowed (#1053)"
reset; rollup "$H" "$(rerun_ Fast COMPLETED SUCCESS 1500 1490 555)" "$(rerun_ Integ IN_PROGRESS "" 5 "" 556)"; runs 555 1500 556 5; echo ".github/workflows" > "$T/s/base-changed"
gate 1 "pending check plus an old passed check, workflow changed → refused"
grep -q 'result=stale-ci' "$T/out" || red "pending+stale must read as stale-ci: $(cat "$T/out")"
reset; rollup "$H" "$(rerun_ Fast COMPLETED SUCCESS 1500 1490 555)" "$(rerun_ Integ IN_PROGRESS "" 5 "" 556)"; runs 555 1500 556 5
gate 0 "pending check plus an old passed check, no CI-path change → pending, allowed"
grep -q 'result=pending' "$T/out" || red "expected result=pending: $(cat "$T/out")"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS "" "")"
gate 4 "passed but no readable time → fail closed"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS "" "")" "$(jq -nc '{__typename:"StatusContext", context:"swarm/worker", state:"SUCCESS", startedAt:"0001-01-01T00:00:00Z", targetUrl:""}')"
gate 4 "swarm/worker status is not CI, so it cannot supply a time → fail closed"
reset; rollup "$H" "$(rerun_ Fast COMPLETED SUCCESS 20 10 555)"; runs 999 1500
gate 4 "passing run missing from the head's run list → fail closed"
reset; rollup "$H" "$(rerun_ Fast COMPLETED SUCCESS 20 10 555)"; touch "$T/s/runs-fail"
gate 4 "run list lookup fails → fail closed"
reset; rollup "$H" "$(ctx ext/ci SUCCESS 1500)"; echo ".github/workflows" > "$T/s/base-changed"
gate 1 "non-Actions check keeps its own start time → refused when old"

heading "Edge cases"
reset; rollup "$H"
gate 0 "no CI ran on the head at all → no-ci (nothing failed)"
grep -q 'result=no-ci' "$T/out" || red "expected result=no-ci"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 40 30)" "$(run_ Integ QUEUED "" "" "")"
gate 0 "CI still running, nothing failed → pending, not refused"
reset; touch "$T/s/view-fails"
gate 4 "unreadable PR → fail closed"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 40 30)"
gate 4 "--head that is not the current head → refused" --head abcdef1
gate 0 "--head matching the current head → checked" --head 7d75ce9

# ---------------------------------------------------------------------------
heading "swarm-merge.sh runs the gate on a plain merge (the #3204 path)"
REPO="$T/main/proj"; mkdir -p "$REPO"
git -C "$REPO" init -q -b master
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git clone -q --bare "$REPO" "$T/origin.git"
git -C "$REPO" remote add origin "$T/origin.git"
git -C "$REPO" push -q origin master:fix/issue-3195
cat > "$T/gh-pr" <<STUB
#!/usr/bin/env bash
case "\$*" in
  "api repos/{owner}/{repo}/issues/3204"*) echo true ;;
  "pr view 3204 --json headRefOid --jq .headRefOid") echo $H ;;
  "pr view 3204 --json labels") echo '{"labels":[]}' ;;
  "pr view 3204 --json state,headRefOid") echo '{"state":"OPEN","headRefOid":"$H"}' ;;
  "pr view 3204 --json comments"*) echo '' ;;
  "pr view 3204"*) printf '{"state":"OPEN","mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefName":"fix/issue-3195","title":"t","closingIssuesReferences":[],"body":"b","isDraft":false,"reviewDecision":"","baseRefName":"master","headRefOid":"$H","labels":[]}\n' ;;
  "pr list"*) echo "[]" ;;
esac
exit 0
STUB
chmod +x "$T/gh-pr"
export GH_FALLBACK="$T/gh-pr" MIGRATION_GATE=0 COORD_ACTIONS_LOCK="$T/coord.lock" SWARM_WORKTREE_GROUPING=flat
unset SWARM_MERGE_TEST_HOOKS MERGE_CI_GATE_SCRIPT
sm() { local rc=0; (cd "$REPO" && timeout 60 "$ROOT/scripts/swarm-merge.sh" 3204 --no-kill "$@") > "$T/sm.out" 2>&1 || rc=$?; echo "$rc"; }

reset; cp "$SCRIPT_DIR/fixtures/merge-ci-gate-pr3204.json" "$T/s/rollup.json"; rm -f "$REPO/.swarm/events.log"
rc=$(sm); [ "$rc" = 1 ] || red "plain merge of #3204's head: expected exit 1, got $rc: $(cat "$T/sm.out")"
[ ! -e "$T/s/merged" ] || red "gh pr merge ran despite the failed Integration check"
grep -q 'Gate 13 (failed check)' "$T/sm.out" || red "refusal must name Gate 13: $(cat "$T/sm.out")"
grep -q 'merge.gate.*gate=13-failed-check result=refused' "$REPO/.swarm/events.log" || red "no merge.gate refusal event: $(cat "$REPO/.swarm/events.log")"
green "plain swarm-merge.sh refuses #3204's red head, logs merge.gate, merges nothing"

reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 40 30)"
rc=$(sm); [ "$rc" = 0 ] || red "fresh green: expected exit 0, got $rc: $(cat "$T/sm.out")"
[ -e "$T/s/merged" ] || red "green CI did not merge"
[ ! -e "$T/s/updated" ] || red "a green merge must not touch the branch"
green "green CI → merged"

reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 1500 1440)"; echo ".github/workflows" > "$T/s/base-changed"; rm -f "$REPO/.swarm/events.log"
rc=$(sm); [ "$rc" = 1 ] || red "stale CI plain merge: expected exit 1, got $rc: $(cat "$T/sm.out")"
[ ! -e "$T/s/merged" ] || red "merged on stale CI"
grep -q 'Gate 13 (stale CI)' "$T/sm.out" || red "refusal must name stale CI: $(cat "$T/sm.out")"
grep -q 'gate=13-stale-ci result=refused' "$REPO/.swarm/events.log" || red "no stale-ci event"
green "swarm-merge refuses stale CI and logs it"
rc=$(sm --override-stale-ci); [ "$rc" = 0 ] || red "--override-stale-ci: expected exit 0, got $rc: $(cat "$T/sm.out")"
[ -e "$T/s/merged" ] || red "override did not merge"
green "swarm-merge --override-stale-ci merges"
rc=$(sm --auto-low --override-stale-ci); [ "$rc" = 2 ] || red "auto + override must be a usage error, got $rc"
green "--auto-low may not combine with --override-stale-ci"

# ---------------------------------------------------------------------------
heading "worker-merge.sh runs the gate after its CI wait"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/ok"; chmod +x "$T/ok"
cat > "$T/gh-wm" <<STUB
#!/usr/bin/env bash
case "\$*" in
  *"--json state "*) echo OPEN ;; *"--json isDraft "*) echo false ;; *"--json mergeable "*) echo MERGEABLE ;;
  *"--json baseRefName "*) echo master ;; *"--json headRefOid "*) echo $H ;;
  *"--json body "*) printf '<!-- BLIND_MERGE_RISK: high -->\n' ;; *"--json comments "*) echo APPROVE ;;
  *"--json labels "*) echo "" ;; "repo view"*) echo master ;;
esac
exit 0
STUB
chmod +x "$T/gh-wm"
wm() { local rc=0; (cd "$REPO" && GH_FALLBACK="$T/gh-wm" CI_WAIT_SCRIPT="$T/ok" MIGRATION_CHECK_SCRIPT="$T/ok" "$ROOT/scripts/worker-merge.sh" 3204 --expect-head 7d75ce9) > "$T/wm.out" 2>&1 || rc=$?; echo "$rc"; }
reset; cp "$SCRIPT_DIR/fixtures/merge-ci-gate-pr3204.json" "$T/s/rollup.json"
rc=$(wm); [ "$rc" = 2 ] || red "worker-merge on #3204's red head: expected exit 2, got $rc: $(cat "$T/wm.out")"
[ ! -e "$T/s/merged" ] || red "worker-merge merged a red head"
green "worker-merge refuses a failed check (exit 2)"
reset; rollup "$H" "$(run_ Fast COMPLETED SUCCESS 1500 1440)"
rc=$(wm); [ "$rc" = 0 ] || red "worker-merge on day-old green: expected exit 0, got $rc: $(cat "$T/wm.out")"
[ -e "$T/s/merged" ] || red "worker-merge green did not merge"
green "worker-merge merges green CI, however old"
reset; cp "$SCRIPT_DIR/fixtures/merge-ci-gate-pr3204.json" "$T/s/rollup.json"
rc=0; (cd "$REPO" && GH_FALLBACK="$T/gh-wm" CI_WAIT_SCRIPT="$T/ok" MIGRATION_CHECK_SCRIPT="$T/ok" MERGE_CI_GATE_SCRIPT="$T/ok" "$ROOT/scripts/worker-merge.sh" 3204 --expect-head 7d75ce9) > "$T/wm.out" 2>&1 || rc=$?
[ "$rc" = 2 ] || red "MERGE_CI_GATE_SCRIPT without SWARM_MERGE_TEST_HOOKS=1 must be ignored (rc=$rc)"
green "worker-merge ignores a MERGE_CI_GATE_SCRIPT stub without SWARM_MERGE_TEST_HOOKS=1"

echo
green "all merge-ci-gate tests passed"
