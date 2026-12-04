#!/usr/bin/env bash
#
# test-shape-migration-check.sh — Non-LLM shape tests for the migration
# collision gate (#294) and the out-of-order Flyway merge gate (#556):
#
#   - migration-collision-check.sh   Flyway dup-version detection, Flyway
#                                     out-of-order detection (+ its
#                                     MIGRATION_ALLOW_OUT_OF_ORDER opt-out),
#                                     Alembic multi-head detection, exit
#                                     codes, --post idempotency
#   - swarm-merge.sh                 migration gate refusal (collision and
#                                     out-of-order), --override,
#                                     MIGRATION_GATE=0 kill switch,
#                                     --auto-low refusal on out-of-order
#
# Uses REAL git fixture repos (bare "origin" + a clone) so ref fetching and
# tree listing exercise real git, not a stub — the collision only exists in
# the union of two branches, which is exactly what real git plumbing gives
# us for free. `gh` is stubbed via PATH override; `--jq` queries are
# genuinely evaluated against a JSON fixture with real `jq`, since the
# migration gate's --post idempotency depends on gh's server-side --jq
# filtering behaving faithfully (a naive stub that just `cat`s raw JSON
# would look non-idempotent when it's actually fine).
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
CHECK="$SCRIPT_DIR/../scripts/migration-collision-check.sh"
MERGE="$SCRIPT_DIR/../scripts/swarm-merge.sh"
for s in "$CHECK" "$MERGE"; do
    [ -x "$s" ] || red "not executable: $s"
done

TEST_DIR=$(mktemp -d -t shape-migration-check-XXXXXX)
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

git_commit() { git -C "$CLONE" -c user.email=t@t -c user.name=t commit -q -m "$1"; }

mkdir -p "$CLONE/src/main/resources/db/migration"
echo "select 1;" > "$CLONE/src/main/resources/db/migration/V105__init.sql"
git -C "$CLONE" add -A
git_commit "init"
git -C "$CLONE" push -q origin master

# ─────────────────────────── gh stub (PR #N → branches) ────────────────────

export GH_PR_TABLE="$TEST_DIR/pr-table.json"   # {"<N>": {"base":..,"head":..}}
export GH_COMMENTS_DIR="$TEST_DIR/comments"    # $GH_COMMENTS_DIR/<N>.json
export GH_LOG="$TEST_DIR/gh.log"
export GH_PR_LIST="$TEST_DIR/pr-list.json"     # `gh pr list --json number,files` fixture
echo '[]' > "$GH_PR_LIST"
mkdir -p "$GH_COMMENTS_DIR"
echo '{}' > "$GH_PR_TABLE"

mkdir -p "$TEST_DIR/bin"
cat > "$TEST_DIR/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
pr_num=""
for a in "$@"; do [[ "$a" =~ ^[0-9]+$ ]] && pr_num="$a" && break; done
comments_file="$GH_COMMENTS_DIR/$pr_num.json"
[ -f "$comments_file" ] || echo '{"comments":[]}' > "$comments_file"

case "$1 $2" in
    "api repos/{owner}/{repo}/issues/"*) echo "false"; exit 0 ;;
    "pr view")
        if [[ "$*" == *"--json labels" ]]; then echo '{"labels":[]}'; exit 0; fi   # issue #612: hold-label re-read under the lock
        if [[ "$*" == *state,mergeable* ]]; then
            # swarm-merge.sh's main PR_JSON call. body/isDraft/reviewDecision
            # default to values that clear --auto-low's gates 1/3/4/5 (low
            # marker, not a draft, no CHANGES_REQUESTED) so a test only
            # needs to override one via GH_PR_BODY/GH_PR_REVIEW_DECISION/
            # GH_PR_IS_DRAFT when it wants that specific gate to fire.
            base_head="$(jq -c --arg n "$pr_num" '.[$n]' "$GH_PR_TABLE")"
            head="$(jq -r '.headRefName' <<<"$base_head")"
            base="$(jq -r '.baseRefName' <<<"$base_head")"
            jq -n -c \
                --arg head "$head" --arg base "$base" \
                --arg body "${GH_PR_BODY:-<!-- BLIND_MERGE_RISK: low -->}" \
                --arg review "${GH_PR_REVIEW_DECISION:-}" \
                --argjson draft "${GH_PR_IS_DRAFT:-false}" \
                '{state:"OPEN", mergeable:"MERGEABLE", headRefName:$head, baseRefName:$base, title:"fake", body:$body, isDraft:$draft, reviewDecision:$review}'
        elif [[ "$*" == *baseRefName* ]]; then
            jq -c --arg n "$pr_num" '.[$n]' "$GH_PR_TABLE"
        elif [[ "$*" == *comments* ]]; then
            query=""
            args=("$@")
            for i in "${!args[@]}"; do
                [ "${args[$i]}" = "--jq" ] && query="${args[$((i+1))]}"
            done
            if [ -n "$query" ]; then
                jq -r "$query" "$comments_file"
            else
                cat "$comments_file"
            fi
        fi
        exit 0 ;;
    "pr comment")
        body="${*: -1}"
        jq --arg b "$body" '.comments += [{"body": $b}]' "$comments_file" > "$comments_file.tmp"
        mv "$comments_file.tmp" "$comments_file"
        exit 0 ;;
    "pr merge") exit 0 ;;
    "pr list")
        query=""
        args=("$@")
        for i in "${!args[@]}"; do
            [ "${args[$i]}" = "--jq" ] && query="${args[$((i+1))]}"
        done
        if [ -n "$query" ]; then jq -r "$query" "$GH_PR_LIST"; else cat "$GH_PR_LIST"; fi
        exit 0 ;;
    "pr diff")   # `gh pr diff N --name-only` fixture (full file list); GH_PR_DIFF_FAIL=1 simulates failure
        [ "${GH_PR_DIFF_FAIL:-0}" = 1 ] && exit 1
        cat "${GH_PR_DIFF_OUT:-/dev/null}"; exit 0 ;;
    "issue view")
        case "$*" in
            *closedByPullRequestsReferences*) echo "$pr_num"; exit 0 ;;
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

set_pr() {
    # set_pr <N> <base> <head>
    jq --arg n "$1" --arg b "$2" --arg h "$3" '.[$n] = {"baseRefName": $b, "headRefName": $h}' \
        "$GH_PR_TABLE" > "$GH_PR_TABLE.tmp"
    mv "$GH_PR_TABLE.tmp" "$GH_PR_TABLE"
}

cd "$CLONE"

# ============================================================================
heading "Test 1: clean fixture → exit 0"
# ============================================================================
git checkout -q master
git checkout -q -b clean-branch
echo "select 2;" > src/main/resources/db/migration/V106__a.sql
git add -A; git_commit "clean: V106"
git push -q origin clean-branch
set_pr 1 master clean-branch

if OUT=$("$CHECK" 1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "expected exit 0 for clean, got $RC"
echo "$OUT" | grep -q "verdict: clean" || red "verdict line missing"
green "clean fixture → exit 0"

# ============================================================================
heading "Test 2: duplicate Flyway version (PR vs base) → exit 2"
# ============================================================================
git checkout -q master
echo "select 3;" > src/main/resources/db/migration/V107__master-claims-it.sql
git add -A; git_commit "master claims V107 first"
git push -q origin master

git checkout -q -b dup-branch master^   # branch from BEFORE master's V107 commit
echo "select 4;" > src/main/resources/db/migration/V107__worker-claims-it.sql
git add -A; git_commit "worker also claims V107, unaware of master's"
git push -q origin dup-branch
set_pr 2 master dup-branch

if OUT=$("$CHECK" 2 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2 for Flyway dup, got $RC"
echo "$OUT" | grep -q "V107 claimed by" || red "collision detail missing"
green "duplicate Flyway version → exit 2"

# ============================================================================
heading "Test 2b: remediation recipe — PR-side file loses, next free computed, commands verbatim"
# ============================================================================
MIG=src/main/resources/db/migration
echo "$OUT" | grep -q "V107: master owns V107__master-claims-it.sql" \
    || red "recipe must name the base-side owner (never the file to move)"
echo "$OUT" | grep -q "next free version: V108" || red "expected next free V108 (max of V105,V107 + 1)"
echo "$OUT" | grep -qF "git mv $MIG/V107__worker-claims-it.sql $MIG/V108__worker-claims-it.sql" \
    || red "git mv line missing or wrong"
echo "$OUT" | grep -qF 'git commit -m "fix(migration): renumber V107 → V108, V107 taken on master"' \
    || red "commit line missing"
echo "$OUT" | grep -qF "git push origin dup-branch" || red "push line must target the PR head branch"
echo "$OUT" | grep -q "Remediation: rename the losing file" && red "generic remediation line should be replaced by the recipe"
green "recipe: loser = PR-side file, V108, git mv/commit/push verbatim"

# Another open PR already claims V108 → next free must skip to V109.
cat > "$GH_PR_LIST" <<'JSON'
[{"number": 2, "files": [{"path": "src/main/resources/db/migration/V107__worker-claims-it.sql"}]},
 {"number": 9, "files": [{"path": "src/main/resources/db/migration/V108__sibling-pr.sql"}, {"path": "README.md"}]}]
JSON
if OUT=$("$CHECK" 2 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2, got $RC"
echo "$OUT" | grep -q "next free version: V109" || red "next free must skip V108 claimed by open PR #9"
echo "$OUT" | grep -q "and 1 other open PR" || red "other-open-PR count missing"
echo "$OUT" | grep -qF "$MIG/V109__worker-claims-it.sql" || red "git mv must use V109"
green "recipe: open-PR sweep bumps next free past a sibling PR's V108"

# #752: a sibling PR at the file cap is re-read via gh pr diff; a failed re-read must reach the posted comment.
# PR 9 lists 2 files (cap forced to 2) so its list is "truncated"; the full diff holds V120.
GH_PR_DIFF_OUT_SAVE="${GH_PR_DIFF_OUT:-}"
export GH_PR_DIFF_OUT="$TEST_DIR/pr-diff-cap.txt"
printf 'README.md\nsrc/main/resources/db/migration/V108__sibling-pr.sql\nsrc/main/resources/db/migration/V120__past-the-cut.sql\n' > "$GH_PR_DIFF_OUT"
if OUT=$(MIGRATION_PR_FILES_CAP=2 "$CHECK" 2 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2 at the cap, got $RC ($OUT)"
echo "$OUT" | grep -q "next free version: V121" || red "capped PR #9 must be re-read so V120 counts; expected V121: $OUT"
echo "$OUT" | grep -q "WARNING" && red "successful re-read must not warn: $OUT"
green "capped sibling PR re-read via gh pr diff → next free V121"

if OUT=$(GH_PR_DIFF_FAIL=1 MIGRATION_PR_FILES_CAP=2 "$CHECK" 2 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2 on failed re-read, got $RC"
echo "$OUT" | grep -q "next free version: V109" || red "failed re-read falls back to the truncated list (V109): $OUT"
echo "$OUT" | grep -q "^  WARNING: PR #9 lists >=2 files" || red "failed re-read must put a WARNING in the verdict body: $OUT"
rm -f "$GH_COMMENTS_DIR/2.json"; : > "$GH_LOG"
GH_PR_DIFF_FAIL=1 MIGRATION_PR_FILES_CAP=2 "$CHECK" 2 --post >/dev/null 2>&1 || true
jq -e '.comments | map(.body) | any(test("WARNING: PR #9 lists"))' "$GH_COMMENTS_DIR/2.json" >/dev/null || red "--post comment must carry the failed-re-read WARNING"
rm -f "$GH_COMMENTS_DIR/2.json"
if [ -n "$GH_PR_DIFF_OUT_SAVE" ]; then export GH_PR_DIFF_OUT="$GH_PR_DIFF_OUT_SAVE"; else unset GH_PR_DIFF_OUT; fi
green "failed re-read: WARNING appears in output and in the posted comment"
echo '[]' > "$GH_PR_LIST"

# PR-internal duplicate (both claimants on the head) → no git mv, says so.
git checkout -q -b internal-dup master
echo "select 6;" > "$MIG/V120__one.sql"
echo "select 7;" > "$MIG/V120__two.sql"
git add -A; git_commit "worker ships two V120s"
git push -q origin internal-dup
set_pr 4 master internal-dup
if OUT=$("$CHECK" 4 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2 for PR-internal dup, got $RC"
echo "$OUT" | grep -q "V120: every claimant is PR-side (PR-internal duplicate" || red "PR-internal dup not called out"
echo "$OUT" | grep -q "git mv" && red "PR-internal dup must not emit a git mv (which file loses is the worker's call)"
green "recipe: PR-internal duplicate flagged, no git mv"

# ============================================================================
heading "Test 3: dotted version is distinct (V107 vs V107.1) → no collision"
# ============================================================================
git checkout -q master
git checkout -q -b dotted-branch
echo "select 5;" > src/main/resources/db/migration/V107.1__patch.sql
git add -A; git_commit "V107.1 patch, distinct from V107"
git push -q origin dotted-branch
set_pr 3 master dotted-branch

if OUT=$("$CHECK" 3); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "expected exit 0 for dotted-distinct, got $RC"
green "V107 vs V107.1 not treated as a collision"

# ============================================================================
heading "Test 4: Alembic multi-head DAG → exit 2"
# ============================================================================
git checkout -q master
git checkout -q -b alembic-branch
mkdir -p alembic/versions
# versions/__init__.py has no revision= line at all — a real Alembic
# project convention, and a regression fixture for a self-review finding
# (PR #299): grep|head under pipefail still propagates grep's exit 1 on
# no match even though head succeeds, which killed the whole script via
# set -e before this file was ever skipped as expected.
: > alembic/versions/__init__.py
cat > alembic/versions/aaa.py <<'PYEOF'
revision = 'aaa111'
down_revision = None
PYEOF
cat > alembic/versions/bbb.py <<'PYEOF'
revision = 'bbb222'
down_revision = 'aaa111'
PYEOF
cat > alembic/versions/ccc.py <<'PYEOF'
revision = 'ccc333'
down_revision = 'aaa111'
PYEOF
git add -A; git_commit "two siblings branch from aaa111: two heads, plus a revision-less __init__.py"
git push -q origin alembic-branch
set_pr 4 master alembic-branch

if OUT=$("$CHECK" 4 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2 for Alembic multi-head, got $RC (output: $OUT)"
echo "$OUT" | grep -q "multi-head DAG (2 heads)" || red "multi-head detail missing"
green "Alembic multi-head DAG → exit 2 (revision-less __init__.py doesn't crash the script)"

# Merge revision joins the heads → back to clean
git checkout -q alembic-branch
cat > alembic/versions/merge.py <<'PYEOF'
revision = 'merge444'
down_revision = ('bbb222', 'ccc333')
PYEOF
git add -A; git_commit "merge revision joins the two heads"
git push -q origin alembic-branch

if OUT=$("$CHECK" 4); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "expected exit 0 after alembic merge revision, got $RC"
green "alembic merge revision resolves the multi-head"

# ============================================================================
heading "Test 5: no migration files in the union → exit 4"
# ============================================================================
git checkout -q master
git checkout -q -b no-migrations-branch
echo "docs only" > NOTES.md
git add -A; git_commit "no migration touch"
git push -q origin no-migrations-branch

BARE_ORIGIN="$TEST_DIR/bare-origin.git"
BARE_CLONE="$TEST_DIR/bare-clone"
git init -q --bare -b master "$BARE_ORIGIN"
git init -q -b master "$BARE_CLONE"
git -C "$BARE_CLONE" remote add origin "$BARE_ORIGIN"
echo "hi" > "$BARE_CLONE/README.md"
git -C "$BARE_CLONE" add -A
git -C "$BARE_CLONE" -c user.email=t@t -c user.name=t commit -q -m init
git -C "$BARE_CLONE" push -q origin master
git -C "$BARE_CLONE" checkout -q -b no-mig
echo "more" >> "$BARE_CLONE/README.md"
git -C "$BARE_CLONE" add -A
git -C "$BARE_CLONE" -c user.email=t@t -c user.name=t commit -q -m "still no migrations"
git -C "$BARE_CLONE" push -q origin no-mig
set_pr 5 master no-mig

cd "$BARE_CLONE"
if OUT=$("$CHECK" 5 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 4 ] || red "expected exit 4 for no-migrations, got $RC"
echo "$OUT" | grep -q "skipped" || red "skip message missing"
green "no migration files in union → exit 4"
cd "$CLONE"

# ============================================================================
heading "Test 6: --post idempotency — unchanged verdict skips, changed verdict re-posts"
# ============================================================================
: > "$GH_LOG"
"$CHECK" 2 --post >/dev/null 2>&1 || true
grep -q "pr comment" "$GH_LOG" || red "expected first --post to comment"
green "--post posts the verdict comment"

: > "$GH_LOG"
"$CHECK" 2 --post >/dev/null 2>&1 || true
grep -q "pr comment" "$GH_LOG" && red "unchanged verdict re-posted a comment"
green "unchanged verdict on re-run: --post stays silent"

# ============================================================================
heading "Test 7: swarm-merge migration gate — refuses, --override-migration-gate proceeds"
# ============================================================================
# issue #2 → PR #2 (the Flyway dup-version PR from Test 2; pr_num extraction
# in the gh stub picks the first numeric arg, so issue# == PR# here)
: > "$GH_LOG"
if "$MERGE" 2 >/dev/null 2>&1; then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge should refuse on migration collision"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite migration collision"
green "migration collision refuses merge, gh pr merge never called"

: > "$GH_LOG"
if "$MERGE" 2 --override-migration-gate >/dev/null 2>&1; then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "override-migration-gate merge failed (rc=$RC)"
grep -q "pr merge 2" "$GH_LOG" || red "gh pr merge not called under --override-migration-gate"
green "--override-migration-gate proceeds to merge"

: > "$GH_LOG"
if MIGRATION_GATE=0 "$MERGE" 2 >/dev/null 2>&1; then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "MIGRATION_GATE=0 should skip the gate and merge (rc=$RC)"
grep -q "pr merge 2" "$GH_LOG" || red "gh pr merge not called with MIGRATION_GATE=0"
green "MIGRATION_GATE=0 kill switch skips the gate"

# ============================================================================
heading "Test 8: out-of-order Flyway merge (#556) — PR adds V3 below base max V5 → exit 3"
# ============================================================================
# Dedicated fixture repo (clean V1/V2/V5 base) rather than reusing $CLONE,
# which has accumulated unrelated collisions from earlier tests by now.
OOO_ORIGIN="$TEST_DIR/ooo-origin.git"
OOO_CLONE="$TEST_DIR/ooo-clone"
git init -q --bare -b master "$OOO_ORIGIN"
git init -q -b master "$OOO_CLONE"
git -C "$OOO_CLONE" remote add origin "$OOO_ORIGIN"
ooo_commit() { git -C "$OOO_CLONE" -c user.email=t@t -c user.name=t commit -q -m "$1"; }

mkdir -p "$OOO_CLONE/$MIG"
echo "select 1;" > "$OOO_CLONE/$MIG/V1__one.sql"
echo "select 2;" > "$OOO_CLONE/$MIG/V2__two.sql"
echo "select 5;" > "$OOO_CLONE/$MIG/V5__five.sql"
git -C "$OOO_CLONE" add -A; ooo_commit "base: V1, V2, V5"
git -C "$OOO_CLONE" push -q origin master

git -C "$OOO_CLONE" checkout -q -b ooo-branch master
echo "select 3;" > "$OOO_CLONE/$MIG/V3__three.sql"
git -C "$OOO_CLONE" add -A; ooo_commit "worker adds V3, unaware master already merged V5"
git -C "$OOO_CLONE" push -q origin ooo-branch
set_pr 20 master ooo-branch

cd "$OOO_CLONE"
if OUT=$("$CHECK" 20 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 3 ] || red "expected exit 3 for out-of-order, got $RC (output: $OUT)"
echo "$OUT" | grep -q "verdict: out-of-order" || red "verdict line missing"
echo "$OUT" | grep -qF "$MIG/V3__three.sql (V3)" || red "offending file not named"
echo "$OUT" | grep -q "base tip's max version (V5" || red "base max (V5) not reported"
echo "$OUT" | grep -q "next free version: V6" || red "expected next free V6 (max of V1,V2,V3,V5 + 1)"
echo "$OUT" | grep -qF "git mv $MIG/V3__three.sql $MIG/V6__three.sql" || red "git mv line missing or wrong"
echo "$OUT" | grep -qF "git commit -m \"fix(migration): renumber to V6, below base tip max V5 on master\"" \
    || red "commit line missing"
echo "$OUT" | grep -qF "git push origin ooo-branch" || red "push line must target the PR head branch"
green "out-of-order Flyway merge → exit 3, names V3, base max V5, suggested V6, recipe verbatim"

# ============================================================================
heading "Test 9: PR adds V6 on a base with max V5 → clean"
# ============================================================================
git -C "$OOO_CLONE" checkout -q -b clean-higher master
echo "select 6;" > "$OOO_CLONE/$MIG/V6__six.sql"
git -C "$OOO_CLONE" add -A; ooo_commit "clean: V6 above base max V5"
git -C "$OOO_CLONE" push -q origin clean-higher
set_pr 21 master clean-higher

if OUT=$("$CHECK" 21); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "expected exit 0 for a PR above base max, got $RC"
echo "$OUT" | grep -q "verdict: clean" || red "verdict line missing"
green "PR adds V6 above base max V5 → clean"

# ============================================================================
heading "Test 10: MIGRATION_ALLOW_OUT_OF_ORDER=1 downgrades out-of-order to a warning, exit 0"
# ============================================================================
if OUT=$(MIGRATION_ALLOW_OUT_OF_ORDER=1 "$CHECK" 20 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "expected exit 0 under MIGRATION_ALLOW_OUT_OF_ORDER=1, got $RC"
echo "$OUT" | grep -q "verdict: clean" || red "allowed out-of-order should read clean (#1069): $OUT"
echo "$OUT" | grep -q "^Allowed: MIGRATION_ALLOW_OUT_OF_ORDER=1.*downgraded to a warning" || red "Allowed note missing: $OUT"
echo "$OUT" | grep -q "git mv" && red "no renumber recipe when out-of-order is allowed: $OUT"
if OUT=$(MIGRATION_OUT_OF_ORDER_OK=1 "$CHECK" 20 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "MIGRATION_OUT_OF_ORDER_OK=1 alias should allow too, got $RC"
green "MIGRATION_ALLOW_OUT_OF_ORDER=1 (and alias MIGRATION_OUT_OF_ORDER_OK=1): one Allowed line, exit 0"
# ============================================================================
heading "Test 10b: dotted-version out-of-order (#556 self-review) — V5.1 after base's V5.2 → exit 3"
# ============================================================================
# Self-review finding on this PR: comparing only the integer prefix would
# treat V5.1 and V5.2 as equal (both "5"), missing a real out-of-order
# merge. Base tip's max FULL version is 5.2; a PR adding 5.1 must still be
# caught even though its integer prefix (5) is not below the base's own
# integer prefix (5). Own dedicated fixture, not reusing $OOO_ORIGIN/$OOO_CLONE,
# so Tests 11-12's master/ooo-branch state is untouched.
DOT_ORIGIN="$TEST_DIR/dot-origin.git"
DOT_CLONE="$TEST_DIR/dot-clone"
git init -q --bare -b master "$DOT_ORIGIN"
git init -q -b master "$DOT_CLONE"
git -C "$DOT_CLONE" remote add origin "$DOT_ORIGIN"
dot_commit() { git -C "$DOT_CLONE" -c user.email=t@t -c user.name=t commit -q -m "$1"; }

mkdir -p "$DOT_CLONE/$MIG"
echo "select 5;"  > "$DOT_CLONE/$MIG/V5__five.sql"
echo "select 52;" > "$DOT_CLONE/$MIG/V5.2__five-two.sql"
git -C "$DOT_CLONE" add -A; dot_commit "base: V5, V5.2"
git -C "$DOT_CLONE" push -q origin master

git -C "$DOT_CLONE" checkout -q -b dot-branch master
echo "select 51;" > "$DOT_CLONE/$MIG/V5.1__five-one.sql"
git -C "$DOT_CLONE" add -A; dot_commit "worker adds V5.1, unaware master already merged V5.2"
git -C "$DOT_CLONE" push -q origin dot-branch
set_pr 22 master dot-branch

cd "$DOT_CLONE"
if OUT=$("$CHECK" 22 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 3 ] || red "expected exit 3 for dotted out-of-order (V5.1 after base V5.2), got $RC (output: $OUT)"
echo "$OUT" | grep -q "verdict: out-of-order" || red "verdict line missing"
echo "$OUT" | grep -qF "$MIG/V5.1__five-one.sql (V5.1)" || red "offending file not named with full dotted version"
echo "$OUT" | grep -q "base tip's max version (V5.2" || red "base max full version (V5.2) not reported"
green "dotted-version out-of-order caught: V5.1 after base's V5.2 — full-version compare, not just the integer prefix"

# ============================================================================
heading "Test 10c: collision wins over out-of-order when a PR has both (#556 self-review)"
# ============================================================================
# review focus #1 asked for a test where ONE PR's head carries both a
# same-version collision (V5, different filename from the base's V5) and
# an unrelated out-of-order file (V3, no base claimant) at once. The
# per-version exclusion (COLLIDED_VERSIONS) only keeps V5 out of the
# out-of-order list — it does not change the overall verdict. The overall
# verdict/exit code must still read "collision" (collision wins, exit 2,
# never double-counted as 3), while V3 is still surfaced in the body so
# the recipe isn't silently dropped.
COL_ORIGIN="$TEST_DIR/col-origin.git"
COL_CLONE="$TEST_DIR/col-clone"
git init -q --bare -b master "$COL_ORIGIN"
git init -q -b master "$COL_CLONE"
git -C "$COL_CLONE" remote add origin "$COL_ORIGIN"
col_commit() { git -C "$COL_CLONE" -c user.email=t@t -c user.name=t commit -q -m "$1"; }

mkdir -p "$COL_CLONE/$MIG"
echo "select 1;" > "$COL_CLONE/$MIG/V1__one.sql"
echo "select 2;" > "$COL_CLONE/$MIG/V2__two.sql"
echo "select 5;" > "$COL_CLONE/$MIG/V5__five.sql"
git -C "$COL_CLONE" add -A; col_commit "base: V1, V2, V5"
git -C "$COL_CLONE" push -q origin master

git -C "$COL_CLONE" checkout -q -b mixed-branch master
echo "select 5 dup;" > "$COL_CLONE/$MIG/V5__five-dup.sql"    # collision on V5
echo "select 3;"     > "$COL_CLONE/$MIG/V3__three.sql"       # independently out-of-order
git -C "$COL_CLONE" add -A; col_commit "worker ships a colliding V5 AND an unrelated out-of-order V3"
git -C "$COL_CLONE" push -q origin mixed-branch
set_pr 23 master mixed-branch

cd "$COL_CLONE"
if OUT=$("$CHECK" 23 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2 (collision wins) when a PR has both, got $RC (output: $OUT)"
echo "$OUT" | grep -q "verdict: collision" || red "verdict should read collision, not out-of-order, when both are present"
echo "$OUT" | grep -qF "V5 claimed by:" || red "the V5 collision itself must still be reported"
echo "$OUT" | grep -qF "$MIG/V3__three.sql (V3)" || red "the unrelated V3 out-of-order file must still be surfaced, not swallowed by the collision verdict"
green "collision wins over out-of-order in the overall verdict, while an unrelated out-of-order file is still surfaced"

# swarm-merge.sh's own migration-collision-check.sh call fetches base/head
# from the CURRENT directory's "origin" remote — stay in $OOO_CLONE (whose
# origin is $OOO_ORIGIN, holding master/ooo-branch) rather than $CLONE
# (whose origin is the unrelated $ORIGIN fixture) for Tests 11-12.
cd "$OOO_CLONE"

# ============================================================================
heading "Test 10e: timestamp versions (#1053) — older timestamp below base max is never out-of-order"
# ============================================================================
STAMP_ORIGIN="$TEST_DIR/stamp-origin.git"
STAMP_CLONE="$TEST_DIR/stamp-clone"
git init -q --bare -b master "$STAMP_ORIGIN"
git init -q -b master "$STAMP_CLONE"
git -C "$STAMP_CLONE" remote add origin "$STAMP_ORIGIN"
stamp_commit() { git -C "$STAMP_CLONE" -c user.email=t@t -c user.name=t commit -q -m "$1"; }
mkdir -p "$STAMP_CLONE/$MIG"
echo "select 1;" > "$STAMP_CLONE/$MIG/V20200101090000__a.sql"
echo "select 2;" > "$STAMP_CLONE/$MIG/V20200101100000__b.sql"
git -C "$STAMP_CLONE" add -A; stamp_commit "base: two timestamp migrations"
git -C "$STAMP_CLONE" push -q origin master

git -C "$STAMP_CLONE" checkout -q -b ts-older master
echo "select 3;" > "$STAMP_CLONE/$MIG/V20200101093000__older.sql"
git -C "$STAMP_CLONE" add -A; stamp_commit "worker started earlier: timestamp below base max"
git -C "$STAMP_CLONE" push -q origin ts-older
set_pr 30 master ts-older
cd "$STAMP_CLONE"
# Without the flag (and no outOfOrder config in this fixture) the check is unchanged: exit 3.
if OUT=$("$CHECK" 30 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 3 ] || red "flag unset, no outOfOrder config: expected exit 3, got $RC (output: $OUT)"
if OUT=$(MIGRATION_ORDER=timestamp "$CHECK" 30 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "MIGRATION_ORDER=timestamp: expected exit 0, got $RC (output: $OUT)"
echo "$OUT" | grep -q "verdict: clean" || red "expected verdict clean (output: $OUT)"
green "timestamp below base max → clean with MIGRATION_ORDER=timestamp, unchanged without"

heading "Test 10f: timestamp collision still refuses, recipe hands out a timestamp not max+1"
git -C "$STAMP_CLONE" checkout -q -b ts-dup master
echo "select 9;" > "$STAMP_CLONE/$MIG/V20200101100000__dup.sql"
git -C "$STAMP_CLONE" add -A; stamp_commit "same timestamp as base"
git -C "$STAMP_CLONE" push -q origin ts-dup
set_pr 31 master ts-dup
if OUT=$(MIGRATION_ORDER=timestamp "$CHECK" 31 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "identical timestamp must still collide, got $RC (output: $OUT)"
echo "$OUT" | grep -qE "next free version: V[0-9]{14}\b" || red "recipe must suggest a 14-digit timestamp when the base uses 14 (output: $OUT)"
echo "$OUT" | grep -qE "next free version: V2020010110000[0-9]\b" && red "recipe must not be max+1 of a timestamp (output: $OUT)"
green "identical timestamp → exit 2 with a timestamp-shaped remediation"

heading "Test 10f2: 12-digit project (V<yyyyMMddHHmm>) — recipe stays 12 digits"
S12_ORIGIN="$TEST_DIR/stamp12-origin.git"; S12_CLONE="$TEST_DIR/stamp12-clone"
git init -q --bare -b master "$S12_ORIGIN"; git init -q -b master "$S12_CLONE"
git -C "$S12_CLONE" remote add origin "$S12_ORIGIN"
mkdir -p "$S12_CLONE/$MIG"; echo "select 1;" > "$S12_CLONE/$MIG/V202611261200__a.sql"
git -C "$S12_CLONE" add -A; git -C "$S12_CLONE" -c user.email=t@t -c user.name=t commit -q -m base
git -C "$S12_CLONE" push -q origin master
git -C "$S12_CLONE" checkout -q -b s12-dup master
echo "select 2;" > "$S12_CLONE/$MIG/V202611261200__dup.sql"
git -C "$S12_CLONE" add -A; git -C "$S12_CLONE" -c user.email=t@t -c user.name=t commit -q -m dup
git -C "$S12_CLONE" push -q origin s12-dup
set_pr 32 master s12-dup
cd "$S12_CLONE"
if OUT=$(MIGRATION_ORDER=timestamp "$CHECK" 32 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "12-digit duplicate must collide, got $RC (output: $OUT)"
echo "$OUT" | grep -qE "next free version: V[0-9]{12}\b" || red "recipe must stay 12 digits for a 12-digit project (output: $OUT)"
green "12-digit project gets a 12-digit remediation"

heading "Test 10g: sequential base is unchanged when MIGRATION_ORDER is unset (Test 8 still exits 3)"
cd "$OOO_CLONE"
if OUT=$("$CHECK" 20 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 3 ] || red "sequential out-of-order must still exit 3 by default, got $RC"
green "sequential behaviour unchanged"

# ============================================================================
heading "Test 10d: in_base() SIGPIPE race (#648) — docs-only PR against a large base is clean every time"
# ============================================================================
# #648: in_base() used to be "printf '%s\n' \"\$BASE_FLYWAY\" | grep -qxF --
# \"\$1\"" — grep -q exits on its first match while printf may still be
# writing the rest of a long BASE_FLYWAY, so printf can get SIGPIPE (141);
# under `set -o pipefail` that 141 outranks grep's own exit 0 (pipefail
# reports the rightmost NON-ZERO exit status across the pipeline, not
# simply the last command's), so a real base-side file reads back as
# head-only at random and gets misreported as out-of-order (exit 3). A
# single small fixture rarely has enough base-side files for the race to
# fire, so this uses a wide base (a few hundred files) and many repeated
# runs — a docs-only PR must be clean (exit 0) on every single run, never
# flipping to exit 3.
RACE_ORIGIN="$TEST_DIR/race-origin.git"
RACE_CLONE="$TEST_DIR/race-clone"
git init -q --bare -b master "$RACE_ORIGIN"
git init -q -b master "$RACE_CLONE"
git -C "$RACE_CLONE" remote add origin "$RACE_ORIGIN"
race_commit() { git -C "$RACE_CLONE" -c user.email=t@t -c user.name=t commit -q -m "$1"; }

mkdir -p "$RACE_CLONE/$MIG"
for i in $(seq 1 300); do
    echo "select $i;" > "$RACE_CLONE/$MIG/V${i}__migration_number_${i}_does_a_thing.sql"
done
git -C "$RACE_CLONE" add -A; race_commit "base: V1..V300"
git -C "$RACE_CLONE" push -q origin master

git -C "$RACE_CLONE" checkout -q -b race-docs-branch master
echo "docs only, no migration touch" > "$RACE_CLONE/NOTES.md"
git -C "$RACE_CLONE" add -A; race_commit "docs-only change, no migration file"
git -C "$RACE_CLONE" push -q origin race-docs-branch
set_pr 30 master race-docs-branch

cd "$RACE_CLONE"
RACE_ITERS=30
for i in $(seq 1 "$RACE_ITERS"); do
    rc=0
    OUT=$("$CHECK" 30 2>&1) || rc=$?
    [ "$rc" -eq 0 ] || red "iteration $i: expected exit 0 for a docs-only PR against a 300-file base, got $rc (output: $OUT)"
done
green "docs-only PR against a 300-file base: clean (exit 0) on every one of $RACE_ITERS runs — no SIGPIPE-race false positive"
cd "$OOO_CLONE"

# ============================================================================
heading "Test 11: swarm-merge migration gate — out-of-order refuses plain and --auto-low"
# ============================================================================
# Both refusal paths run BEFORE the override-proceeds test below, which
# actually merges and deletes the real remote branch (swarm-merge.sh issue
# #489: no --delete-branch on `gh pr merge`, but it does run a real `git
# push origin --delete` right after) — once that lands, ooo-branch is gone
# from $OOO_ORIGIN and a later fetch-based check would fail for the wrong
# reason.
: > "$GH_LOG"
if OUT=$("$MERGE" 20 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge should refuse on an out-of-order Flyway merge"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite the out-of-order verdict"
echo "$OUT" | grep -qi "out-of-order" || red "refusal message should name the out-of-order verdict"
green "out-of-order merge refuses merge, gh pr merge never called"

# Gates 0 (authorship), 1 (rating marker), 3 (review decision), 4 (base
# branch), 5 (draft) all clear on the gh stub's defaults, so --auto-low
# reaches the migration gate (which runs before the CI wait) and refuses
# there, the same gate plain swarm-merge.sh refuses at above.
: > "$GH_LOG"
if OUT=$("$MERGE" 20 --auto-low 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "swarm-merge --auto-low should refuse the out-of-order PR #20"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite the out-of-order verdict"
echo "$OUT" | grep -qi "out-of-order" || red "--auto-low refusal message should name the out-of-order verdict"
green "--auto-low refuses on out-of-order Flyway merge, gh pr merge never called"

# ============================================================================
heading "Test 12: swarm-merge migration gate — --override-migration-gate proceeds despite out-of-order"
# ============================================================================
: > "$GH_LOG"
if "$MERGE" 20 --override-migration-gate >/dev/null 2>&1; then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "override-migration-gate merge failed on out-of-order PR (rc=$RC)"
grep -q "pr merge 20" "$GH_LOG" || red "gh pr merge not called under --override-migration-gate"
green "--override-migration-gate proceeds to merge despite out-of-order"
cd "$CLONE"

# ============================================================================
heading "Test 12b: project runs Flyway outOfOrder (#1069) — timestamp versions merge in any order"
# ============================================================================
# corpusminder-spring shape: V<yyyyMMddHHmm> versions, spring.flyway.out-of-order
# in application.yml and outOfOrder = true in build.gradle.kts's flyway {} block.
TS_ORIGIN="$TEST_DIR/ts-origin.git"
TS_CLONE="$TEST_DIR/ts-clone"
git init -q --bare -b master "$TS_ORIGIN"
git init -q -b master "$TS_CLONE"
git -C "$TS_CLONE" remote add origin "$TS_ORIGIN"
ts_commit() { git -C "$TS_CLONE" -c user.email=t@t -c user.name=t commit -q -m "$1"; }
mkdir -p "$TS_CLONE/$MIG"
echo "select 1;" > "$TS_CLONE/$MIG/V554__legacy.sql"
echo "select 2;" > "$TS_CLONE/$MIG/V202611261200__newest.sql"
printf 'spring:\n  flyway:\n    # comment first\n    out-of-order: true\n' > "$TS_CLONE/src/main/resources/application.yml"
git -C "$TS_CLONE" add -A; ts_commit "base: V554 + V202611261200, flyway out-of-order"
git -C "$TS_CLONE" push -q origin master
cd "$TS_CLONE"

# (a) lower stamp merging after a higher one → allowed, exit 0, one Allowed line
git -C "$TS_CLONE" checkout -q -b ts-lower master
echo "select 3;" > "$TS_CLONE/$MIG/V202611250900__older_stamp.sql"
git -C "$TS_CLONE" add -A; ts_commit "PR stamped earlier than master's newest"
git -C "$TS_CLONE" push -q origin ts-lower
set_pr 50 master ts-lower
if OUT=$("$CHECK" 50 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "outOfOrder project + lower stamp: expected exit 0, got $RC ($OUT)"
echo "$OUT" | grep -q "verdict: clean" || red "expected verdict clean: $OUT"
[ "$(echo "$OUT" | grep -c '^Allowed: ')" -eq 1 ] || red "expected exactly one Allowed line: $OUT"
echo "$OUT" | grep -qF "Allowed: the project runs Flyway outOfOrder (src/main/resources/application.yml on master)" \
    || red "Allowed line must name the config file: $OUT"
echo "$OUT" | grep -qF "$MIG/V202611250900__older_stamp.sql" || red "Allowed line should name the file: $OUT"
echo "$OUT" | grep -q "git mv" && red "no renumber recipe when allowed: $OUT"
green "(a) outOfOrder project (application.yml) + lower stamp → exit 0, one Allowed line"

# MIGRATION_ALLOW_OUT_OF_ORDER=0 forces the check back on
if OUT=$(MIGRATION_ALLOW_OUT_OF_ORDER=0 "$CHECK" 50 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 3 ] || red "MIGRATION_ALLOW_OUT_OF_ORDER=0 must force exit 3, got $RC ($OUT)"
green "MIGRATION_ALLOW_OUT_OF_ORDER=0 overrides auto-detection → exit 3"

# (b) exact duplicate version in the same project → still exit 2
git -C "$TS_CLONE" checkout -q -b ts-dup master
echo "select 4;" > "$TS_CLONE/$MIG/V202611261200__same_minute.sql"
git -C "$TS_CLONE" add -A; ts_commit "PR picks master's exact stamp"
git -C "$TS_CLONE" push -q origin ts-dup
set_pr 51 master ts-dup
if OUT=$("$CHECK" 51 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "outOfOrder project + exact duplicate: expected exit 2, got $RC ($OUT)"
echo "$OUT" | grep -q "verdict: collision" || red "expected verdict collision: $OUT"
green "(b) outOfOrder project + exact duplicate version → still exit 2"

# Gradle-only detection: flyway {} block in build.gradle.kts, application.yml says nothing
git -C "$TS_CLONE" checkout -q master
printf 'spring:\n  flyway:\n    enabled: true\n' > "$TS_CLONE/src/main/resources/application.yml"
printf 'flyway {\n    url = "jdbc:postgresql://localhost/x"\n    outOfOrder = true\n}\n' > "$TS_CLONE/build.gradle.kts"
git -C "$TS_CLONE" add -A; ts_commit "config moves to build.gradle.kts"
git -C "$TS_CLONE" push -q origin master
if OUT=$("$CHECK" 50 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "build.gradle.kts outOfOrder = true should be detected, got $RC ($OUT)"
echo "$OUT" | grep -qF "(build.gradle.kts on master)" || red "Allowed line must name build.gradle.kts: $OUT"
green "build.gradle.kts flyway { outOfOrder = true } detected"

# (c) project without outOfOrder (commented-out lines don't count) → still exit 3
printf 'spring:\n  flyway:\n    # out-of-order: true\n' > "$TS_CLONE/src/main/resources/application.yml"
printf 'flyway {\n    // outOfOrder = true\n}\n' > "$TS_CLONE/build.gradle.kts"
git -C "$TS_CLONE" add -A; ts_commit "outOfOrder only in comments"
git -C "$TS_CLONE" push -q origin master
if OUT=$("$CHECK" 50 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 3 ] || red "project without outOfOrder: expected exit 3, got $RC ($OUT)"
echo "$OUT" | grep -q "verdict: out-of-order" || red "expected verdict out-of-order: $OUT"
green "(c) project without outOfOrder (commented lines ignored) → still exit 3"

# swarm-merge plain path merges the outOfOrder project's lower-stamp PR with no override
printf 'spring.flyway.out-of-order=true\n' > "$TS_CLONE/src/main/resources/application-prod.properties"
git -C "$TS_CLONE" add -A; ts_commit "properties file turns it on"
git -C "$TS_CLONE" push -q origin master
: > "$GH_LOG"
if OUT=$("$MERGE" 50 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "swarm-merge should merge an allowed out-of-order PR without override (rc=$RC): $OUT"
grep -q "pr merge 50" "$GH_LOG" || red "gh pr merge not called for allowed out-of-order PR"
echo "$OUT" | grep -q "migration gate: clean" || red "swarm-merge should report the gate clean: $OUT"
green "swarm-merge merges an outOfOrder project's lower-stamp PR, no --override-migration-gate"
cd "$CLONE"

# ============================================================================
heading "Test 13: --against-open-prs — two open PRs claiming the same version (#633)"
# ============================================================================
# Each PR passes the base-vs-head check alone; only the open-PR comparison
# sees that they collide. Fresh fixture repo so the earlier tests' state
# can't leak in.
OP_ORIGIN="$TEST_DIR/op-origin.git"; OP_CLONE="$TEST_DIR/op-clone"
git init -q --bare -b master "$OP_ORIGIN"
git init -q -b master "$OP_CLONE"
git -C "$OP_CLONE" remote add origin "$OP_ORIGIN"
op_commit() { git -C "$OP_CLONE" -c user.email=t@t -c user.name=t commit -q -m "$1"; }
mkdir -p "$OP_CLONE/db/migration" "$OP_CLONE/app/alembic/versions"
echo "select 1;" > "$OP_CLONE/db/migration/V1__init.sql"
printf 'revision = "0117"\ndown_revision = None\n' > "$OP_CLONE/app/alembic/versions/0117_base.py"
git -C "$OP_CLONE" add -A; op_commit init; git -C "$OP_CLONE" push -q origin master
op_branch() {  # op_branch <branch> <path> <content>
    git -C "$OP_CLONE" checkout -q -b "$1" master
    mkdir -p "$(dirname "$OP_CLONE/$2")"; printf '%b' "$3" > "$OP_CLONE/$2"
    git -C "$OP_CLONE" add -A; op_commit "$1"; git -C "$OP_CLONE" push -q origin "$1"
}
op_branch fly-a db/migration/V2__a.sql "select 2;\n"
op_branch fly-b db/migration/V2__b.sql "select 3;\n"
op_branch fly-c db/migration/V3__c.sql "select 4;\n"
op_branch alem-a app/alembic/versions/0118_a.py 'revision = "0118"\ndown_revision = "0117"\n'
op_branch alem-b app/alembic/versions/0118_b.py 'revision = "0118"\ndown_revision = "0117"\n'
op_branch docs-only NOTES.md "hi\n"
# GitHub exposes every PR head as refs/pull/<N>/head; mirror that in the fixture origin.
for pair in 41:fly-a 42:fly-b 43:fly-c 44:alem-a 45:alem-b 46:docs-only; do
    git -C "$OP_CLONE" push -q origin "refs/heads/${pair#*:}:refs/pull/${pair%%:*}/head"
done
cat > "$GH_PR_LIST" <<'JSON'
[
 {"number":41,"baseRefName":"master","headRefName":"fly-a","files":[{"path":"db/migration/V2__a.sql"}]},
 {"number":42,"baseRefName":"master","headRefName":"fly-b","files":[{"path":"db/migration/V2__b.sql"}]},
 {"number":43,"baseRefName":"master","headRefName":"fly-c","files":[{"path":"db/migration/V3__c.sql"}]},
 {"number":44,"baseRefName":"master","headRefName":"alem-a","files":[{"path":"app/alembic/versions/0118_a.py"}]},
 {"number":45,"baseRefName":"master","headRefName":"alem-b","files":[{"path":"app/alembic/versions/0118_b.py"}]},
 {"number":46,"baseRefName":"master","headRefName":"docs-only","files":[{"path":"NOTES.md"}]}
]
JSON
cd "$OP_CLONE"

if OUT=$("$CHECK" --against-open-prs 41 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 6 ] || red "expected exit 6 for Flyway V2 claimed by two open PRs, got $RC ($OUT)"
echo "$OUT" | grep -q "open-pr-clash" || red "verdict line missing"
echo "$OUT" | grep -q "Flyway V2 is added by:" || red "clashing version not named"
echo "$OUT" | grep -q "PR #41" && echo "$OUT" | grep -q "PR #42" || red "both PRs must be named"
echo "$OUT" | grep -qi "merges first keeps the number" || red "first-merger-keeps-it guidance missing"
green "Flyway clash between open PRs → exit 6, both PRs named"

if OUT=$("$CHECK" --against-open-prs 43 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "PR #43 (V3, unique) must be clean, got $RC ($OUT)"
if OUT=$("$CHECK" --against-open-prs 46 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "docs-only PR #46 must be clean, got $RC ($OUT)"
green "unique version and docs-only PR → exit 0"

if OUT=$("$CHECK" --against-open-prs 44 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 6 ] || red "expected exit 6 for Alembic 0118 claimed twice, got $RC ($OUT)"
echo "$OUT" | grep -q "Alembic revision 0118 is added by:" || red "alembic clash not named"
green "Alembic revision clash between open PRs → exit 6"

if OUT=$("$CHECK" --against-open-prs 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 6 ] || red "all-pairs scan should exit 6, got $RC"
echo "$OUT" | grep -q "Flyway V2" && echo "$OUT" | grep -q "Alembic revision 0118" || red "all-pairs scan must list both clashes"
echo "$OUT" | grep -q "V3" && red "all-pairs scan must not list the unique V3"
green "no-PR# form scans every open pair"

# A version already on the base is not "new": PR #47 touching the existing V1 is ignored.
op_branch touch-v1 db/migration/V1__init.sql "select 1; -- edited\n"
for n in 47 48; do git -C "$OP_CLONE" push -q origin "refs/heads/touch-v1:refs/pull/$n/head"; done
jq '. + [{"number":47,"baseRefName":"master","headRefName":"touch-v1","files":[{"path":"db/migration/V1__init.sql"}]},
         {"number":48,"baseRefName":"master","headRefName":"touch-v1","files":[{"path":"db/migration/V1__init.sql"}]}]' \
    "$GH_PR_LIST" > "$GH_PR_LIST.tmp" && mv "$GH_PR_LIST.tmp" "$GH_PR_LIST"
if OUT=$("$CHECK" --against-open-prs 47 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "editing an existing base migration must not count as a clash, got $RC ($OUT)"
green "files already on base are not 'new' → exit 0"

# Equivalent spellings of one version collide (main check normalises via ver_key).
op_branch fly-d db/migration/V4__d.sql "select 5;\n"
op_branch fly-e db/migration/V4.0__e.sql "select 6;\n"
op_branch fly-f db/migration/V04__f.sql "select 7;\n"
for pair in 49:fly-d 50:fly-e 51:fly-f; do
    git -C "$OP_CLONE" push -q origin "refs/heads/${pair#*:}:refs/pull/${pair%%:*}/head"
done
jq '. + [{"number":49,"baseRefName":"master","headRefName":"fly-d","files":[{"path":"db/migration/V4__d.sql"}]},
         {"number":50,"baseRefName":"master","headRefName":"fly-e","files":[{"path":"db/migration/V4.0__e.sql"}]},
         {"number":51,"baseRefName":"master","headRefName":"fly-f","files":[{"path":"db/migration/V04__f.sql"}]}]' \
    "$GH_PR_LIST" > "$GH_PR_LIST.tmp" && mv "$GH_PR_LIST.tmp" "$GH_PR_LIST"
if OUT=$("$CHECK" --against-open-prs 49 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 6 ] || red "V4 vs V4.0 vs V04 across open PRs must clash, got $RC ($OUT)"
for n in 49 50 51; do echo "$OUT" | grep -q "PR #$n" || red "PR #$n missing from the V4 clash: $OUT"; done
green "V4 / V4.0 / V04 in different open PRs are one version → exit 6"

if "$CHECK" --against-open-prs --ref HEAD >/dev/null 2>&1; then red "--against-open-prs with --ref must be rejected"; fi
if "$CHECK" --against-open-prs 41 --post >/dev/null 2>&1; then red "--against-open-prs with --post must be rejected"; fi
green "--against-open-prs rejects --ref and --post"

# #713: `gh pr list --json files` truncates; a PR at the cap is re-read via `gh pr diff --name-only`.
# PR 41's list shows only docs (truncated, cap forced to 2); the diff shows the V2 migration.
export GH_PR_DIFF_OUT="$TEST_DIR/pr-diff.txt"
printf 'README.md\ndb/migration/V2__a.sql\n' > "$GH_PR_DIFF_OUT"
cat > "$GH_PR_LIST" <<'JSON'
[
 {"number":41,"baseRefName":"master","headRefName":"fly-a","files":[{"path":"README.md"},{"path":"NOTES.md"}]},
 {"number":42,"baseRefName":"master","headRefName":"fly-b","files":[{"path":"db/migration/V2__b.sql"}]}
]
JSON
if OUT=$("$CHECK" --against-open-prs 42 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "without the cap, truncated PR 41 hides the clash; expected 0, got $RC ($OUT)"
if OUT=$(MIGRATION_PR_FILES_CAP=2 "$CHECK" --against-open-prs 42 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 6 ] || red "PR at the file cap must be re-read via gh pr diff and clash, got $RC ($OUT)"
if OUT=$(GH_PR_DIFF_FAIL=1 MIGRATION_PR_FILES_CAP=2 "$CHECK" --against-open-prs 42 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "failed gh pr diff must degrade to the truncated list, got $RC ($OUT)"
echo "$OUT" | grep -q "WARN: PR #41 lists >=2 files" || red "expected the truncation WARN: $OUT"
green "PRs at the file cap fall back to gh pr diff; warn when that fails"

# --help must list every exit code, including the last ("1  error").
"$CHECK" --help | grep -q '1  error' || red "--help is missing the exit-code 1 line"
green "--help shows every exit code"
echo '[]' > "$GH_PR_LIST"
cd "$CLONE"

# ============================================================================
heading "All migration-collision-check shape tests passed"
green "Flyway dup detection + remediation recipe (loser/next-free/open-PR sweep/internal dup), dotted-version distinctness, out-of-order merge detection + outOfOrder auto-detect / MIGRATION_ALLOW_OUT_OF_ORDER opt-out (#556, #1069), Alembic multi-head, exit 4 skip, --post idempotency, swarm-merge gate + override + kill switch + --auto-low refusal"
echo ""
yellow "Run with KEEP=1 to leave $TEST_DIR for inspection."
