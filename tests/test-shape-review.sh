#!/usr/bin/env bash
#
# test-shape-review.sh — Non-LLM shape tests for the self-review machinery
# (ringer concept #2; docs/ringer-adoptions.md):
#
#   - self-review-pr.sh   verdict parsing, exit codes, --post, idempotency,
#                         WORKER_SELF_REVIEW kill switch
#   - swarm-merge.sh      BLOCK-verdict merge gate + --override-review
#
# Stubs `gh`, `claude`, and `tmux` via PATH override — no GitHub auth, no
# LLM tokens, no tmux server.
set -euo pipefail

green()  { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()    { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
heading(){ printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# merge-ci-gate.sh (failed-check gate) is tested in test-merge-ci-gate.sh; this suite's gh stub has no statusCheckRollup.
export SWARM_MERGE_TEST_HOOKS=1 MERGE_CI_GATE_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fixtures/merge-ci-gate-pass.sh"
REVIEW="$SCRIPT_DIR/../scripts/self-review-pr.sh"
MERGE="$SCRIPT_DIR/../scripts/swarm-merge.sh"
for s in "$REVIEW" "$MERGE"; do
    [ -x "$s" ] || red "not executable: $s"
done

# This suite exercises the self-review verdict gate in isolation; the
# migration-collision gate (#294) is covered by its own
# tests/test-shape-migration-check.sh. Disable it here so the fixture repo
# (which has no real PR base/head branches for migration-collision-check.sh
# to fetch) doesn't trip an unrelated gate.
export MIGRATION_GATE=0

TEST_DIR=$(mktemp -d -t shape-review-XXXXXX)
cleanup() {
    if [ "${KEEP:-0}" = "1" ]; then
        yellow "KEEP=1: leaving $TEST_DIR for inspection"
    else
        rm -rf "$TEST_DIR"
    fi
}
trap cleanup EXIT

# Hermetic cwd (#930): the review script resolves REPO_ROOT from cwd and, for an
# unknown head SHA, fetches from origin. Run everything in a throwaway repo with
# no remote so the fake SHAs below never reach the real checkout or GitHub.
HERMETIC="$TEST_DIR/hermetic-repo"
git init -q "$HERMETIC"
git -C "$HERMETIC" config user.email t@t; git -C "$HERMETIC" config user.name t
git -C "$HERMETIC" commit -q --allow-empty -m init
cd "$HERMETIC"

# ─────────────────────── Stub gh + claude + tmux ───────────────────────────

export GH_LOG="$TEST_DIR/gh.log"
export GH_COMMENTS_FILE="$TEST_DIR/comments.txt"
export CLAUDE_STUB_OUTPUT="$TEST_DIR/review-output.txt"
export GH_PR_JSON_FILE="$TEST_DIR/pr.json"
export CODEX_ARGS_LOG="$TEST_DIR/codex.args"
export CODEX_PAYLOAD_LOG="$TEST_DIR/codex.payload"
export AGY_ARGS_LOG="$TEST_DIR/agy.args"
export AGY_PROMPT_LOG="$TEST_DIR/agy.prompt"
export AGY_FILE_COPY="$TEST_DIR/agy.promptfile"
unset SELF_REVIEW_CMD SELF_REVIEW_MODEL SELF_REVIEW_AGY_INLINE_MAX_BYTES WORKER_CMD WORKER_MODEL SELF_REVIEW_UNSET_API_KEY ANTHROPIC_API_KEY
: > "$GH_COMMENTS_FILE"

mkdir -p "$TEST_DIR/bin"
cat > "$TEST_DIR/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
case "${1:-} ${2:-}" in
    "api repos/{owner}/{repo}/issues/"*) echo "false"; exit 0 ;;
    "pr diff")    echo "diff --git a/f.txt b/f.txt"; exit 0 ;;
    "pr comment") exit 0 ;;
    "pr merge")   exit 0 ;;
    "pr view")
        case "$*" in
            *"--json labels") echo '{"labels":[]}'; exit 0 ;;   # issue #612: hold-label re-read under the lock
            *"--json headRefOid --jq"*) echo "${GH_HEAD:-}"; exit 0 ;;
            *"--json baseRefName"*) echo "${GH_BASE:-}"; exit 0 ;;
            *"--json comments") cat "$GH_PR_JSON_FILE" 2>/dev/null; exit 0 ;;
            *comments,headRefOid*) cat "$GH_PR_JSON_FILE" 2>/dev/null; exit 0 ;;
            *comments*)          cat "$GH_COMMENTS_FILE" 2>/dev/null; exit 0 ;;
            *title,body*)        printf 'Fake PR title\n\nFake PR body\n'; exit 0 ;;
            *state,mergeable*)   echo '{"state":"OPEN","mergeable":"MERGEABLE","headRefName":"fix/issue-9","title":"fake"}'; exit 0 ;;
        esac
        exit 0 ;;
    "issue view")
        case "$*" in
            *closedByPullRequestsReferences*) echo "77"; exit 0 ;;
            *"--json url"*)
                n="${3:-}"
                [[ " ${GH_ISSUES:-} " == *" $n "* ]] || exit 1
                jq -n -c --arg u "https://github.com/o/r/issues/$n" --arg s "${GH_ISSUE_STATE:-OPEN}" --arg b "${GH_ISSUE_BODY-Follow-up to #42}" --arg l "${GH_ISSUE_LABELS:-}" '{url:$u,state:$s,title:"follow-up",body:$b,labels:($l|split(",")|map(select(length>0)|{name:.}))}'; exit 0 ;;
            *state*)                          echo "OPEN"; exit 0 ;;
        esac
        exit 0 ;;
esac
exit 0
EOF
cat > "$TEST_DIR/bin/claude" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null   # consume the payload from stdin
echo "$* | cwd=$PWD" >> "${CLAUDE_ARGS_LOG:-/dev/null}"
echo "key=${ANTHROPIC_API_KEY:-unset}" > "${CLAUDE_ENV_LOG:-/dev/null}"
prev=""; for a in "$@"; do [ "$prev" = "--add-dir" ] && cat "$a/f.txt" >> "${CLAUDE_FILE_LOG:-/dev/null}" 2>/dev/null; prev="$a"; done
cat "$CLAUDE_STUB_OUTPUT"
exit "${CLAUDE_STUB_EXIT:-0}"
EOF
cat > "$TEST_DIR/bin/tmux" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$TEST_DIR/bin/codex" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$CODEX_ARGS_LOG"
cat > "$CODEX_PAYLOAD_LOG"
while [ $# -gt 0 ]; do
    if [ "$1" = "--output-last-message" ]; then
        cp "$CLAUDE_STUB_OUTPUT" "$2"
        break
    fi
    shift
done
# A progress line must never be mistaken for the final verdict.
echo 'APPROVE'
exit "${CODEX_STUB_EXIT:-0}"
EOF
cat > "$TEST_DIR/bin/agy" <<'EOF'
#!/usr/bin/env bash
printf '%s | cwd=%s\n' "$*" "$PWD" > "$AGY_ARGS_LOG"
printf '%s\n' "${!#}" > "$AGY_PROMPT_LOG"
[ -f "$PWD/review-prompt.md" ] && cp "$PWD/review-prompt.md" "$AGY_FILE_COPY" || rm -f "$AGY_FILE_COPY"
cat "$CLAUDE_STUB_OUTPUT"
exit "${AGY_STUB_EXIT:-0}"
EOF
chmod +x "$TEST_DIR/bin/gh" "$TEST_DIR/bin/claude" "$TEST_DIR/bin/codex" "$TEST_DIR/bin/agy" "$TEST_DIR/bin/tmux"
export PATH="$TEST_DIR/bin:$PATH"

# ============================================================================
heading "Test 1: APPROVE verdict → exit 0"
# ============================================================================
printf 'APPROVE\n' > "$CLAUDE_STUB_OUTPUT"
if OUT=$("$REVIEW" 42); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "expected exit 0 for APPROVE, got $RC"
echo "$OUT" | grep -q "verdict: APPROVE" || red "verdict line missing"
green "APPROVE parsed, exit 0"

# ============================================================================
heading "Test 2: BLOCK verdict → exit 2; APPROVE_WITH_CAVEATS → exit 3"
# ============================================================================
printf 'BLOCK: missing null check in foo()\n' > "$CLAUDE_STUB_OUTPUT"
if "$REVIEW" 42 >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "expected exit 2 for BLOCK, got $RC"
printf 'APPROVE_WITH_CAVEATS: no test for timeout path\n' > "$CLAUDE_STUB_OUTPUT"
if "$REVIEW" 42 >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 3 ] || red "expected exit 3 for CAVEATS, got $RC"
green "BLOCK → 2, APPROVE_WITH_CAVEATS → 3"

# ============================================================================
heading "Test 3: unparseable output → exit 1"
# ============================================================================
printf 'I think this is probably fine?\n' > "$CLAUDE_STUB_OUTPUT"
if "$REVIEW" 42 >/dev/null 2>&1; then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "expected exit 1 for unparseable, got $RC"
green "unparseable verdict → exit 1"

# ============================================================================
heading "Test 3b: markdown-wrapped verdicts still parse (#213)"
# ============================================================================
printf '`APPROVE_WITH_CAVEATS: no test for timeout path`\n' > "$CLAUDE_STUB_OUTPUT"
if "$REVIEW" 42 >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 3 ] || red "backtick-wrapped CAVEATS: expected exit 3, got $RC"
printf '**BLOCK: broken invariant**\n' > "$CLAUDE_STUB_OUTPUT"
if "$REVIEW" 42 >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "bold-wrapped BLOCK: expected exit 2, got $RC"
printf '```\nAPPROVE\n```\n' > "$CLAUDE_STUB_OUTPUT"
if OUT=$("$REVIEW" 42); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "code-fenced APPROVE: expected exit 0, got $RC"
echo "$OUT" | grep -q "verdict: APPROVE" || red "code-fenced APPROVE: verdict line missing"
green "backtick/bold/code-fence wrapped verdicts parse"

# ============================================================================
heading "Test 4: --post adds marker comment; idempotent on re-run"
# ============================================================================
printf 'BLOCK: broken invariant\n' > "$CLAUDE_STUB_OUTPUT"
: > "$GH_LOG"
if "$REVIEW" 42 --post >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "post run: expected exit 2, got $RC"
grep -q "pr comment 42" "$GH_LOG" || red "no pr comment call logged"
green "--post posts the verdict comment"

# Simulate the comment now existing → second --post must skip
printf '<!-- SWARM_SELF_REVIEW: BLOCK -->\nreview text\n' > "$GH_COMMENTS_FILE"
: > "$GH_LOG"
OUT=$("$REVIEW" 42 --post || true)
echo "$OUT" | grep -q "post: skipped" || red "expected idempotent skip"
grep -q "pr comment" "$GH_LOG" && red "comment posted despite existing marker"
green "idempotent: existing marker comment → post skipped"

# ============================================================================
heading "Test 5: WORKER_SELF_REVIEW=0 kill switch → exit 4"
# ============================================================================
if WORKER_SELF_REVIEW=0 "$REVIEW" 42 >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 4 ] || red "expected exit 4 when kill switch set, got $RC"
green "WORKER_SELF_REVIEW=0 → skipped (exit 4)"

heading "Codex reviews use the selected model and final answer, and fail closed"
printf 'BLOCK: broken invariant\n' > "$CLAUDE_STUB_OUTPUT"
if WORKER_CMD=codex WORKER_MODEL=test-luna "$REVIEW" 42 >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "Codex final BLOCK must win over progress APPROVE (rc=$RC)"
grep -q -- '--model test-luna' "$CODEX_ARGS_LOG" || red "worker model not passed to Codex"
grep -q -- '--sandbox read-only' "$CODEX_ARGS_LOG" || red "Codex review must use read-only sandbox"
grep -q 'Fake PR body' "$CODEX_PAYLOAD_LOG" || red "Codex review missing PR body"
grep -q 'diff --git' "$CODEX_PAYLOAD_LOG" || red "Codex review missing diff"
if SELF_REVIEW_CMD=codex SELF_REVIEW_MODEL=test-sol "$REVIEW" 42 --model explicit-sol >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "explicit Codex review failed (rc=$RC)"
grep -q -- '--model explicit-sol' "$CODEX_ARGS_LOG" || red "--model must override SELF_REVIEW_MODEL"
if WORKER_CMD=codex CODEX_STUB_EXIT=9 "$REVIEW" 42 >/dev/null 2>&1; then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "failed Codex invocation must fail closed (rc=$RC)"
green "Codex model selection, stdin payload, final verdict, and failure handling"

heading "Antigravity (agy) reviews run read-only in scratch dir, support large-prompt file fallback, and fail closed"
printf 'BLOCK: missing edge case\n' > "$CLAUDE_STUB_OUTPUT"
if SELF_REVIEW_CMD=agy SELF_REVIEW_MODEL=gemini-4-neon-high "$REVIEW" 42 >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "agy BLOCK review expected exit 2, got $RC"
grep -qF -- '--model gemini-4-neon-high' "$AGY_ARGS_LOG" || red "SELF_REVIEW_MODEL not passed to agy"
grep -qF -- '--sandbox --mode plan' "$AGY_ARGS_LOG" || red "agy review must run with --sandbox --mode plan"
grep -qF -- '--add-dir ' "$AGY_ARGS_LOG" || red "agy review missing --add-dir"
grep -qF -- '--output-format text --print' "$AGY_ARGS_LOG" || red "agy review missing --output-format text --print"
grep -q 'swarm-review-scratch-' "$AGY_ARGS_LOG" || red "agy review must run from scratch dir"
grep -q 'Fake PR body' "$AGY_PROMPT_LOG" || red "agy inline prompt missing PR body"
grep -q 'diff --git' "$AGY_PROMPT_LOG" || red "agy inline prompt missing diff"
[ ! -f "$AGY_FILE_COPY" ] || red "inline agy prompt should not write review-prompt.md"

if SELF_REVIEW_CMD=agy SELF_REVIEW_MODEL=gemini-4-neon-high "$REVIEW" 42 --model gemini-4-neon-xhigh >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "agy explicit --model override failed (rc=$RC)"
grep -qF -- '--model gemini-4-neon-xhigh' "$AGY_ARGS_LOG" || red "--model must override SELF_REVIEW_MODEL for agy"

# Cross-model safety: WORKER_CMD=claude WORKER_MODEL=opus must not leak --model opus to agy.
if SELF_REVIEW_CMD=agy WORKER_CMD=claude WORKER_MODEL=opus "$REVIEW" 42 >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "agy with unset SELF_REVIEW_MODEL failed (rc=$RC)"
grep -q -- '--model' "$AGY_ARGS_LOG" && red "claude WORKER_MODEL leaked into agy invocation"

# Backward compatibility: WORKER_CMD=agy without SELF_REVIEW_CMD stays on claude (cross-model default).
: > "$TEST_DIR/claude.args"
if CLAUDE_ARGS_LOG="$TEST_DIR/claude.args" WORKER_CMD=agy WORKER_MODEL=gemini-4-carbon-medium "$REVIEW" 42 >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "WORKER_CMD=agy default claude review failed (rc=$RC)"
[ -s "$TEST_DIR/claude.args" ] || red "WORKER_CMD=agy without SELF_REVIEW_CMD should keep claude default"

# Large prompt fallback avoids Linux 128 KB single-argv limit.
printf 'APPROVE\n' > "$CLAUDE_STUB_OUTPUT"
if SELF_REVIEW_CMD=agy SELF_REVIEW_AGY_INLINE_MAX_BYTES=10 "$REVIEW" 42 >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "agy file-backed prompt review expected exit 0, got $RC"
grep -q 'review-prompt.md' "$AGY_PROMPT_LOG" || red "large agy prompt must instruct reading review-prompt.md"
[ -f "$AGY_FILE_COPY" ] || red "large agy prompt did not write review-prompt.md"
grep -q 'Fake PR body' "$AGY_FILE_COPY" || red "review-prompt.md missing PR body"
grep -q 'diff --git' "$AGY_FILE_COPY" || red "review-prompt.md missing diff"

# --post records model= and fresh agy session footer.
: > "$GH_COMMENTS_FILE"
: > "$GH_LOG"
if SELF_REVIEW_CMD=agy SELF_REVIEW_MODEL=gemini-4-neon-high "$REVIEW" 42 --post >/dev/null; then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "agy --post review expected exit 0, got $RC"
grep -q 'model=gemini-4-neon-high' "$GH_LOG" || red "agy --post marker missing model=gemini-4-neon-high"
grep -q 'fresh agy session' "$GH_LOG" || red "agy --post footer missing fresh agy session"

# Failure surfaces output and exits 1 (fail closed).
printf 'agy auth expired\n' > "$CLAUDE_STUB_OUTPUT"
ERR="$(SELF_REVIEW_CMD=agy AGY_STUB_EXIT=9 "$REVIEW" 42 2>&1 >/dev/null)" && RC=0 || RC=$?
[ "$RC" -eq 1 ] || red "failed agy invocation must fail closed (rc=$RC)"
printf '%s' "$ERR" | grep -q 'agy auth expired' || red "agy output not echoed on failure"
printf '%s' "$ERR" | grep -q 'ERROR: agy review invocation failed' || red "agy ERROR line missing"
green "agy model selection, read-only scratch dir, large-prompt file fallback, --post marker, and failure handling"

heading "claude -p failure surfaces its output and the API-key hint (#673)"
printf 'API Error: 400 You have reached your specified API usage limits\n' > "$CLAUDE_STUB_OUTPUT"
ERR="$(ANTHROPIC_API_KEY=sk-test CLAUDE_STUB_EXIT=1 "$REVIEW" 42 2>&1 >/dev/null)" && RC=0 || RC=$?
[ "$RC" -eq 1 ] || red "failed claude -p must exit 1 (rc=$RC)"
printf '%s' "$ERR" | grep -q 'usage limits' || red "claude -p output not echoed on failure"
printf '%s' "$ERR" | grep -q 'env -u ANTHROPIC_API_KEY' || red "API-key hint missing"
printf '%s' "$ERR" | grep -q 'ERROR: claude -p review invocation failed' || red "ERROR line missing"
ERR="$(CLAUDE_STUB_EXIT=1 "$REVIEW" 42 2>&1 >/dev/null)" && RC=0 || RC=$?
printf '%s' "$ERR" | grep -q 'API-key auth' && red "API-key hint shown without a key set"
export CLAUDE_ENV_LOG="$TEST_DIR/claude.env"
printf 'APPROVE\n' > "$CLAUDE_STUB_OUTPUT"
ANTHROPIC_API_KEY=sk-test SELF_REVIEW_UNSET_API_KEY=1 "$REVIEW" 42 >/dev/null || red "review with key unset failed"
grep -q 'key=unset' "$CLAUDE_ENV_LOG" || red "SELF_REVIEW_UNSET_API_KEY=1 did not unset the key"
ANTHROPIC_API_KEY=sk-test "$REVIEW" 42 >/dev/null || red "review failed"
grep -q 'key=sk-test' "$CLAUDE_ENV_LOG" || red "key must pass through by default"
unset CLAUDE_ENV_LOG
green "failure output echoed, hint shown, unset knob works"

# ============================================================================
heading "Test 6: swarm-merge BLOCK gate"
# ============================================================================
# Fixture repo so swarm-merge can resolve a main worktree.
cd "$TEST_DIR"
mkdir repo && cd repo
git init -q -b master
git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init

printf '<!-- SWARM_SELF_REVIEW: BLOCK -->\nreview text\n' > "$GH_COMMENTS_FILE"
: > "$GH_LOG"
if "$MERGE" 9 >/dev/null 2>&1; then RC=0; else RC=$?; fi
[ "$RC" -ne 0 ] || red "merge should refuse on BLOCK verdict"
grep -q "pr merge" "$GH_LOG" && red "gh pr merge was called despite BLOCK"
green "BLOCK verdict refuses merge, gh pr merge never called"

: > "$GH_LOG"
if "$MERGE" 9 --override-review >/dev/null 2>&1; then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "override-review merge failed (rc=$RC)"
grep -q "pr merge 77" "$GH_LOG" || red "gh pr merge not called under --override-review"
green "--override-review proceeds to merge"

# No verdict comment → merge proceeds (informational only)
: > "$GH_COMMENTS_FILE"
: > "$GH_LOG"
if "$MERGE" 9 >/dev/null 2>&1; then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "merge without verdict comment should proceed (rc=$RC)"
grep -q "pr merge 77" "$GH_LOG" || red "gh pr merge not called in no-verdict case"
green "no verdict comment → merge proceeds"

# ============================================================================
heading "Test N: --caveats-nonblocking records the follow-up marker (no review run)"
# ============================================================================
pr_json() {   # pr_json <head> <marker>...
    local head="$1"; shift
    printf '%s\n' "$@" | jq -R -s -c --arg h "$head" \
        '{headRefOid:$h, comments: (split("\n") | map(select(length>0)) | map({body:., authorAssociation:"OWNER"}))}' \
        > "$GH_PR_JSON_FILE"
}
printf 'BLOCK: the stub review must never run in this mode\n' > "$CLAUDE_STUB_OUTPUT"
pr_json abc123 '<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=abc123 -->'
: > "$GH_LOG"
if OUT=$(GH_ISSUES=900 "$REVIEW" 42 --caveats-nonblocking 900 --actor coordinator 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "expected exit 0 recording non-blocking caveats, got $RC (output: $OUT)"
grep -q "pr comment 42 --body <!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=abc123 caveats=nonblocking followup=900 -->" "$GH_LOG" \
    || red "marker with caveats=nonblocking followup=900 not posted. gh log: $(cat "$GH_LOG")"
grep -q "pr diff" "$GH_LOG" && red "--caveats-nonblocking must not run a review"
green "--caveats-nonblocking posts the marker on the reviewed head"

: > "$GH_LOG"
if OUT=$(GH_ISSUES= "$REVIEW" 42 --caveats-nonblocking 900 --actor coordinator 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "missing follow-up issue should exit 1, got $RC"
grep -q "pr comment" "$GH_LOG" && red "posted despite a missing follow-up issue"
green "refuses when the follow-up issue doesn't exist"

if OUT=$(GH_ISSUES=900 "$REVIEW" 42 --caveats-nonblocking 900 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "actor=worker should be refused, got $RC"
green "refuses for the worker (author) actor"

pr_json abc123 '<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=abc123 -->'
: > "$GH_LOG"
if OUT=$(GH_ISSUES=900 GH_ISSUE_STATE=CLOSED "$REVIEW" 42 --caveats-nonblocking 900 --actor coordinator 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "a CLOSED follow-up should exit 1, got $RC"
echo "$OUT" | grep -q "not OPEN" || red "refusal should say the follow-up is not OPEN (output: $OUT)"
grep -q "pr comment" "$GH_LOG" && red "posted despite a closed follow-up issue"
: > "$GH_LOG"
if OUT=$(GH_ISSUES=900 GH_ISSUE_BODY="Unrelated; mentions #421 and #4200 only" "$REVIEW" 42 --caveats-nonblocking 900 --actor coordinator 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "an unrelated follow-up should exit 1, got $RC"
echo "$OUT" | grep -q "does not mention #42" || red "refusal should say the follow-up lacks the PR reference (output: $OUT)"
grep -q "pr comment" "$GH_LOG" && red "posted despite an unrelated follow-up issue"
green "refuses a closed follow-up and one that doesn't reference the PR (#421/#4200 are not #42)"

pr_json abc123 '<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=abc123 -->'
: > "$GH_LOG"
if OUT=$(GH_ISSUES=900 GH_ISSUE_STATE=CLOSED GH_ISSUE_BODY="Unrelated" GH_ISSUE_LABELS="from-pr-42" "$REVIEW" 42 --caveats-nonblocking 900 --actor coordinator 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "a CLOSED from-pr-42 follow-up should still exit 1, got $RC"
grep -q "pr comment" "$GH_LOG" && red "posted despite a closed labelled follow-up"
: > "$GH_LOG"
if OUT=$(GH_ISSUES=900 GH_ISSUE_BODY="Unrelated" GH_ISSUE_LABELS="swarm-followup,from-pr-42" "$REVIEW" 42 --caveats-nonblocking 900 --actor coordinator 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "an OPEN from-pr-42 follow-up with no #42 text should pass, got $RC (output: $OUT)"
grep -q "pr comment 42" "$GH_LOG" || red "marker not posted for the labelled follow-up"
if OUT=$(GH_ISSUES=900 GH_ISSUE_BODY="Unrelated" GH_ISSUE_LABELS="from-pr-421" "$REVIEW" 42 --caveats-nonblocking 900 --actor coordinator 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "label from-pr-421 must not match PR 42, got $RC"
green "accepts an open from-pr-N-labelled follow-up; closed or other-PR labels refused"


pr_json abc123 '<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=coordinator head=0ldc0de -->'
: > "$GH_LOG"
if OUT=$(GH_ISSUES=900 "$REVIEW" 42 --caveats-nonblocking 900 --actor coordinator 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "stale-head review should exit 1, got $RC"
grep -q "pr comment" "$GH_LOG" && red "posted a record for a stale head"
pr_json abc123 '<!-- SWARM_SELF_REVIEW: BLOCK actor=coordinator head=abc123 -->'
if OUT=$(GH_ISSUES=900 "$REVIEW" 42 --caveats-nonblocking 900 --actor coordinator 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "a BLOCK review must not be recorded as non-blocking caveats, got $RC"
green "refuses on a stale head or a non-caveats verdict"

[ "$(head -n1 "$REVIEW")" = "#!/usr/bin/env bash" ] || red "self-review-pr.sh must start with its shebang"

# ============================================================================
heading "Test R: the claude review is read-only and runs from a scratch dir (#599)"
# ============================================================================
export CLAUDE_ARGS_LOG="$TEST_DIR/claude.args"
: > "$CLAUDE_ARGS_LOG"
printf 'APPROVE\n' > "$CLAUDE_STUB_OUTPUT"
( cd "$TEST_DIR" && "$REVIEW" 42 >/dev/null )
ARGS="$(cat "$CLAUDE_ARGS_LOG")"
case "$ARGS" in *dangerously-skip-permissions*) red "review must not skip permissions: $ARGS" ;; esac
case "$ARGS" in *"--permission-mode dontAsk"*) ;; *) red "review must deny unlisted tools (dontAsk): $ARGS" ;; esac
case "$ARGS" in *"--tools Read,Grep,Glob,Bash "*) ;; *) red "available tools must exclude Write/Edit: $ARGS" ;; esac
case "$ARGS" in *"Bash(gh pr diff:*) Bash(git log:*) Bash(git show:*)"*) ;; *) red "allowlist must be the three read-only prefixes: $ARGS" ;; esac
case "$ARGS" in *"cwd=$TEST_DIR") red "review must not run from the caller's cwd: $ARGS" ;; esac
case "$ARGS" in *"cwd=/"*swarm-review-scratch-*) ;; *) red "review must run from a scratch dir: $ARGS" ;; esac
green "claude -p: no skip-permissions, dontAsk, Read/Grep/Glob/Bash only, three read-only Bash prefixes, scratch cwd"

# ============================================================================
heading "Test S: --post on an unchanged head is a no-op per actor (#599)"
# ============================================================================
export GH_HEAD=abc123
printf 'APPROVE\n' > "$CLAUDE_STUB_OUTPUT"
: > "$CLAUDE_ARGS_LOG"; : > "$GH_LOG"
pr_json abc123 '<!-- SWARM_SELF_REVIEW: BLOCK actor=worker head=abc123 -->'
if OUT=$("$REVIEW" 42 --post --actor worker 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "repeat on same head+actor must replay BLOCK (exit 2), got $RC: $OUT"
[ ! -s "$CLAUDE_ARGS_LOG" ] || red "same head+actor must not launch a review"
grep -q "pr comment" "$GH_LOG" && red "same head+actor must not post"
grep -q "pr diff" "$GH_LOG" && red "same head+actor must not even fetch the diff"
# Different actor on the same head is the independent review: runs.
if "$REVIEW" 42 --post --actor coordinator >/dev/null 2>&1; then RC=0; else RC=$?; fi
[ -s "$CLAUDE_ARGS_LOG" ] || red "coordinator review on a worker-reviewed head must run"
# Same actor, but the head moved: runs.
: > "$CLAUDE_ARGS_LOG"
export GH_HEAD=def456
"$REVIEW" 42 --post --actor worker >/dev/null 2>&1 || true
[ -s "$CLAUDE_ARGS_LOG" ] || red "a new head must be reviewed again"
# pr-ready.sh always passes --force: it must NOT re-review an already-reviewed head (#599 fix round).
: > "$CLAUDE_ARGS_LOG"; : > "$GH_LOG"; export GH_HEAD=abc123
if OUT=$("$REVIEW" 42 --post --force --actor worker 2>&1); then RC=0; else RC=$?; fi
[ "$RC" -eq 2 ] || red "--force on a reviewed head must replay BLOCK (exit 2), got $RC: $OUT"
[ ! -s "$CLAUDE_ARGS_LOG" ] || red "--force must not launch a second review of the same head+actor"
grep -q "pr comment" "$GH_LOG" && red "--force on a reviewed head must not post"
# ...but --force still bypasses the WORKER_SELF_REVIEW=0 kill switch on a fresh head.
export GH_HEAD=def456
WORKER_SELF_REVIEW=0 "$REVIEW" 42 --post --force --actor worker >/dev/null 2>&1 || true
[ -s "$CLAUDE_ARGS_LOG" ] || red "--force must still bypass WORKER_SELF_REVIEW=0 on an unreviewed head"
# Coordinator re-review with --force when only a worker marker exists on the head runs.
: > "$CLAUDE_ARGS_LOG"; export GH_HEAD=abc123
"$REVIEW" 42 --post --force --actor coordinator >/dev/null 2>&1 || true
[ -s "$CLAUDE_ARGS_LOG" ] || red "--force --actor coordinator must run when only a worker marker exists"
# --rerun is the deliberate re-review of a reviewed head.
: > "$CLAUDE_ARGS_LOG"
"$REVIEW" 42 --post --rerun --actor worker >/dev/null 2>&1 || true
[ -s "$CLAUDE_ARGS_LOG" ] || red "--rerun must re-run"
# A marker from a non-owner commenter cannot suppress the review.
printf '%s\n' '<!-- SWARM_SELF_REVIEW: APPROVE actor=worker head=abc123 -->' | jq -R -s -c '{headRefOid:"abc123",comments:[{body:.,authorAssociation:"NONE"}]}' > "$GH_PR_JSON_FILE"
: > "$CLAUDE_ARGS_LOG"
"$REVIEW" 42 --post --actor worker >/dev/null 2>&1 || true
[ -s "$CLAUDE_ARGS_LOG" ] || red "an untrusted marker must not suppress the review"
green "same head+actor skipped (verdict replayed); other actor (even with --force), new head, --rerun, untrusted marker all run; --force alone never re-reviews"

# ============================================================================
heading "Test X: oversized / excluded files are left out, named, and a still-too-big diff fails (#789)"
# ============================================================================
BIGDIFF="$TEST_DIR/big.diff"
{
    echo "diff --git a/src/a.kt b/src/a.kt"; echo "+val a = 1"
    echo "diff --git a/data/big.csv b/data/big.csv"
    for i in $(seq 1 3000); do echo "+row$i,aaaaaaaaaaaaaaaaaaaa,bbbbbbbbbbbbbbbbbbbb"; done
    echo "diff --git a/docs/keep.lock b/docs/keep.lock"; echo "+lockline"
} > "$BIGDIFF"
# Stub gh pr diff to serve the big diff.
cp "$TEST_DIR/bin/gh" "$TEST_DIR/bin/gh.orig"
sed -i 's|"pr diff")    echo "diff --git a/f.txt b/f.txt"; exit 0 ;;|"pr diff")    if [ -n "${GH_DIFF_FILE:-}" ]; then cat "$GH_DIFF_FILE"; else echo "diff --git a/f.txt b/f.txt"; fi; exit 0 ;;|' "$TEST_DIR/bin/gh"
export GH_DIFF_FILE="$BIGDIFF"
export CODEX_PAYLOAD_LOG
printf 'APPROVE\n' > "$CLAUDE_STUB_OUTPUT"

# (a) over the prompt limit with no exclusion -> exit 1 naming next step
if SELF_REVIEW_MAX_FILE_BYTES=0 SELF_REVIEW_MAX_PROMPT_BYTES=50000 "$REVIEW" 42 >"$TEST_DIR/o.out" 2>"$TEST_DIR/o.err"; then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] || red "over-limit prompt must exit 1, got $RC"
grep -q 'SELF_REVIEW_EXCLUDE' "$TEST_DIR/o.err" || red "over-limit error must name the next step"

# (b) default size threshold excludes the CSV; review proceeds; prompt names it
: > "$GH_LOG"; : > "$GH_COMMENTS_FILE"; echo '{"headRefOid":"","comments":[]}' > "$GH_PR_JSON_FILE"
if SELF_REVIEW_MAX_FILE_BYTES=20000 SELF_REVIEW_MAX_PROMPT_BYTES=50000 WORKER_CMD=codex "$REVIEW" 42 --post >"$TEST_DIR/o.out" 2>"$TEST_DIR/o.err"; then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "diff should be reviewable after exclusion, got $RC: $(cat "$TEST_DIR/o.err")"
grep -q 'data/big.csv' "$CODEX_PAYLOAD_LOG" || red "prompt must name the excluded file"
grep -q 'NOT REVIEWED' "$CODEX_PAYLOAD_LOG" || red "prompt must say the file was not reviewed"
grep -q 'row2999' "$CODEX_PAYLOAD_LOG" && red "excluded file content leaked into the prompt"
grep -q 'val a = 1' "$CODEX_PAYLOAD_LOG" || red "small file must stay in the prompt"
grep -qE 'data/big.csv — [0-9]+ bytes, 3001 diff lines' "$TEST_DIR/o.out" || red "printed verdict must list path, size, lines"
grep -q 'SWARM_SELF_REVIEW: APPROVE actor=worker' "$GH_LOG" || red "marker format must be unchanged"
sed -n '/^pr comment/,$p' "$GH_LOG" | grep -q 'data/big.csv — [0-9]* bytes' || red "posted comment must list the excluded file"

# (c) glob exclusion (comma list, bare name matches any dir); a .csv in the
# cwd must not make bash expand the glob
touch "$TEST_DIR/top.csv"
if cd "$TEST_DIR" && SELF_REVIEW_MAX_FILE_BYTES=0 SELF_REVIEW_EXCLUDE='*.csv,x/y' WORKER_CMD=codex "$REVIEW" 42 >"$TEST_DIR/o.out" 2>&1; then RC=0; else RC=$?; fi
cd "$HERMETIC"
[ "$RC" -eq 0 ] || red "glob exclusion run failed ($RC)"
grep -q "matches SELF_REVIEW_EXCLUDE '\*.csv'" "$TEST_DIR/o.out" || red "glob exclusion not reported"
grep -q 'lockline' "$CODEX_PAYLOAD_LOG" || red "non-matching file must stay"
# (d) pure deletion of a data file collapses to a stat line (#828), even
# under the byte threshold; a small deletion and a code deletion stay.
DELDIFF="$TEST_DIR/del.diff"
{
    echo "diff --git a/src/a.kt b/src/a.kt"; echo "+val a = 1"
    echo "diff --git a/params/x.csv b/params/x.csv"; echo "deleted file mode 100644"
    echo "--- a/params/x.csv"; echo "+++ /dev/null"; echo "@@ -1,600 +0,0 @@"
    for i in $(seq 1 600); do echo "-delrow$i,1"; done
    echo "diff --git a/params/small.csv b/params/small.csv"; echo "deleted file mode 100644"
    echo "--- a/params/small.csv"; echo "+++ /dev/null"; echo "-smallrow,1"
} > "$DELDIFF"
export GH_DIFF_FILE="$DELDIFF"
: > "$GH_LOG"; : > "$GH_COMMENTS_FILE"; echo '{"headRefOid":"","comments":[]}' > "$GH_PR_JSON_FILE"
if WORKER_CMD=codex "$REVIEW" 42 >"$TEST_DIR/o.out" 2>"$TEST_DIR/o.err"; then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "deletion diff run failed ($RC): $(cat "$TEST_DIR/o.err")"
grep -q 'params/x.csv: deleted, 600 lines (content omitted)' "$CODEX_PAYLOAD_LOG" || red "big deleted CSV must collapse to a stat line"
grep -q 'delrow599' "$CODEX_PAYLOAD_LOG" && red "deleted file content leaked into the prompt"
grep -q 'smallrow' "$CODEX_PAYLOAD_LOG" || red "small deletion must stay in the prompt"
unset GH_DIFF_FILE
cp "$TEST_DIR/bin/gh.orig" "$TEST_DIR/bin/gh"; chmod +x "$TEST_DIR/bin/gh"
green "large/excluded files left out and named; still-too-big diff fails with next step; big data deletions collapse to a stat line"

# ============================================================================
heading "Test Y: excluded=N in the marker; big source files stay in; many-file diffs (#789)"
# ============================================================================
BIGSRC="$TEST_DIR/bigsrc.diff"
{
    echo "diff --git a/src/Big.kt b/src/Big.kt"
    for i in $(seq 1 3000); do echo "+val v$i = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\""; done
    echo "diff --git a/data/big.csv b/data/big.csv"
    for i in $(seq 1 3000); do echo "+row$i,aaaaaaaaaaaaaaaaaaaa,bbbbbbbbbbbbbbbbbbbb"; done
} > "$BIGSRC"
export GH_DIFF_FILE="$BIGSRC"
sed -i 's|"pr diff")    echo "diff --git a/f.txt b/f.txt"; exit 0 ;;|"pr diff")    if [ -n "${GH_DIFF_FILE:-}" ]; then cat "$GH_DIFF_FILE"; else echo "diff --git a/f.txt b/f.txt"; fi; exit 0 ;;|' "$TEST_DIR/bin/gh"
printf 'APPROVE\n' > "$CLAUDE_STUB_OUTPUT"

# (a) oversized CSV excluded, oversized .kt kept; marker carries excluded=1
: > "$GH_LOG"; : > "$GH_COMMENTS_FILE"; echo '{"headRefOid":"abc123","comments":[]}' > "$GH_PR_JSON_FILE"
if SELF_REVIEW_MAX_FILE_BYTES=20000 SELF_REVIEW_MAX_PROMPT_BYTES=900000 WORKER_CMD=codex "$REVIEW" 42 --post >"$TEST_DIR/o.out" 2>"$TEST_DIR/o.err"; then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "run failed ($RC): $(cat "$TEST_DIR/o.err")"
grep -q 'val v2999' "$CODEX_PAYLOAD_LOG" || red "an oversized source file must stay in the prompt"
grep -q 'row2999' "$CODEX_PAYLOAD_LOG" && red "oversized csv leaked into the prompt"
grep -q 'SWARM_SELF_REVIEW: APPROVE actor=worker head=abc123 excluded=1 model=default -->' "$GH_LOG" || red "marker must carry excluded=1 (log: $(grep SWARM "$GH_LOG"))"

# (b) nothing excluded -> no excluded= field at all
: > "$GH_LOG"; echo '{"comments":[]}' > "$GH_PR_JSON_FILE"
export GH_DIFF_FILE="$TEST_DIR/small.diff"; printf 'diff --git a/a.kt b/a.kt\n+x\n' > "$GH_DIFF_FILE"
if WORKER_CMD=codex "$REVIEW" 42 --post >"$TEST_DIR/o.out" 2>&1; then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "clean run failed ($RC)"
grep 'SWARM_SELF_REVIEW:' "$GH_LOG" | grep -q excluded= && red "clean review must not carry excluded="
grep -q "SWARM_SELF_REVIEW: APPROVE actor=worker head=abc123 model=default -->" "$GH_LOG" || red "clean marker format changed: $(grep SWARM "$GH_LOG")"

# (b2) the marker records the reviewing model, last (issue #1011); --model wins
: > "$GH_LOG"; echo '{"comments":[]}' > "$GH_PR_JSON_FILE"
if WORKER_CMD=codex "$REVIEW" 42 --post --model 'claude-opus-5-5' >"$TEST_DIR/o.out" 2>&1; then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "model run failed ($RC)"
grep -q "SWARM_SELF_REVIEW: APPROVE actor=worker head=abc123 model=claude-opus-5-5 -->" "$GH_LOG" || red "marker must end with model=<id>: $(grep SWARM "$GH_LOG")"

# (c) oversized source that busts the prompt cap fails with the next step
export GH_DIFF_FILE="$BIGSRC"
if SELF_REVIEW_MAX_FILE_BYTES=20000 SELF_REVIEW_MAX_PROMPT_BYTES=50000 WORKER_CMD=codex "$REVIEW" 42 >"$TEST_DIR/o.out" 2>"$TEST_DIR/o.err"; then RC=0; else RC=$?; fi
[ "$RC" -eq 1 ] && grep -q 'Next step' "$TEST_DIR/o.err" || red "oversized source over the cap must exit 1 with the next step (rc=$RC)"

# (d) 600 files in one diff do not exhaust awk file handles (mawk, ulimit -n 64)
MANY="$TEST_DIR/many.diff"; : > "$MANY"
for i in $(seq 1 600); do printf 'diff --git a/f%s.kt b/f%s.kt\n+line%s\n' "$i" "$i" "$i" >> "$MANY"; done
export GH_DIFF_FILE="$MANY"; echo '{"comments":[]}' > "$GH_PR_JSON_FILE"
if (ulimit -n 64; WORKER_CMD=codex "$REVIEW" 42 >"$TEST_DIR/o.out" 2>"$TEST_DIR/o.err"); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "600-file diff failed under ulimit -n 64 ($RC): $(head -3 "$TEST_DIR/o.err")"
grep -q 'line600' "$CODEX_PAYLOAD_LOG" || red "last file missing from prompt"
unset GH_DIFF_FILE
green "excluded=N only when files were left out; code stays in; many-file diff OK"


# ============================================================================
heading "Test H: reviewer reads the PR head, not a stale caller checkout (#930)"
# ============================================================================
STALE="$TEST_DIR/stale-repo"
git init -q "$STALE"
git -C "$STALE" config user.email t@t; git -C "$STALE" config user.name t
echo "old content" > "$STALE/f.txt"; git -C "$STALE" add f.txt; git -C "$STALE" commit -q -m old
echo "head content" > "$STALE/f.txt"; git -C "$STALE" commit -q -am head
HEAD_REAL="$(git -C "$STALE" rev-parse HEAD)"
git -C "$STALE" checkout -q --detach HEAD~1          # caller's checkout lags the PR head
export CLAUDE_FILE_LOG="$TEST_DIR/claude.files"; : > "$CLAUDE_FILE_LOG"
printf 'APPROVE\n' > "$CLAUDE_STUB_OUTPUT"
( cd "$STALE" && GH_HEAD="$HEAD_REAL" "$REVIEW" 42 --rerun >/dev/null 2>&1 )
grep -q "head content" "$CLAUDE_FILE_LOG" || red "reviewer must see the PR head's file, saw: $(cat "$CLAUDE_FILE_LOG")"
grep -q "old content" "$CLAUDE_FILE_LOG" && red "reviewer saw the stale checkout's file"
[ "$(git -C "$STALE" worktree list | wc -l)" -eq 1 ] || red "temporary head worktree was not cleaned up"
[ "$(cat "$STALE/f.txt")" = "old content" ] || red "caller's checkout was modified"
green "stale checkout still reviews against the PR head; temp worktree removed"

# ============================================================================
heading "Test I: head-fetch fallback is non-interactive, bounded, and non-fatal (#930)"
# ============================================================================
FETCHREPO="$TEST_DIR/fetch-repo"
git init -q "$FETCHREPO"
git -C "$FETCHREPO" config user.email t@t; git -C "$FETCHREPO" config user.name t
git -C "$FETCHREPO" commit -q --allow-empty -m init
git -C "$FETCHREPO" remote add origin "$TEST_DIR/no-such-remote"
printf 'APPROVE\n' > "$CLAUDE_STUB_OUTPUT"
UNKNOWN_SHA="1111111111111111111111111111111111111111"

# (a) SHA not local -> fetch attempted -> fast failure -> warning, review still completes
if ( cd "$FETCHREPO" && GH_HEAD="$UNKNOWN_SHA" "$REVIEW" 42 --rerun >"$TEST_DIR/i.out" 2>"$TEST_DIR/i.err" ); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "failed fetch must not abort the review, got $RC: $(cat "$TEST_DIR/i.err")"
grep -q 'could not fetch PR #42 head 1111111' "$TEST_DIR/i.err" || red "failed fetch must warn in one line, got: $(cat "$TEST_DIR/i.err")"

# (b) fetch that hangs is cut off by the timeout, runs with prompts disabled
REAL_GIT="$(command -v git)"
mkdir -p "$TEST_DIR/slowgit"
cat > "$TEST_DIR/slowgit/git" <<EOF
#!/usr/bin/env bash
case " \$* " in
    *" fetch "*) echo "prompt=\${GIT_TERMINAL_PROMPT:-unset}" > "$TEST_DIR/fetch.env"; sleep 30 ;;
esac
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$TEST_DIR/slowgit/git"
START=$SECONDS
if ( cd "$FETCHREPO" && PATH="$TEST_DIR/slowgit:$PATH" SELF_REVIEW_FETCH_TIMEOUT=1 GH_HEAD="$UNKNOWN_SHA" "$REVIEW" 42 --rerun >"$TEST_DIR/i.out" 2>"$TEST_DIR/i.err" ); then RC=0; else RC=$?; fi
[ "$RC" -eq 0 ] || red "hung fetch must not abort the review, got $RC: $(cat "$TEST_DIR/i.err")"
[ $((SECONDS - START)) -lt 20 ] || red "hung fetch was not cut off by SELF_REVIEW_FETCH_TIMEOUT"
grep -q 'could not fetch PR #42 head' "$TEST_DIR/i.err" || red "timed-out fetch must warn"
grep -q 'prompt=0' "$TEST_DIR/fetch.env" || red "fetch must run with GIT_TERMINAL_PROMPT=0, got: $(cat "$TEST_DIR/fetch.env" 2>/dev/null)"
green "fetch failure and hang both degrade to a warning; fetch is non-interactive"
# ============================================================================
heading "Test: later rounds get prior findings + since-last-review diff (issue #611)"
# ============================================================================
# Use this checkout's prompts even when the caller exports LLM_SWARM_DIR elsewhere.
export LLM_SWARM_DIR="$SCRIPT_DIR/.."
# gh api compare stub: serves a distinctive "since" diff, or fails when GH_COMPARE_FAIL=1.
sed -i 's#^    "pr diff")#    "api repos/{owner}/{repo}/compare/"*) [ "${GH_COMPARE_FAIL:-0}" = 1 ] \&\& exit 1; printf "diff --git a/fix.kt b/fix.kt\\n+SINCE_MARKER_LINE\\n"; exit 0 ;;\n    "pr diff")#' "$TEST_DIR/bin/gh"
unset GH_DIFF_FILE
printf 'APPROVE\n' > "$CLAUDE_STUB_OUTPUT"
R1='<!-- SWARM_SELF_REVIEW: BLOCK actor=worker head=a1d1111 -->
## Fresh-context self-review

BLOCK: missing null check in PRIORFINDING_XYZ

<sub>footer must not be replayed</sub>'

# (a) first round: no prior sections, no follow-up instructions
echo '{"headRefOid":"b2e2222","comments":[]}' > "$GH_PR_JSON_FILE"; export GH_HEAD=b2e2222
WORKER_CMD=codex "$REVIEW" 42 >"$TEST_DIR/o.out" 2>&1 || red "first round failed"
grep -q 'PRIOR ROUNDS' "$CODEX_PAYLOAD_LOG" && red "first round must not carry PRIOR ROUNDS"
grep -q 'Self-Review, Later Round' "$CODEX_PAYLOAD_LOG" && red "first round must not carry the follow-up instructions"

# (b) round 2: prior BLOCK text, since-diff, instructions, full diff all present
jq -n -c --arg b "$R1" '{headRefOid:"b2e2222",comments:[{body:$b,authorAssociation:"OWNER"}]}' > "$GH_PR_JSON_FILE"
WORKER_CMD=codex "$REVIEW" 42 >"$TEST_DIR/o.out" 2>&1 || red "round 2 failed"
grep -q -- '--- PRIOR ROUNDS ---' "$CODEX_PAYLOAD_LOG" || red "round 2 missing PRIOR ROUNDS"
grep -q 'PRIORFINDING_XYZ' "$CODEX_PAYLOAD_LOG" || red "round 2 missing the prior finding text"
grep -q 'on head a1d1111' "$CODEX_PAYLOAD_LOG" || red "round 2 must name the reviewed head"
grep -q 'footer must not be replayed' "$CODEX_PAYLOAD_LOG" && red "footer leaked into prior rounds"
grep -q -- '--- CHANGES SINCE LAST REVIEW ---' "$CODEX_PAYLOAD_LOG" || red "round 2 missing the since-last-review section"
grep -q 'SINCE_MARKER_LINE' "$CODEX_PAYLOAD_LOG" || red "round 2 missing the since-last-review diff"
grep -q 'Self-Review, Later Round' "$CODEX_PAYLOAD_LOG" || red "round 2 missing the converging instructions"
grep -q -- '--- DIFF ---' "$CODEX_PAYLOAD_LOG" || red "round 2 must still carry the full diff"
grep -q 'compare/a1d1111...b2e2222' "$GH_LOG" || red "since diff must be fetched old...new"

# (c) compare failure (force-push): section says so instead of silently vanishing
GH_COMPARE_FAIL=1 WORKER_CMD=codex "$REVIEW" 42 >"$TEST_DIR/o.out" 2>&1 || red "round 2 with compare failure failed"
grep -q 'not available: could not fetch the diff' "$CODEX_PAYLOAD_LOG" || red "failed compare must be stated in the prompt"
grep -q 'PRIORFINDING_XYZ' "$CODEX_PAYLOAD_LOG" || red "prior findings must survive a compare failure"

# (d) untrusted author's marker is ignored; SELF_REVIEW_CONVERGE=0 turns it off
jq -n -c --arg b "$R1" '{headRefOid:"b2e2222",comments:[{body:$b,authorAssociation:"NONE"}]}' > "$GH_PR_JSON_FILE"
WORKER_CMD=codex "$REVIEW" 42 >"$TEST_DIR/o.out" 2>&1 || red "untrusted run failed"
grep -q 'PRIORFINDING_XYZ' "$CODEX_PAYLOAD_LOG" && red "a non-collaborator's marker must not be replayed"
jq -n -c --arg b "$R1" '{headRefOid:"b2e2222",comments:[{body:$b,authorAssociation:"OWNER"}]}' > "$GH_PR_JSON_FILE"
SELF_REVIEW_CONVERGE=0 WORKER_CMD=codex "$REVIEW" 42 >"$TEST_DIR/o.out" 2>&1 || red "converge=0 run failed"
grep -q 'PRIORFINDING_XYZ' "$CODEX_PAYLOAD_LOG" && red "SELF_REVIEW_CONVERGE=0 must not replay prior rounds"

# (e) issue #920: a rebase onto a moved base with no PR change gives an EMPTY delta;
# a real PR change after a rebase shows only the PR's own change, never base commits.
RB="$TEST_DIR/rebase-repo"
git init -q -b master "$RB"
git -C "$RB" config user.email t@t; git -C "$RB" config user.name t
echo base > "$RB/base.txt"; git -C "$RB" add .; git -C "$RB" commit -q -m m0
git -C "$RB" checkout -q -b pr
echo one > "$RB/fix.kt"; git -C "$RB" add .; git -C "$RB" commit -q -m "pr change"
OLD_HEAD="$(git -C "$RB" rev-parse HEAD)"
git -C "$RB" checkout -q master
echo UNRELATED_MASTER_LINE > "$RB/other.txt"; git -C "$RB" add .; git -C "$RB" commit -q -m "unrelated master commit"
git -C "$RB" checkout -q pr; git -C "$RB" rebase -q master
REBASED_HEAD="$(git -C "$RB" rev-parse HEAD)"
[ "$OLD_HEAD" != "$REBASED_HEAD" ] || red "fixture: rebase did not change the head"
R1b="<!-- SWARM_SELF_REVIEW: BLOCK actor=worker head=$OLD_HEAD -->
BLOCK: PRIORFINDING_XYZ"
jq -n -c --arg b "$R1b" --arg h "$REBASED_HEAD" '{headRefOid:$h,comments:[{body:$b,authorAssociation:"OWNER"}]}' > "$GH_PR_JSON_FILE"
export GH_BASE=master GH_HEAD="$REBASED_HEAD"
( cd "$RB" && WORKER_CMD=codex "$REVIEW" 42 >"$TEST_DIR/o.out" 2>&1 ) || red "rebase-only round failed: $(cat "$TEST_DIR/o.out")"
sed -n '/--- CHANGES SINCE LAST REVIEW ---/,/--- DIFF ---/p' "$CODEX_PAYLOAD_LOG" > "$TEST_DIR/since.txt"
grep -q 'rebase only' "$TEST_DIR/since.txt" || red "rebase with no PR change must report an empty delta: $(cat "$TEST_DIR/since.txt")"
grep -q 'UNRELATED_MASTER_LINE\|other.txt' "$TEST_DIR/since.txt" && red "base-branch commit leaked into the delta"
grep -q 'SINCE_MARKER_LINE' "$TEST_DIR/since.txt" && red "rebase-only round must not fall back to the raw compare"

# real PR change on top of the rebase: delta shows it, still no base commits
echo two >> "$RB/fix.kt"; git -C "$RB" commit -q -am "pr change 2"
NEW_HEAD="$(git -C "$RB" rev-parse HEAD)"
jq -n -c --arg b "$R1b" --arg h "$NEW_HEAD" '{headRefOid:$h,comments:[{body:$b,authorAssociation:"OWNER"}]}' > "$GH_PR_JSON_FILE"
export GH_HEAD="$NEW_HEAD"
( cd "$RB" && WORKER_CMD=codex "$REVIEW" 42 >"$TEST_DIR/o.out" 2>&1 ) || red "changed round failed"
sed -n '/--- CHANGES SINCE LAST REVIEW ---/,/--- DIFF ---/p' "$CODEX_PAYLOAD_LOG" > "$TEST_DIR/since.txt"
grep -q 'pr change 2' "$TEST_DIR/since.txt" || red "delta must show the new PR commit: $(cat "$TEST_DIR/since.txt")"
grep -q 'UNRELATED_MASTER_LINE\|other.txt' "$TEST_DIR/since.txt" && red "base-branch commit leaked into the delta"
unset GH_BASE
unset GH_HEAD
green "prompt assembly: first round clean; round 2 has prior findings, since-diff, instructions; failure and trust paths covered"

# ============================================================================
heading "Test: reviewer payload carries current-head CI status (issue #1041)"
# ============================================================================
sed -i 's#^            \*"--json labels")#            *statusCheckRollup*) [ "${GH_ROLLUP_FAIL:-0}" = 1 ] \&\& exit 1; cat "${GH_ROLLUP_FILE:-/dev/null}"; exit 0 ;;\n            *"--json labels")#' "$TEST_DIR/bin/gh"
echo '{"headRefOid":"c3f3333","comments":[]}' > "$GH_PR_JSON_FILE"; export GH_HEAD=c3f3333
export GH_ROLLUP_FILE="$TEST_DIR/rollup.json"
echo '{"statusCheckRollup":[{"name":"build","conclusion":"SUCCESS"},{"name":"swarm-gates","conclusion":"SUCCESS"},{"name":"slow","status":"IN_PROGRESS","conclusion":""}]}' > "$GH_ROLLUP_FILE"
WORKER_CMD=codex "$REVIEW" 42 --rerun >"$TEST_DIR/o.out" 2>&1 || red "CI-status round failed: $(cat "$TEST_DIR/o.out")"
grep -q -- '--- CI STATUS ---' "$CODEX_PAYLOAD_LOG" || red "payload missing CI STATUS section"
grep -q 'SUCCESS: 2 (build, swarm-gates)' "$CODEX_PAYLOAD_LOG" || red "CI STATUS must summarise passing checks: $(cat "$CODEX_PAYLOAD_LOG")"
grep -q 'IN_PROGRESS: 1' "$CODEX_PAYLOAD_LOG" || red "CI STATUS must show pending checks"
GH_ROLLUP_FAIL=1 WORKER_CMD=codex "$REVIEW" 42 --rerun >"$TEST_DIR/o.out" 2>&1 || red "unreadable-CI round failed"
grep -q 'could not be read' "$CODEX_PAYLOAD_LOG" || red "unreadable checks must say CI is unverified"
# A failing check must reach the reviewer by name (issue #1045): the CI section
# exists for this case. One CheckRun (conclusion) and one StatusContext (state,
# context) failure, alongside a pass.
echo '{"statusCheckRollup":[{"name":"build","conclusion":"SUCCESS"},{"name":"integration","conclusion":"FAILURE"},{"context":"legacy-ci","state":"ERROR"}]}' > "$GH_ROLLUP_FILE"
WORKER_CMD=codex "$REVIEW" 42 --rerun >"$TEST_DIR/o.out" 2>&1 || red "failing-CI round failed: $(cat "$TEST_DIR/o.out")"
sed -n '/--- CI STATUS ---/,/--- DIFF ---/p' "$CODEX_PAYLOAD_LOG" > "$TEST_DIR/ci.txt"
grep -q 'FAILURE: 1 (integration)' "$TEST_DIR/ci.txt" || red "failing check must reach the reviewer by name: $(cat "$TEST_DIR/ci.txt")"
grep -q 'ERROR: 1 (legacy-ci)' "$TEST_DIR/ci.txt" || red "failing status context must reach the reviewer by name: $(cat "$TEST_DIR/ci.txt")"
grep -q 'SUCCESS: 1 (build)' "$TEST_DIR/ci.txt" || red "passing check must still be listed alongside failures"
# Cancelled-then-success for one check name on the same head (issue #1084):
# only the later run counts; a lone cancelled run still reads as a failure.
echo '{"statusCheckRollup":[{"name":"pr","conclusion":"CANCELLED","startedAt":"2026-12-03T10:50:02Z"},{"name":"pr","conclusion":"SUCCESS","startedAt":"2026-12-03T10:51:26Z"},{"name":"lint","conclusion":"CANCELLED","startedAt":"2026-12-03T10:50:02Z"}]}' > "$GH_ROLLUP_FILE"
WORKER_CMD=codex "$REVIEW" 42 --rerun >"$TEST_DIR/o.out" 2>&1 || red "superseded-run round failed: $(cat "$TEST_DIR/o.out")"
sed -n '/--- CI STATUS ---/,/--- DIFF ---/p' "$CODEX_PAYLOAD_LOG" > "$TEST_DIR/ci.txt"
grep -q 'SUCCESS: 1 (pr)' "$TEST_DIR/ci.txt" || red "latest run per name must win: $(cat "$TEST_DIR/ci.txt")"
grep -q 'CANCELLED: 1 (lint)' "$TEST_DIR/ci.txt" || red "unsuperseded cancelled run must still show: $(cat "$TEST_DIR/ci.txt")"
grep -q 'CANCELLED: 2' "$TEST_DIR/ci.txt" && red "superseded cancelled run leaked into CI STATUS"
unset GH_HEAD GH_ROLLUP_FILE
green "payload carries current-head check runs, failures by name; unreadable checks say unverified"

# ============================================================================
heading "All self-review machinery shape tests passed"
green "verdict parsing, exit codes, --post idempotency, kill switch, merge gate"
echo ""
yellow "Run with KEEP=1 to leave $TEST_DIR for inspection."
