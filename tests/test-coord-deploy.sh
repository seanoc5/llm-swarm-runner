#!/usr/bin/env bash
# test-coord-deploy.sh — issue #1169: a coordinator redeploys only its own app; kdeyoga
# needs an operator approval file. The deploy script is a stub that logs its argv.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CD="$ROOT/scripts/coord-deploy.sh"
T="$(mktemp -d -t coord-deploy-XXXXXX)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/sandbox" "$T/home" "$T/p/.swarm/coord-inbox"
: > "$T/sandbox/.env.example"
export LLM_SWARM_DIR="$T/sandbox" HOME="$T/home" COORD_DEPLOY_IN_CONTAINER=""
unset SWARM_DEPLOY_APP SWARM_DEPLOY_CMD SWARM_DEPLOY_STATUS_CMD
P="$T/p"; IN="$P/.swarm/coord-inbox"; CALLS="$T/calls.log"; : > "$CALLS"
cat > "$T/deploy.sh" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$CALLS"
[ -z "\${DEPLOY_FAIL:-}" ] || { printf '%s\n' "\${DEPLOY_OUT}"; exit 1; }
echo healthy
STUB
chmod +x "$T/deploy.sh"
export SWARM_DEPLOY_CMD="$T/deploy.sh"
FULL=abc1234ff0000000000000000000000000000000
cat > "$T/status.sh" <<STUB
#!/usr/bin/env bash
[ "\$1" = m ] && echo "\${MINTI_SHA-$FULL}" || echo 0000000
STUB
chmod +x "$T/status.sh"
run() { "$CD" "$@" --project "$P" 2>&1 || true; }
calls() { wc -l < "$CALLS" | tr -d ' '; }

check "no SWARM_DEPLOY_APP: refused, nothing run" "0 1" "$(run run m >/dev/null; calls) $(run run m | grep -c 'SWARM_DEPLOY_APP is not set')"
echo 'SWARM_DEPLOY_APP=fand-app' > "$P/.swarm/.env"
check "an app argument is refused (own app only)" "1" "$(run run m corpusminder | grep -c 'unknown argument corpusminder')"
check "minti9 deploys the own app with no approval" "m fand-app 1" "$(run run m >/dev/null; sed -n 1p "$CALLS") $(calls)"
check "m passes --commit through when given" "m fand-app --commit=$FULL" "$(: > "$CALLS"; run run m --commit $FULL >/dev/null; sed -n 1p "$CALLS")"
check "m refuses a short SHA" "1" "$(run run m --commit abc12 | grep -c 'full 40-character')"
: > "$CALLS"
check "minti9 result line says verified" "1" "$(run run m | grep -c 'DEPLOY RESULT: verified')"
: > "$CALLS"
L262='12:00:01 !! myapp failed to start on minti9 — rolling back'
L287='12:00:02 ==> rolling myapp on minti9 back to /opt/bak/myapp-1'
L259='12:00:03 !! myapp on minti9 is still migrating — left running, NOT rolled back'
L242='STILL MIGRATING at the 600s cap — NOT rolling back.'
res() { DEPLOY_FAIL=1 DEPLOY_OUT="$1" run run m | grep -o 'DEPLOY RESULT: [a-z-]*'; }
OKL='  OK (http 200, 12s)'
FAILL='  FAILED (crashed or crash-looping) — last log:'
check "line 262 + 287 + OK (real rollback, old build live) reports rolled-back" "DEPLOY RESULT: rolled-back" "$(res "$L262"$'\n'"$L287"$'\n'"$OKL")"
check "287 then OK reports rolled-back" "DEPLOY RESULT: rolled-back" "$(res "$L287"$'\n'"$OKL")"
check "287 then FAILED (crashed) is failed" "DEPLOY RESULT: failed" "$(res "$L287"$'\n'"$FAILL")"
check "287 with nothing after it is failed" "DEPLOY RESULT: failed" "$(res "$L287")"
check "an OK only BEFORE 287 is failed" "DEPLOY RESULT: failed" "$(res "$OKL"$'\n'"$L287")"
check "287 then OK then NOT roll is failed" "DEPLOY RESULT: failed" "$(res "$L287"$'\n'"$OKL"$'\n'"$L242")"
check "line 262 alone ('rolling back' announcement) is failed" "DEPLOY RESULT: failed" "$(res "$L262")"
check "line 259 (still migrating, NOT rolled back) is failed" "DEPLOY RESULT: failed" "$(res "$L259")"
check "line 242 (cap, NOT rolling back) is failed" "DEPLOY RESULT: failed" "$(res "$L242")"
check "no rollback output at all is failed" "DEPLOY RESULT: failed" "$(res "boom")"
: > "$CALLS"
export SWARM_DEPLOY_STATUS_CMD="$T/status.sh"
check "kdeyoga without --approval: refused" "0 1" "$(run run k >/dev/null; calls) $(run run k | grep -c 'needs the operator')"
printf '%s\n' '{"label":"R1","kind":"decision","title":"Restart suggested: fand-app on kdeyoga (commit abc1234ff)","done":false}' \
               '{"label":"R2","kind":"decision","title":"Restart suggested: corpusminder on kdeyoga (commit abc1234ff)","done":false}' > "$P/.swarm/needs-you.jsonl"
ans() { printf 'Operator answer from corpusminder to needs-you item %s ("t", corpusminder item 1), by user 7 (forum role FORUM_ADMIN). This is an instruction from the operator:\n\napprove\n' "$2" > "$IN/$1"; }
ans 20261209T000000Z-cminder_info-1-0001.md R1
check "an info file is not approval" "1" "$(run run k --commit $FULL --approval "$IN/20261209T000000Z-cminder_info-1-0001.md" | grep -c 'not approval')"
ans 20261209T000001Z-cminder_answer-1-0002.md R2
check "approval for another app's item is refused" "1" "$(run run k --commit $FULL --approval "$IN/20261209T000001Z-cminder_answer-1-0002.md" | grep -c 'not an open Restart suggested item for fand-app')"
check "nothing ran so far" "0" "$(calls)"
ans 20261209T000009Z-cminder_answer-1-0009.md R1; sed -i 's/^approve$/no, not yet/' "$IN/20261209T000009Z-cminder_answer-1-0009.md"
check "an operator 'no' is not approval" "1 0" "$(run run k --commit $FULL --approval "$IN/20261209T000009Z-cminder_answer-1-0009.md" | grep -c 'not a plain approval') $(calls)"
ans 20261209T000007Z-cminder_answer-1-0007.md R1
check "approval for a different commit is refused" "1 0" "$(run run k --commit deadbeef10000000000000000000000000000000 --approval "$IN/20261209T000007Z-cminder_answer-1-0007.md" | grep -c "different commit") $(calls)"
ans 20261209T000008Z-cminder_answer-1-0008.md R3
printf '%s\n' '{"label":"R3","kind":"decision","title":"Restart suggested: fand-app on kdeyoga (commit abc1234ff)","done":true}' >> "$P/.swarm/needs-you.jsonl"
check "an answer to a closed item is not approval" "1" "$(run run k --commit $FULL --approval "$IN/20261209T000008Z-cminder_answer-1-0008.md" | grep -c 'not an open Restart suggested')"
ans 20261209T000002Z-cminder_answer-1-0003.md R1
: > "$CALLS"
check "a short SHA is refused on k" "1 0" "$(run run k --commit abc1234ff --approval "$IN/20261209T000002Z-cminder_answer-1-0003.md" | grep -c 'full 40-character') $(calls)"
check "k is refused when minti9 runs another SHA" "1 0" "$(MINTI_SHA=1111111111111111111111111111111111111111 run run k --commit $FULL --approval "$IN/20261209T000002Z-cminder_answer-1-0003.md" | grep -c 'minti9 does not run') $(calls)"
check "k is refused when minti9 status prints a short SHA" "1 0" "$(MINTI_SHA=abc1234 run run k --commit $FULL --approval "$IN/20261209T000002Z-cminder_answer-1-0003.md" | grep -c 'minti9 does not run') $(calls)"
check "k is refused when minti9 status prints nothing" "1 0" "$(MINTI_SHA= run run k --commit $FULL --approval "$IN/20261209T000002Z-cminder_answer-1-0003.md" | grep -c 'minti9 does not run') $(calls)"
check "dry-run on k with approval runs the stub with --dry-run" "k fand-app --commit=$FULL --dry-run" "$(run run k --commit $FULL --dry-run --approval "$IN/20261209T000002Z-cminder_answer-1-0003.md" >/dev/null; sed -n 1p "$CALLS")"
check "...and does not spend the approval" "0" "$(cat "$P/.swarm/deploy-approvals-used" 2>/dev/null | wc -l | tr -d " ")"
: > "$CALLS"
check "k with a valid approval deploys" "k fand-app --commit=$FULL 1" "$(run run k --commit $FULL --approval "$IN/20261209T000002Z-cminder_answer-1-0003.md" >/dev/null; sed -n 1p "$CALLS") $(calls)"
check "k passes the approved commit through to the deploy script" "k fand-app --commit=$FULL" "$(sed -n 1p "$CALLS")"
check "the same approval cannot be used twice" "1" "$(run run k --commit $FULL --approval "$IN/20261209T000002Z-cminder_answer-1-0003.md" | grep -c 'already used')"
check "workers (container) never deploy" "1" "$(COORD_DEPLOY_IN_CONTAINER=1 run run m | grep -c 'workers never deploy')"
check "k without a status command is refused" "1" "$(SWARM_DEPLOY_STATUS_CMD= run run k --commit $FULL --approval x | grep -c 'SWARM_DEPLOY_STATUS_CMD is not set')"
unset SWARM_DEPLOY_STATUS_CMD
check "suggest without a status command is refused" "1" "$(run suggest --commit $FULL --result ok | grep -c 'SWARM_DEPLOY_STATUS_CMD is not set')"
export SWARM_DEPLOY_STATUS_CMD="$T/status.sh"
rm -f "$P/.swarm/needs-you.jsonl"
run suggest --commit $FULL --result "minti9 healthy" >/dev/null
check "suggest files one decision item titled Restart suggested for the own app" "decision Restart suggested: fand-app on kdeyoga (commit abc1234ff)" \
    "$(jq -r '"\(.kind) \(.title)"' "$P/.swarm/needs-you.jsonl")"
check "...and its check passes while minti9 is on the commit and kdeyoga is not" "0" "$(jq -r .checkResult "$P/.swarm/needs-you.jsonl")"
rm -f "$P/.swarm/needs-you.jsonl"
printf '#!/usr/bin/env bash\necho $FULL\n' > "$T/status-same.sh"; chmod +x "$T/status-same.sh"
SWARM_DEPLOY_STATUS_CMD="$T/status-same.sh" run suggest --commit $FULL --result x >/dev/null
check "suggest files nothing when kdeyoga already runs the commit" "0" "$(cat "$P/.swarm/needs-you.jsonl" 2>/dev/null | wc -l | tr -d ' ')"
