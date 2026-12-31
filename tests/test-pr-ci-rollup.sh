#!/usr/bin/env bash
#
# test-pr-ci-rollup.sh — unit test for coordinator-watch.sh's pr_ci_state
# jq filter (issue #650): a check that was CANCELLED because a newer run
# for the same name superseded it (concurrency, rerun) must not flip the
# combined CI state to "fail" once that newer run has passed.
#
# Extracts the real --jq program out of coordinator-watch.sh (the block
# between "--jq 'def ci:" and the .[] | "\(.number)..." projection line)
# and runs it directly against crafted `gh pr list
# --json number,body,statusCheckRollup` fixtures, so this test fails if
# the source filter drifts without this test being updated too.
set -euo pipefail

green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WATCH="$SCRIPT_DIR/../scripts/coordinator-watch.sh"
[ -f "$WATCH" ] || red "coordinator-watch.sh not found: $WATCH"

# shellcheck source=../scripts/_ci-fallback.sh
. "$SCRIPT_DIR/../scripts/_ci-fallback.sh"
# The watcher passes the shared ci_real def (CI_ROLLUP_DROP_LIVENESS_JQ, #536)
# glued in front of its own filter; rebuild the same program here.
# issue #1210: the `def ci` reducer lives in pr_ci_jq (shared with the per-PR
# mirror-mode read); the row-building tail is still inline in pr_open_details_load.
eval "$(sed -n '/^pr_ci_jq() {/,/^}/p' "$WATCH")"
TAIL="$(sed -n "/^ *\.\[\] | \"\\\\(\.number)/p" "$WATCH" | sed "s/^ *//; s/' 2>\/dev\/null)\$//" | sed -n 1p)"
[ -z "$TAIL" ] || FILTER="$CI_ROLLUP_DROP_LIVENESS_JQ$(pr_ci_jq)"$'\n'"$TAIL"
[ -n "$FILTER" ] || red "could not extract the ci jq filter from $WATCH"

run_case() {
    local label="$1" json="$2" expect="$3" got
    got="$(printf '%s' "$json" | jq -r "$FILTER" | cut -f4)"
    [ "$got" = "$expect" ] || red "$label: expected ci=$expect, got ci=$got"
    green "$label -> ci=$got"
}

# Issue #650's exact scenario: a Fast run cancelled (superseded by
# concurrency) sitting next to a later, successful Fast run for the same
# workflow+name, plus an unrelated clean Integration check.
run_case "cancelled-then-pass (superseded run)" '[{
  "number": 1458, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-10-19T23:20:00Z","completedAt":"2026-10-19T23:24:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-10-19T23:25:00Z","completedAt":"2026-10-19T23:30:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Integration","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-10-19T23:25:00Z","completedAt":"2026-10-19T23:31:00Z"}
  ]
}]' "pass"

# A check whose NEWEST run really is cancelled must still fail.
run_case "pass-then-cancelled (genuinely cancelled)" '[{
  "number": 1459, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-10-19T23:20:00Z","completedAt":"2026-10-19T23:24:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-10-19T23:25:00Z","completedAt":"2026-10-19T23:30:00Z"}
  ]
}]' "fail"

# A genuine failure elsewhere in the rollup still fails, unaffected by
# the collapse.
run_case "unrelated real failure" '[{
  "number": 1460, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-10-19T23:20:00Z","completedAt":"2026-10-19T23:24:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Lint","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-10-19T23:20:00Z","completedAt":"2026-10-19T23:24:00Z"}
  ]
}]' "fail"

# A still-running check (no completedAt yet) is pending, not swallowed by
# the collapse.
run_case "in-progress check" '[{
  "number": 1461, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-10-19T23:20:00Z","completedAt":"2026-10-19T23:24:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Integration","status":"IN_PROGRESS","conclusion":null,"startedAt":"2026-10-19T23:25:00Z"}
  ]
}]' "pending"

# No checks reported at all.
run_case "no checks" '[{"number": 1462, "body": "", "statusCheckRollup": []}]' "none"

green "all pr_ci_state rollup-collapse cases passed"

# issue #536: the swarm/worker liveness commit status (a StatusContext) is not CI.
run_case "green CI + pending swarm/worker status" '[{
  "number": 1, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-10-19T23:25:00Z","completedAt":"2026-10-19T23:30:00Z"},
    {"__typename":"StatusContext","context":"swarm/worker","state":"PENDING","startedAt":"2026-10-19T23:31:00Z"}
  ]
}]' "pass"
run_case "green CI + failed swarm/worker status" '[{
  "number": 1, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-10-19T23:25:00Z","completedAt":"2026-10-19T23:30:00Z"},
    {"__typename":"StatusContext","context":"swarm/worker","state":"FAILURE","startedAt":"2026-10-19T23:31:00Z"}
  ]
}]' "pass"
run_case "only the swarm/worker status -> none (no CI)" '[{
  "number": 1, "body": "",
  "statusCheckRollup": [{"__typename":"StatusContext","context":"swarm/worker","state":"PENDING"}]
}]' "none"

# issue #1038: a label-event run concluded SKIPPED on every job while the real
# run is still queued: never "pass" (no tests ran).
run_case "all jobs skipped (label-event run) + swarm/worker pass -> none" '[{
  "number": 2815, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Detect","status":"COMPLETED","conclusion":"SKIPPED","startedAt":"2026-11-21T17:20:00Z","completedAt":"2026-11-21T17:20:01Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SKIPPED","startedAt":"2026-11-21T17:20:00Z","completedAt":"2026-11-21T17:20:01Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Integration","status":"COMPLETED","conclusion":"SKIPPED","startedAt":"2026-11-21T17:20:00Z","completedAt":"2026-11-21T17:20:01Z"},
    {"__typename":"StatusContext","context":"swarm/worker","state":"SUCCESS"}
  ]
}]' "none"
# Same shape, but the queued real run's jobs are visible: newer skipped entries
# must not hide them.
run_case "skipped run newer than a queued run of the same check -> pending" '[{
  "number": 2815, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"QUEUED","conclusion":null,"startedAt":"2026-11-21T17:10:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SKIPPED","startedAt":"2026-11-21T17:20:00Z","completedAt":"2026-11-21T17:20:01Z"}
  ]
}]' "pending"
# A job skipped by design next to a passing one still passes.
run_case "one skipped job + one success -> pass" '[{
  "number": 1, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-21T17:20:00Z","completedAt":"2026-11-21T17:25:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Integration","status":"COMPLETED","conclusion":"SKIPPED","startedAt":"2026-11-21T17:20:00Z","completedAt":"2026-11-21T17:20:01Z"}
  ]
}]' "pass"
# Review caveat (#1039): an older CANCELLED real run next to a newer SKIPPED
# label-event run reads "fail" (not green). Deliberately the safe direction: it
# withholds the ready-to-merge note until a real run reports.
run_case "cancelled real run + newer skipped run -> fail (safe, never pass)" '[{
  "number": 1, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://github.com/o/r/actions/runs/100/job/1","startedAt":"2026-11-21T17:10:00Z","completedAt":"2026-11-21T17:15:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SKIPPED","detailsUrl":"https://github.com/o/r/actions/runs/200/job/2","startedAt":"2026-11-21T17:20:00Z","completedAt":"2026-11-21T17:20:01Z"}
  ]
}]' "fail"
# Issue #1347 review: same hole with another passing check beside it. A skipped newer
# run must not supersede the cancelled one, so the rollup stays fail, never pass.
run_case "cancelled Fast (run 100) + skipped Fast (run 200) + other SUCCESS -> fail" '[{
  "number": 1, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://github.com/o/r/actions/runs/100/job/1","startedAt":"2026-11-21T17:10:00Z","completedAt":"2026-11-21T17:15:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SKIPPED","detailsUrl":"https://github.com/o/r/actions/runs/200/job/2","startedAt":"2026-11-21T17:20:00Z","completedAt":"2026-11-21T17:20:01Z"},
    {"__typename":"CheckRun","workflowName":"Lint","name":"lint","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://github.com/o/r/actions/runs/300/job/3","startedAt":"2026-11-21T17:10:00Z","completedAt":"2026-11-21T17:11:00Z"}
  ]
}]' "fail"
# Mixed: the newer run has one SKIPPED row and one queued row. The queued row is a
# real newer run, so the cancelled row is superseded and the rollup is pending.
run_case "cancelled run + newer run with one skipped row and one queued row -> pending" '[{
  "number": 1, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://github.com/o/r/actions/runs/100/job/1","startedAt":"2026-11-21T17:10:00Z","completedAt":"2026-11-21T17:15:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Label","status":"COMPLETED","conclusion":"SKIPPED","detailsUrl":"https://github.com/o/r/actions/runs/200/job/2","startedAt":"2026-11-21T17:20:00Z","completedAt":"2026-11-21T17:20:01Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Slow","status":"QUEUED","conclusion":"","detailsUrl":"https://github.com/o/r/actions/runs/200/job/3","startedAt":"2026-11-21T17:20:00Z","completedAt":"0001-01-01T00:00:00Z"}
  ]
}]' "pending"
# Issue #1187: GitHub reports completedAt as the zero time on a run that has not
# finished. A cancelled run superseded by a queued/running one for the same check
# must read pending, not fail (the queued row's zero completedAt used to sort oldest).
run_case "cancelled run + newer queued run (zero completedAt) -> pending" '[{
  "number": 4295, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"pr","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-12-11T10:00:00Z","completedAt":"2026-12-11T10:00:05Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"pr","status":"QUEUED","conclusion":"","startedAt":"2026-12-11T10:00:04Z","completedAt":"0001-01-01T00:00:00Z"}
  ]
}]' "pending"
run_case "real failure with no newer run still -> fail" '[{
  "number": 4295, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"pr","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-12-11T10:00:00Z","completedAt":"2026-12-11T10:05:00Z"}
  ]
}]' "fail"
# Issue #1347: run 1 (id 100) was cancelled as superseded, all rows including the
# dependent "db" job; run 2 (id 200) is queued and has no "db" row yet. The cancelled
# db row is superseded by the newer run of the same workflow: pending, never fail.
run_case "cancelled older run + newer run with no row for that job yet -> pending" '[{
  "number": 4983, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"detect","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://github.com/o/r/actions/runs/100/job/1","startedAt":"2026-12-31T01:00:00Z","completedAt":"2026-12-31T01:00:05Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"db","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://github.com/o/r/actions/runs/100/job/2","startedAt":"2026-12-31T01:00:06Z","completedAt":"2026-12-31T01:00:07Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"detect","status":"QUEUED","conclusion":"","detailsUrl":"https://github.com/o/r/actions/runs/200/job/3","startedAt":"2026-12-31T01:05:00Z","completedAt":"0001-01-01T00:00:00Z"}
  ]
}]' "pending"
# Same shape, but the newest run really failed: exactly the real failure still reads fail.
run_case "newer run really failed beside a superseded cancelled db row -> fail" '[{
  "number": 4983, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"db","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://github.com/o/r/actions/runs/100/job/2","startedAt":"2026-12-31T01:00:06Z","completedAt":"2026-12-31T01:00:07Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"unit","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/o/r/actions/runs/200/job/3","startedAt":"2026-12-31T01:05:00Z","completedAt":"2026-12-31T01:06:00Z"}
  ]
}]' "fail"
# A cancelled row in the NEWEST run is still a real (cancelled) state: fail.
run_case "cancelled row in the newest run only -> fail" '[{
  "number": 4983, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"db","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://github.com/o/r/actions/runs/200/job/2","startedAt":"2026-12-31T01:00:06Z","completedAt":"2026-12-31T01:00:07Z"}
  ]
}]' "fail"
# Issue #1347 review round 2: the newest real run decides whether a cancelled row is superseded.
run_case "cancelled Fast + newer run finished Slow, no Fast row -> fail" '[{
  "number": 1, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://github.com/o/r/actions/runs/100/job/1","startedAt":"2026-12-31T01:00:00Z","completedAt":"2026-12-31T01:10:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Slow","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://github.com/o/r/actions/runs/200/job/2","startedAt":"2026-12-31T01:00:00Z","completedAt":"2026-12-31T01:10:00Z"}
  ]
}]' "fail"
run_case "cancelled Fast + newer run Slow SUCCESS and Fast SKIPPED -> fail" '[{
  "number": 1, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://github.com/o/r/actions/runs/100/job/1","startedAt":"2026-12-31T01:00:00Z","completedAt":"2026-12-31T01:10:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Slow","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://github.com/o/r/actions/runs/200/job/2","startedAt":"2026-12-31T01:00:00Z","completedAt":"2026-12-31T01:10:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SKIPPED","detailsUrl":"https://github.com/o/r/actions/runs/200/job/3","startedAt":"2026-12-31T01:00:00Z","completedAt":"2026-12-31T01:10:00Z"}
  ]
}]' "fail"
run_case "cancelled Fast + newer run Slow queued, no Fast row -> pending" '[{
  "number": 1, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://github.com/o/r/actions/runs/100/job/1","startedAt":"2026-12-31T01:00:00Z","completedAt":"2026-12-31T01:10:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Slow","status":"QUEUED","conclusion":"","detailsUrl":"https://github.com/o/r/actions/runs/200/job/2","startedAt":"2026-12-31T01:00:00Z","completedAt":"2026-12-31T01:10:00Z"}
  ]
}]' "pending"
run_case "cancelled Fast + newer run Fast and Slow both SUCCESS -> pass" '[{
  "number": 1, "body": "",
  "statusCheckRollup": [
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"CANCELLED","detailsUrl":"https://github.com/o/r/actions/runs/100/job/1","startedAt":"2026-12-31T01:00:00Z","completedAt":"2026-12-31T01:10:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Slow","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://github.com/o/r/actions/runs/200/job/2","startedAt":"2026-12-31T01:00:00Z","completedAt":"2026-12-31T01:10:00Z"},
    {"__typename":"CheckRun","workflowName":"CI","name":"Fast","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://github.com/o/r/actions/runs/200/job/3","startedAt":"2026-12-31T01:00:00Z","completedAt":"2026-12-31T01:10:00Z"}
  ]
}]' "pass"
