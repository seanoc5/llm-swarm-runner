#!/usr/bin/env bash
# Phase 1 agy support tests:
#   - scripts/coord-work-run.sh (COORD_MODE=split) with COORDINATOR_CMD=agy
#   - scripts/self-review-pr.sh with SELF_REVIEW_CMD=agy / WORKER_CMD=agy
# Deterministic (stub agy + stub gh on PATH; no network, no LLM tokens).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

T="$(mktemp -d -t agy-phase1-XXXXXX)"
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/bin" "$T/proj/.swarm"
git -C "$T/proj" init -q
git -C "$T/proj" config user.email t@t
git -C "$T/proj" config user.name t
echo "hello" > "$T/proj/f.txt"
git -C "$T/proj" add f.txt
git -C "$T/proj" commit -q -m init
HEAD_SHA="$(git -C "$T/proj" rev-parse HEAD)"

export AGY_ARGS_LOG="$T/agy.args"
export AGY_STDIN_LOG="$T/agy.stdin"
export AGY_CWD_LOG="$T/agy.cwd"
export GH_COMMENT_LOG="$T/gh.comment"

cat > "$T/bin/agy" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$AGY_ARGS_LOG"
printf '%s\n' "$PWD" > "$AGY_CWD_LOG"
cat > "$AGY_STDIN_LOG"
status="${AGY_STUB_STATUS:-SUCCESS}"
resp="${AGY_STUB_RESPONSE:-OK}"
jq -cn --arg s "$status" --arg r "$resp" \
  '{event:"result", result:{conversation_id:"c1", status:$s, response:$r, usage:{input_tokens:1200, output_tokens:45, cache_read_tokens:800, total_tokens:1245}}}'
exit "${AGY_STUB_EXIT:-0}"
EOF
chmod +x "$T/bin/agy"

cat > "$T/bin/gh" <<EOF
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "repo view") echo "seanoc5/test-repo" ;;
  "pr diff") printf 'diff --git a/f.txt b/f.txt\n--- a/f.txt\n+++ b/f.txt\n@@ -1 +1 @@\n-hello\n+world\n' ;;
  "pr comment") printf '%s\n' "\$*" > "$GH_COMMENT_LOG" ;;
  "pr view")
    case "\$*" in
      *"--json headRefOid --jq"*) echo "$HEAD_SHA" ;;
      *"--json comments"*) echo '{"comments":[]}' ;;
      *"--json statusCheckRollup"*) echo '{"statusCheckRollup":[{"name":"ci","startedAt":"2026-12-12T00:00:00Z","conclusion":"SUCCESS"}]}' ;;
      *"--json title,body"*) printf 'Test PR\n\nBody\n' ;;
      *) echo '{}' ;;
    esac ;;
esac
exit 0
EOF
chmod +x "$T/bin/gh"

export PATH="$T/bin:$PATH"
export LLM_SWARM_DIR="$ROOT"

# ── 1. coord-work-run.sh with COORDINATOR_CMD=agy from .swarm/.env ──────────
cat > "$T/proj/.swarm/.env" <<'EOF'
COORD_MODE=split
COORDINATOR_CMD=agy
COORDINATOR_MODEL=gemini-4-neon-high
EOF

"$ROOT/scripts/coord-work-run.sh" "$T/proj" "Triage inbox item #42" >/dev/null
grep -qF -- '--dangerously-skip-permissions' "$AGY_ARGS_LOG"
grep -qF -- '--input-format stream-json --output-format stream-json' "$AGY_ARGS_LOG"
grep -qF -- '--model gemini-4-neon-high' "$AGY_ARGS_LOG"
[ "$(jq -r '.event' "$AGY_STDIN_LOG")" = "user" ]
jq -r '.message.content' "$AGY_STDIN_LOG" | grep -qF 'Triage inbox item #42'
jq -r '.message.content' "$AGY_STDIN_LOG" | grep -qF 'Talking to workers'
grep -q 'status=ok cost_usd=- in=1200 out=45 cache_read=800' "$T/proj/.swarm/work-run/runs.log"
[ ! -e "$T/proj/.swarm/work-run/retry-from" ]
echo "PASS: coord-work-run.sh runs agy via stream-json and logs token usage"

# ── 2. coord-work-run.sh treats agy status=ERROR (exit 0) as error ──────────
AGY_STUB_STATUS=ERROR "$ROOT/scripts/coord-work-run.sh" "$T/proj" "Should fail" >/dev/null
tail -n 1 "$T/proj/.swarm/work-run/runs.log" | grep -q 'status=error'
[ -f "$T/proj/.swarm/work-run/retry-from" ]
rm -f "$T/proj/.swarm/work-run/retry-from"
echo "PASS: coord-work-run.sh marks agy status=ERROR as error and keeps retry-from"

# ── 3. coord-work-run.sh fails closed on unsupported COORDINATOR_CMD ────────
set +e
COORDINATOR_CMD=bogus "$ROOT/scripts/coord-work-run.sh" "$T/proj" "Bad" >/dev/null 2>"$T/bad.err"
rc=$?
set -e
[ "$rc" -eq 2 ]
grep -q "does not support COORDINATOR_CMD='bogus'" "$T/bad.err"
echo "PASS: coord-work-run.sh fails closed on unsupported COORDINATOR_CMD"

# ── 4. self-review-pr.sh auto-selects agy from WORKER_CMD=agy + --post ──────
(
  cd "$T/proj"
  WORKER_CMD=agy WORKER_MODEL=gemini-4-carbon-medium \
    AGY_STUB_RESPONSE=$'APPROVE\nLooks clean.' \
    "$ROOT/scripts/self-review-pr.sh" 99 --post --actor worker >/dev/null
)
grep -qF -- '--model gemini-4-carbon-medium' "$AGY_ARGS_LOG"
grep -qF -- '--input-format stream-json --output-format stream-json' "$AGY_ARGS_LOG"
grep -qF -- '--add-dir ' "$AGY_ARGS_LOG"
grep -qF -- '--settings ' "$AGY_ARGS_LOG"
! grep -qF -- '--dangerously-skip-permissions' "$AGY_ARGS_LOG"
[ "$(cat "$AGY_CWD_LOG")" != "$T/proj" ]
[ "$(jq -r '.event' "$AGY_STDIN_LOG")" = "user" ]
jq -r '.message.content' "$AGY_STDIN_LOG" | grep -qF 'diff --git a/f.txt b/f.txt'
grep -qF "SWARM_SELF_REVIEW: APPROVE actor=worker head=$HEAD_SHA model=gemini-4-carbon-medium" "$GH_COMMENT_LOG"
grep -qF 'fresh agy session' "$GH_COMMENT_LOG"
echo "PASS: self-review-pr.sh auto-selects agy, streams payload read-only, posts marker"

# ── 5. self-review-pr.sh BLOCK verdict (exit 2) & ERROR fail-closed (exit 1) ─
set +e
(
  cd "$T/proj"
  SELF_REVIEW_CMD=agy SELF_REVIEW_MODEL=gemini-4-neon-high \
    AGY_STUB_RESPONSE=$'BLOCK: missing null guard\nDetails.' \
    "$ROOT/scripts/self-review-pr.sh" 99 >/dev/null
)
rc_block=$?
(
  cd "$T/proj"
  SELF_REVIEW_CMD=agy AGY_STUB_STATUS=ERROR AGY_STUB_RESPONSE="APPROVE" \
    "$ROOT/scripts/self-review-pr.sh" 99 >/dev/null 2>&1
)
rc_err=$?
set -e
[ "$rc_block" -eq 2 ]
[ "$rc_err" -eq 1 ]
echo "PASS: self-review-pr.sh returns exit 2 on BLOCK and fails closed on agy ERROR"

# ── 6. self-review-pr.sh reuses clean HEAD_SHA checkout (no ro-.git worktree add)
grep -qF "already a clean checkout of PR #99 at head $HEAD_SHA" <(jq -r '.message.content' "$AGY_STDIN_LOG")
grep -qF -- 'write_to_file' "$AGY_ARGS_LOG"
grep -qF -- 'command(git diff)' "$AGY_ARGS_LOG"
echo "PASS: self-review-pr.sh reuses clean HEAD checkout and sets agy read-only tool allow/deny"

# ── 7. entrypoint.sh seeds OAuth + onboarding.json without GEMINI_API_KEY ────
EP_HOME="$T/ep-home"
mkdir -p "$EP_HOME" "$T/ep-run"
printf 'oauth-secret-token\n' > "$T/ep-run/agy-oauth-token"
printf 'installation_uuid: "test"\n' > "$T/ep-run/agy-jetski-state"
sed "s|/run/agy-oauth-token|$T/ep-run/agy-oauth-token|g; s|/run/agy-jetski-state|$T/ep-run/agy-jetski-state|g" \
    "$ROOT/entrypoint.sh" > "$T/ep-test.sh"
chmod +x "$T/ep-test.sh"
env -u GEMINI_API_KEY HOME="$EP_HOME" WORKER_CMD=agy SANDBOX_PROJECT_DIR="$T/proj" \
    "$T/ep-test.sh" true
[ -f "$EP_HOME/.gemini/antigravity-cli/antigravity-oauth-token" ]
[ "$(stat -c %a "$EP_HOME/.gemini/antigravity-cli/antigravity-oauth-token")" = "600" ]
jq -e '.onboardingComplete == true and (.modelProvider == null)' "$EP_HOME/.gemini/antigravity-cli/settings.json" >/dev/null
jq -e '.onboardingComplete == true and .consumerOnboardingComplete == true' "$EP_HOME/.gemini/antigravity-cli/cache/onboarding.json" >/dev/null
echo "PASS: entrypoint.sh seeds OAuth token, settings.json, and cache/onboarding.json by default"

# ── 8. llm-start.sh prefers OAuth for agy (no GEMINI_API_KEY warning/leak) ───
grep -qF '_AGY_OAUTH_TOKEN="$HOME/.gemini/antigravity-cli/antigravity-oauth-token"' "$ROOT/llm-start.sh"
grep -qF 'if [ "$_NEEDS_GEMINI_API_KEY" = "1" ] && [ -n "${GEMINI_API_KEY:-}" ]; then' "$ROOT/llm-start.sh"
echo "PASS: llm-start.sh gates GEMINI_API_KEY discovery/propagation on OAuth absence or legacy gemini"
