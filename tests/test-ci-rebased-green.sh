#!/usr/bin/env bash
#
# test-ci-rebased-green.sh — scripts/ci-rebased-green.sh (#1053): accept an
# earlier green run when the PR's head is a clean rebase of it. Real git
# (bare origin + clone); `gh` is a PATH stub driven by files in $TEST_DIR.
set -euo pipefail

green()  { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()    { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
heading(){ printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RG="$SCRIPT_DIR/../scripts/ci-rebased-green.sh"
[ -x "$RG" ] || red "not executable: $RG"

TEST_DIR=$(mktemp -d -t ci-rebased-green-XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT
export TEST_DIR
ORIGIN="$TEST_DIR/origin.git"; CLONE="$TEST_DIR/clone"
git init -q --bare -b master "$ORIGIN"
git init -q -b master "$CLONE"
git -C "$CLONE" remote add origin "$ORIGIN"
gc() { git -C "$CLONE" -c user.email=t@t -c user.name=t commit -q "$@"; }

echo base > "$CLONE/base.txt"; git -C "$CLONE" add -A; gc -m base
git -C "$CLONE" push -q origin master
git -C "$CLONE" checkout -q -b feat
echo feature > "$CLONE/feature.txt"; git -C "$CLONE" add -A; gc -m feature
OLD="$(git -C "$CLONE" rev-parse HEAD)"
git -C "$CLONE" push -q origin "$OLD:refs/old/f1"
# base moves, branch is rebased (same diff, new sha)
git -C "$CLONE" checkout -q master
echo other > "$CLONE/other.txt"; git -C "$CLONE" add -A; gc -m "other merge"
git -C "$CLONE" push -q origin master
git -C "$CLONE" checkout -q feat
git -C "$CLONE" rebase -q master
NEW="$(git -C "$CLONE" rev-parse HEAD)"
git -C "$CLONE" push -q origin "$NEW:refs/pull/7/head"
[ "$OLD" != "$NEW" ] || red "fixture: rebase did not change the sha"

mkdir -p "$TEST_DIR/bin" "$TEST_DIR/runs"
cat > "$TEST_DIR/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "pr view")
    jq -n -c --arg h "$NEW_SHA" --arg m "${GH_MERGEABLE:-MERGEABLE}" --argjson d "${GH_DRAFT:-false}" \
      '{state:"OPEN",isDraft:$d,mergeable:$m,headRefOid:$h,baseRefName:"master"}' ;;
  "run list")
    sha=""; while [ $# -gt 0 ]; do [ "$1" = --commit ] && sha="$2"; shift; done
    f="$TEST_DIR/runs/$sha"; if [ -f "$f" ]; then cat "$f"; else echo '[]'; fi ;;
  "repo view") if [[ "$*" == *owner* ]]; then echo o; else echo r; fi ;;
  "api graphql") printf '%s\n' ${GH_BEFORE_SHAS:-} ;;
  *) echo "unexpected gh $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$TEST_DIR/bin/gh"
export PATH="$TEST_DIR/bin:$PATH" NEW_SHA="$NEW"
runs() { # runs <sha> <status> <conclusion>
    printf '[{"status":"%s","conclusion":"%s","workflowName":"CI","createdAt":"2026-11-23T09:00:00Z"}]' "$2" "$3" > "$TEST_DIR/runs/$1"; }
cd "$CLONE"

heading "R1: pending head + green identical-diff predecessor → accepted, names the current head"
runs "$OLD" completed success; runs "$NEW" in_progress ""
export GH_BEFORE_SHAS="$OLD"
if OUT=$("$RG" 7 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "expected accept, got $RC ($OUT)"
echo "$OUT" | grep -q "ci-rebased-green: verified-head=$NEW" || red "must print verified-head=<current head> ($OUT)"
green "accepted"

heading "R2: head already green → not applicable (ci-wait decides)"
runs "$NEW" completed success
if OUT=$("$RG" 7 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "green head must defer to ci-wait, got $RC ($OUT)"
runs "$NEW" completed failure
if OUT=$("$RG" 7 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "red head must never be accepted, got $RC ($OUT)"
runs "$NEW" in_progress ""
green "green/red heads are left to ci-wait.sh"

heading "R3: predecessor red or still running → refused"
runs "$OLD" completed failure
if OUT=$("$RG" 7 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "red predecessor must refuse, got $RC"
runs "$OLD" in_progress ""
if OUT=$("$RG" 7 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "unfinished predecessor must refuse, got $RC"
runs "$OLD" completed success
green "non-green predecessor refused"

heading "R3b: predecessor whose runs were all skipped → refused (no lane ran)"
runs "$OLD" completed skipped
if OUT=$("$RG" 7 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "all-skipped predecessor must refuse, got $RC ($OUT)"
runs "$OLD" completed success
green "all-skipped predecessor refused"

heading "R3c: one workflow green, another all-skipped → refused (green lint must not mask tests)"
printf '[{"status":"completed","conclusion":"success","workflowName":"Lint","createdAt":"2026-11-23T09:00:00Z"},{"status":"completed","conclusion":"skipped","workflowName":"Tests","createdAt":"2026-11-23T09:00:00Z"}]' > "$TEST_DIR/runs/$OLD"
if OUT=$("$RG" 7 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "green+all-skipped workflows must refuse, got $RC ($OUT)"
printf '[{"status":"completed","conclusion":"success","workflowName":"Lint","createdAt":"2026-11-23T09:00:00Z"},{"status":"completed","conclusion":"success","workflowName":"Tests","createdAt":"2026-11-23T09:00:00Z"},{"status":"completed","conclusion":"skipped","workflowName":"Tests","createdAt":"2026-11-23T09:05:00Z"}]' > "$TEST_DIR/runs/$OLD"
if OUT=$("$RG" 7 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "both workflows with a success run must accept, got $RC ($OUT)"
runs "$OLD" completed success
green "per-workflow success required"

heading "R4: predecessor with a different diff → refused"
git checkout -q -b other-diff "$OLD" 2>/dev/null
echo changed >> feature.txt; git add -A; gc -m "different content"
DIFF="$(git rev-parse HEAD)"; git push -q origin "$DIFF:refs/old/f2"
runs "$DIFF" completed success
GH_BEFORE_SHAS="$DIFF" bash -c "$RG 7" >"$TEST_DIR/rg.out" 2>&1 && red "a different diff must not be accepted" || true
grep -q "not applicable" "$TEST_DIR/rg.out" || red "refusal reason missing"
green "different patch-id refused"

heading "R4b: whitespace-only change is not a clean rebase"
git checkout -q -b ws-diff "$OLD" 2>/dev/null
git rm -q --cached feature.txt; printf 'feature  \n' > feature.txt; git add -A; gc -m "trailing whitespace"
WS="$(git rev-parse HEAD)"; git push -q origin "$WS:refs/old/f3"
runs "$WS" completed success
GH_BEFORE_SHAS="$WS" bash -c "$RG 7" >"$TEST_DIR/rg.out" 2>&1 && red "a whitespace-only difference must not be accepted" || true
green "whitespace-different diff refused"

heading "R4c: same content, only an existing file's executable bit flipped → refused (#1124)"
git checkout -q -b mode-diff "$OLD" 2>/dev/null
# an EXISTING file's mode change. NOTE: git 2.43 patch-id already hashes mode lines, so this guards the behaviour rather than discriminating the new summary hash (#1124)
chmod +x base.txt; git add -A; gc -m "flip exec bit"
MODE="$(git rev-parse HEAD)"
git diff --summary "$OLD" "$MODE" | grep -q "mode change" || red "fixture: mode flip not recorded"
git push -q origin "$MODE:refs/old/f4"
runs "$MODE" completed success
GH_BEFORE_SHAS="$MODE" bash -c "$RG 7" >"$TEST_DIR/rg.out" 2>&1 && red "a mode-only difference must not be accepted" || true
grep -q "not applicable" "$TEST_DIR/rg.out" || red "mode-flip refusal reason missing"
green "mode-only difference refused"

heading "R5: conflicting / draft PR → refused; no force-push history → refused"
if GH_MERGEABLE=CONFLICTING "$RG" 7 >/dev/null 2>&1; then red "CONFLICTING accepted"; fi
if GH_DRAFT=true "$RG" 7 >/dev/null 2>&1; then red "draft accepted"; fi
if GH_BEFORE_SHAS="" "$RG" 7 >/dev/null 2>&1; then red "no history accepted"; fi
green "conflicting, draft and history-less PRs refused"

heading "All ci-rebased-green tests passed"
