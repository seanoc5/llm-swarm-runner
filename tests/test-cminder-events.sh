#!/usr/bin/env bash
# test-cminder-events.sh — issue #862: scripts/cminder-events.sh mirrors coord-inbox
# items and worker outcomes to corpusminder's swarm-events endpoint. curl is a stub
# on PATH that logs each call (no network). Covers:
#   - CMINDER_EVENTS=0 (default) or backend=file: zero calls, nothing written
#   - an inbox item posts once (a second sweep makes no call), eventKey = file name
#   - a worker outcome JSON posts once, with its issue and PR
#   - a 500 spools the body, the next sweep retries it, then it never posts again
#   - secret-looking lines never reach the body or the spool
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"  # #1130
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EV="$ROOT/scripts/cminder-events.sh"
T="$(mktemp -d -t cminder-events-XXXXXX)"
trap 'rm -rf "$T"' EXIT
[ -n "${KEEP:-}" ] && trap - EXIT

mkdir -p "$T/sandbox" "$T/bin" "$T/home"
: > "$T/sandbox/.env.example"
export LLM_SWARM_DIR="$T/sandbox" HOME="$T/home"
unset NEEDS_YOU_BACKEND CMINDER_URL CMINDER_API_KEY CMINDER_FORUM_ID CMINDER_EVENTS WORKSPACE COORD_INBOX_DIR

# curl stub: logs "<args>" then the body file's JSON on the next line; STATUS_FILE
# holds "ok" or "fail" so a test can flip the endpoint between sweeps.
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
body=""; prev=""
for a in "$@"; do [ "$prev" = "--data-binary" ] && body="${a#@}"; prev="$a"; done
printf '%s\n' "$*" >> "$CALLS"
[ -n "$body" ] && cat "$body" >> "$BODIES" && echo >> "$BODIES"
case "$(cat "$STATUS_FILE")" in
    fail) printf 500 ;;
    reject) printf 422 ;;
    unauth) printf 404 ;;
    *) printf 200 ;;
esac
exit 0
STUB
chmod +x "$T/bin/curl"
export PATH="$T/bin:$PATH" CALLS="$T/calls.log" BODIES="$T/bodies.log" STATUS_FILE="$T/status"
echo ok > "$STATUS_FILE"
calls() { [ -f "$CALLS" ] && wc -l < "$CALLS" | tr -d ' ' || echo 0; }

# A real repo with one registered worker worktree, plus a sibling swarm's worktree
# in the same parent folder that is NOT ours and must never be mirrored.
P="$T/ws/proj"; mkdir -p "$P"
git -C "$P" init -q -b main && git -C "$P" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$P" worktree add -q "$T/ws/wt-issue-7" -b iss-7
mkdir -p "$P/.swarm/coord-inbox" "$T/ws/wt-issue-7/.swarm/tasks/done"
mkdir -p "$T/ws/other/.swarm" "$T/ws/wt-issue-8/.swarm/tasks/done"
git -C "$T/ws/other" init -q -b main && git -C "$T/ws/other" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$T/ws/other" worktree add -q "$T/ws/wt-issue-8" -b iss-8 2>/dev/null || true
printf '{"task_id":"foreign-8","pr":999,"issue":8}\n' > "$T/ws/wt-issue-8/.swarm/tasks/done/foreign-8.ok.json"
printf 'Idle capacity: 2 slots open for project proj.\nIssue #123 waits on PR #456.\napi_key = hunter2hunter2\nnotes: ghp_abcdefghijklmnopqrstuvwxyz0123456789\nlast line\n' \
    > "$P/.swarm/coord-inbox/20261117T010000Z-idle_capacity-111-222.md"
printf '{"task_id":"20261117-000000-7","state":"ready-for-review","pr":555,"issue":7,"note":"opened PR","token":"abc123"}\n' \
    > "$T/ws/wt-issue-7/.swarm/tasks/done/20261117-000000-7.ok.json"

# ── default: off ─────────────────────────────────────────────────────────────
"$EV" sweep --project "$P"
check "CMINDER_EVENTS unset: zero calls" "0" "$(calls)"
check "CMINDER_EVENTS unset: no spool created" "no" "$([ -d "$P/.swarm/cminder-events-spool" ] && echo yes || echo no)"
export NEEDS_YOU_BACKEND=corpusminder CMINDER_URL=http://cm.test CMINDER_API_KEY=test-api-key-0001 CMINDER_FORUM_ID=9
CMINDER_EVENTS=0 "$EV" sweep --project "$P"
check "CMINDER_EVENTS=0: zero calls" "0" "$(calls)"
NEEDS_YOU_BACKEND=file CMINDER_EVENTS=1 "$EV" sweep --project "$P"
check "backend=file with CMINDER_EVENTS=1: zero calls" "0" "$(calls)"

# ── on: each item posts once ─────────────────────────────────────────────────
export CMINDER_EVENTS=1
"$EV" sweep --project "$P"
check "inbox item + outcome: two posts" "2" "$(calls)"
grep -q 'http://cm.test/api/v1/forums/9/swarm-events' "$CALLS" && green "posts to the forum's swarm-events URL" || red "wrong URL"
check "inbox eventKey is the file name" "1" "$(jq -s '[.[]|select(.eventKey=="20261117T010000Z-idle_capacity-111-222.md")]|length' "$BODIES")"
check "inbox kind and refs parsed" "idle_capacity 123 456" "$(jq -sr '.[]|select(.kind=="idle_capacity")|"\(.kind) \(.payload.issue) \(.payload.pr)"' "$BODIES")"
check "outcome eventKey and refs" "outcome:20261117-000000-7.ok.json outcome_ok 7 555" \
    "$(jq -sr '.[]|select(.kind=="outcome_ok")|"\(.eventKey) \(.kind) \(.payload.issue) \(.payload.pr)"' "$BODIES")"
check "spooled JSON uses camelCase eventKey/occurredAt, no snake_case" "0 0" \
    "$(jq -s '[.[]|select(has("eventKey") and has("occurredAt"))]|length' "$BODIES" | awk '{print ($1==2)?"0":"1"}') $(grep -cE 'event_key|occurred_at' "$BODIES" || true)"
check "secret lines are dropped from the body" "0" "$(grep -cE 'hunter2|ghp_' "$BODIES" || true)"
check "a secret-named outcome field is redacted" "[redacted]" "$(jq -sr '.[]|select(.kind=="outcome_ok")|.payload.text|fromjson|.token' "$BODIES")"
check "ordinary lines are kept" "1" "$(grep -c 'Idle capacity: 2 slots' "$BODIES")"
check "spool is empty after success" "0" "$(find "$P/.swarm/cminder-events-spool" -name '*.json' | wc -l | tr -d ' ')"
"$EV" sweep --project "$P"
check "a second sweep posts nothing" "2" "$(calls)"
check "a sibling swarm's outcome is never posted" "0" "$(grep -c 'foreign-8' "$BODIES" || true)"

# ── outage: spool, then retry ────────────────────────────────────────────────
printf 'Worker 9 failed.\n' > "$P/.swarm/coord-inbox/20261117T020000Z-fyi-333-444.md"
echo fail > "$STATUS_FILE"
"$EV" sweep --project "$P" 2>/dev/null
check "a 500 is attempted once" "3" "$(calls)"
check "the failed event stays spooled" "1" "$(find "$P/.swarm/cminder-events-spool" -name '*.json' | wc -l | tr -d ' ')"
"$EV" sweep --project "$P" 2>/dev/null
check "the next sweep retries it (still failing)" "4" "$(calls)"
echo ok > "$STATUS_FILE"
"$EV" sweep --project "$P"
check "once the endpoint is back the spooled event posts" "5" "$(calls)"
check "spool drained" "0" "$(find "$P/.swarm/cminder-events-spool" -name '*.json' | wc -l | tr -d ' ')"
"$EV" sweep --project "$P"
check "and never posts again" "5" "$(calls)"

# ── a 404 (endpoint not deployed yet) keeps events spooled, not discarded ────
printf 'Early item.\n' > "$P/.swarm/coord-inbox/20261117T025000Z-fyi-777-888.md"
echo unauth > "$STATUS_FILE"
"$EV" sweep --project "$P" 2>/dev/null
check "a 404 keeps the event spooled" "1" "$(find "$P/.swarm/cminder-events-spool" -name '*.json' | wc -l | tr -d ' ')"
check "a 404 rejects nothing" "no" "$([ -d "$P/.swarm/cminder-events-rejected" ] && echo yes || echo no)"
echo ok > "$STATUS_FILE"
"$EV" sweep --project "$P"
check "and it posts once the endpoint exists" "0" "$(find "$P/.swarm/cminder-events-spool" -name '*.json' | wc -l | tr -d ' ')"

# ── a permanent 4xx must not block the queue ─────────────────────────────────
printf 'Bad item.\n' > "$P/.swarm/coord-inbox/20261117T030000Z-fyi-555-666.md"
echo reject > "$STATUS_FILE"
"$EV" sweep --project "$P"
check "a 422 is attempted once" "8" "$(calls)"
check "a 422 moves the body to the rejected folder" "1" "$(find "$P/.swarm/cminder-events-rejected" -name '*.json' | wc -l | tr -d ' ')"
check "a 422 leaves nothing spooled" "0" "$(find "$P/.swarm/cminder-events-spool" -name '*.json' | wc -l | tr -d ' ')"
check "the failure is logged" "1" "$(grep -c 'rejected with 422' "$P/.swarm/cminder-events.log")"
echo ok > "$STATUS_FILE"
"$EV" sweep --project "$P"
check "a rejected item is not retried" "8" "$(calls)"
# issue #1097: the API key must never appear in curl's argv (visible in ps / systemctl status)
check "the API key is not in any curl argv" "0" "$(grep -c "test-api-key-0001\|Bearer" "$CALLS" || true)"

# ── issue #1132: pr_merged / pr_closed markers ───────────────────────────────
PE="$ROOT/scripts/cminder-pr-event.sh"
before="$(calls)"
git -C "$P" remote add origin https://github.com/acme/proj.git 2>/dev/null || true
"$PE" record merged 555 --issue 7 --project "$P"
"$PE" record merged 555 --issue 7 --project "$P"   # idempotent
"$PE" record closed 556 --project "$P"
"$PE" record bogus 557 --project "$P" 2>/dev/null
check "record writes one marker per state+PR" "2" "$(find "$P/.swarm/pr-events" -name '*.json' | wc -l | tr -d ' ')"
check "record alone makes no network call" "$before" "$(calls)"
"$EV" sweep --project "$P"
check "sweep posts a pr_merged and a pr_closed" "$((before + 2))" "$(calls)"
check "merged: eventKey, kind, pr, issue, pr_url" "merge:proj#555 pr_merged 555 7 https://github.com/acme/proj/pull/555" \
    "$(jq -sr '.[]|select(.kind=="pr_merged")|"\(.eventKey) \(.kind) \(.payload.pr) \(.payload.issue) \(.payload.pr_url)"' "$BODIES")"
check "closed: eventKey and kind" "close:proj#556 pr_closed" \
    "$(jq -sr '.[]|select(.kind=="pr_closed")|"\(.eventKey) \(.kind)"' "$BODIES")"
"$EV" sweep --project "$P"
check "a second sweep re-sends neither" "$((before + 2))" "$(calls)"

# ── generic outcome wake note is never mirrored (issue #1144) ────────────────
before="$(calls)"
printf 'Worker(s) just finished. Triage their outcome JSONs.\n\nTriggering outcome: issue=7 outcome=ok path=x\n' \
    > "$P/.swarm/coord-inbox/20261117T030000Z-outcome-555-666.md"
"$EV" sweep --project "$P"
check "generic outcome note posts nothing" "$before" "$(calls)"
check "generic outcome note never reaches a body" "0" "$(grep -c 'Worker(s) just finished' "$BODIES" || true)"

# ── issue #1140: payload.repo from the origin remote ─────────────────────────
echo 900 > "$T/n"
repo_for() {   # <origin url or "none"> -> payload.repo of a fresh event ("-" when absent)
    n=$(( $(cat "$T/n") + 1 )); echo "$n" > "$T/n"   # subshell-safe counter
    git -C "$P" remote remove origin 2>/dev/null || true
    [ "$1" = none ] || git -C "$P" remote add origin "$1"
    "$PE" record merged "$n" --project "$P"
    : > "$BODIES"
    "$EV" sweep --project "$P"
    jq -sr --argjson n "$n" '.[]|select(.payload.pr==$n)|.payload.repo // "-"' "$BODIES"
}
check "repo: https with .git"  "acme/proj"    "$(repo_for https://github.com/acme/proj.git)"
check "repo: https no suffix"  "acme/proj"    "$(repo_for https://github.com/acme/proj)"
check "repo: ssh scp-style"    "acme/proj"    "$(repo_for git@github.com:acme/proj.git)"
check "repo: ssh no suffix"    "acme/proj"    "$(repo_for git@github.com:acme/proj)"
check "repo: ssh:// url"       "acme/proj"    "$(repo_for ssh://git@github.com/acme/proj.git)"
check "repo: dotted name"      "acme/a.b-c"   "$(repo_for https://github.com/acme/a.b-c.git)"
check "repo: non-GitHub omits" "-"            "$(repo_for https://gitlab.com/acme/proj.git)"
check "repo: lookalike host omits" "-"        "$(repo_for https://evilgithub.com/acme/proj.git)"
check "repo: no remote omits"  "-"            "$(repo_for none)"

# ── issue #1142: outcome events say what the task was ────────────────────────
WD="$T/ws/wt-issue-7/.swarm/tasks"; mkdir -p "$WD/status"
printf '# Fix PR #3587 fast-lane failure\n\nbody token: abc\n' > "$WD/done/20261208-000000-3587.md"
printf '{"task_id":"20261208-000000-3587","outcome":"ok","started":null}\n' > "$WD/done/20261208-000000-3587.ok.json"
printf '{"state":"ready-for-review","pr":3587,"note":"opened PR, awaiting review"}\n' > "$WD/status/20261208-000000-3587.json"
printf '{"task_id":"20261208-000001-3588","outcome":"ok"}\n' > "$WD/done/20261208-000001-3588.ok.json"
"$EV" sweep --project "$P"
check "outcome with brief+status: title, pr, state, note" "Fix PR #3587 fast-lane failure|3587|ready-for-review|opened PR, awaiting review" \
    "$(jq -sr '.[]|select(.eventKey=="outcome:20261208-000000-3587.ok.json")|.payload|"\(.taskTitle)|\(.pr)|\(.state)|\(.note)"' "$BODIES")"
check "outcome without brief or status: no extra keys" "false false false false" \
    "$(jq -sr '.[]|select(.eventKey=="outcome:20261208-000001-3588.ok.json")|.payload|"\(has("taskTitle")) \(has("pr")) \(has("state")) \(has("note"))"' "$BODIES")"

# ── issue #1141: structured fields from a .meta.json sidecar ─────────────────
IB="$P/.swarm/coord-inbox"; git -C "$P" remote remove origin 2>/dev/null || true; git -C "$P" remote add origin https://github.com/acme/proj.git
printf 'PR #3586 is ready (worker iss-4001). Related to issue #392 and PR #100.\napi_key = hunter2hunter2\n' > "$IB/20261208T020000Z-pr_ci_green-1-2.md"
printf '{"issue":4001,"pr":3586,"prs":[3586,100],"headSha":"abcdef1234567","risk":"medium","mergeCommand":"swarm-merge.sh 3586 --auto-medium","title":"Fix it","evil":"x"}\n' > "$IB/20261208T020000Z-pr_ci_green-1-2.meta.json"
printf 'Activity: issue #392 and PR #5 changed.\n' > "$IB/20261208T020001Z-activity-1-3.md"
printf '{"prs":[5],"issues":[392]}\n' > "$IB/20261208T020001Z-activity-1-3.meta.json"
printf 'Outbox wake. Triggering message: /x\n' > "$IB/20261208T020002Z-outbox-1-4.md"
printf '{"issue":4002,"outboxKind":"decision-needed","taskId":"t-4002","outboxBody":"Pick A or B.\\ntoken = ghp_abcdefghijklmnopqrstuvwxyz0123456789\\nthanks"}\n' > "$IB/20261208T020002Z-outbox-1-4.meta.json"
printf 'No sidecar: issue #77 and PR #88 and PR #99.\n' > "$IB/20261208T020003Z-fyi-1-5.md"
"$EV" sweep --project "$P"
ev() { jq -sc --arg k "$1" '.[]|select(.eventKey==$k)|.payload' "$BODIES"; }
check "sidecar: citing another issue keeps the sidecar's issue" "4001 3586" \
    "$(ev 20261208T020000Z-pr_ci_green-1-2.md | jq -r '"\(.issue) \(.pr)"')"
check "sidecar: prs, headSha, risk, command, title, prUrl, project" "[3586,100] abcdef1234567 medium swarm-merge.sh 3586 --auto-medium Fix it https://github.com/acme/proj/pull/3586 proj" \
    "$(ev 20261208T020000Z-pr_ci_green-1-2.md | jq -r '"\(.prs|tostring) \(.headSha) \(.risk) \(.mergeCommand) \(.title) \(.prUrl) \(.project)"')"
check "sidecar: unknown keys are not forwarded" "false" "$(ev 20261208T020000Z-pr_ci_green-1-2.md | jq 'has("evil")')"
check "sidecar without issue/pr: no text-regex fallback (activity)" "false false [5] [392]" \
    "$(ev 20261208T020001Z-activity-1-3.md | jq -r '"\(has("issue")) \(has("pr")) \(.prs|tostring) \(.issues|tostring)"')"
check "outbox: kind, taskId, scrubbed body" "decision-needed t-4002 4002 false true" \
    "$(ev 20261208T020002Z-outbox-1-4.md | jq -r '"\(.kind) \(.taskId) \(.issue) \(.body|test("ghp_")) \(.body|test("Pick A or B"))"')"
check "no sidecar: text parsing fallback still works" "77 88" \
    "$(ev 20261208T020003Z-fyi-1-5.md | jq -r '"\(.issue) \(.pr)"')"

# ── issue #1143: watcher_back / watcher_dead carry project + dir ─────────────
printf 'Sibling %s watcher is running again.\nswarm-fields: {"project":"sib","dir":"/w/sib"}\n' /w/sib > "$P/.swarm/coord-inbox/20261208T010000Z-watcher_back-1-2.md"
"$EV" sweep --project "$P"
check "watcher_back event: kind, project, dir from the swarm-fields line" "watcher_back sib /w/sib" \
    "$(jq -sr '.[]|select(.kind=="watcher_back")|"\(.kind) \(.payload.project) \(.payload.dir)"' "$BODIES")"
