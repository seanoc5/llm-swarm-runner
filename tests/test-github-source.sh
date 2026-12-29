#!/usr/bin/env bash
#
# test-github-source.sh — issue #1210: GITHUB_SOURCE=gh|cminder. With cminder the
# watcher's read-only PR/issue/CI polls (pr_poll_pass, pr_open_details_load /
# pr_ci, activity_poll_pass, blocked_pr_sweep_pass) read corpusminder's
# GET /api/v1/swarm/github-refs with ZERO gh calls, and fall back to gh when the
# mirror is unreachable, erroring, disabled, never synced or stale. closeSkipped
# suppresses reap decisions. curl and gh are stubs on PATH; no network, no tmux.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { if [ "$2" = "$3" ]; then green "$1"; else red "$1 (expected [$2] got [$3])"; fi; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WATCH="$ROOT/scripts/coordinator-watch.sh"
T="$(mktemp -d -t github-source-XXXXXX)"; trap 'rm -rf "$T"' EXIT
P="$T/proj"; mkdir -p "$P/.swarm" "$T/bin" "$T/fix"
git -C "$P" init -q -b master
git -C "$P" remote add origin https://github.com/SeanOC5/Test-Repo.git
git -C "$P" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$P" worktree add -q -b fix/issue-77 "$T/wt-issue-77" >/dev/null

# ── stubs ────────────────────────────────────────────────────────────────────
CURL_LOG="$T/curl.log"; GH_LOG="$T/gh.log"; MODE="$T/mode"
: > "$CURL_LOG"; : > "$GH_LOG"; echo ok > "$MODE"
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
out=""; prev=""; url=""
for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; url="$a"; done
printf '%s\n' "$url" >> "$CURL_LOG"
case "$(cat "$MODE")" in
    unreachable) exit 7 ;;
    http503) : > "$out"; printf 503; exit 0 ;;
esac
kind="$(sed -E 's/.*[?&]kind=([A-Z]+).*/\1/' <<< "$url")"
state="$(sed -E 's/.*[?&]state=([A-Z]+).*/\1/' <<< "$url")"
cp "$FIX/$kind-$state.json" "$out"; printf 200
STUB
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
    "pr list") cat "$FIX/gh-pr.out" 2>/dev/null ;;
    "issue list") cat "$FIX/gh-issue.out" 2>/dev/null ;;
esac
exit 0
STUB
chmod +x "$T/bin/curl" "$T/bin/gh"
export PATH="$T/bin:$PATH" CURL_LOG GH_LOG MODE FIX="$T/fix"
export CMINDER_URL="http://cminder.test" CMINDER_API_KEY="secret-key-123"

# mirror <kind> <state> <staleSeconds|null> <closeSkipped> <enabled> <refs-json>
mirror() {
    jq -n --arg k "$1" --arg s "$2" --argjson stale "$3" --argjson cs "$4" --argjson en "$5" --argjson refs "$6" \
        '{repo:"seanoc5/test-repo", sync:{enabled:$en, lastOkAt:(if $stale==null then null else "2026-12-29T18:00:00Z" end),
          lastError:null, closeSkipped:$cs, staleSeconds:$stale}, refs:$refs}' > "$T/fix/$1-$2.json"
}
fresh_all() {  # fresh mirror for every kind/state the passes ask for
    local refs_pr="$1" refs_iss="${2:-[]}"
    mirror PR OPEN 30 false true "$refs_pr"; mirror PR ALL 30 false true "$refs_pr"
    mirror PR MERGED 30 false true '[]'; mirror ISSUE CLOSED 30 false true "$refs_iss"; mirror ISSUE OPEN 30 false true '[]'
}
gh_calls() { wc -l < "$GH_LOG" | tr -d ' '; }
curl_calls() { wc -l < "$CURL_LOG" | tr -d ' '; }
reset() { : > "$CURL_LOG"; : > "$GH_LOG"; : > "$P/.swarm/events.log"; rm -rf "$P/.swarm/github-source-state"; echo ok > "$MODE"; }

# ── pull the functions under test out of the watcher ─────────────────────────
# shellcheck disable=SC1090
eval "$(sed -n '/^pr_body_fill() {/,/^}/p; /^pr_open_details_load() {/,/^}/p; /^pr_risk_glyph() {/,/^}/p; /^pr_ci_state() {/,/^}/p; /^pr_poll_pass() {/,/^}/p; /^activity_poll_pass() {/,/^}/p; /^blocked_pr_sweep_pass() {/,/^}/p; /^log_event() {/,/^}/p; /^log_skip() {/,/^}/p; /^pr_flag_apply() {/,/^}/p' "$WATCH")"
. "$ROOT/scripts/_github-source.sh"
PROJECT_DIR="$P"; WORKSPACE="$T"; EVENTS_LOG="$P/.swarm/events.log"; DRY_RUN=0
GITHUB_SOURCE_LOG_SECS=0
CI_ROLLUP_DROP_LIVENESS_JQ='def ci_real: map(select((.context // .name // "") != "swarm/worker"));'
declare -gA PR_RISK_CACHE=() PR_CI_CACHE=() PR_HOLD_CACHE=() PR_MERGE_CACHE=() PR_BODY_FILLED=()
declare -gA ORPHAN_PR_LOGGED=() FOLLOWUP_SKIP_LOGGED=() ACTIVITY_ANNOUNCED_PR=() ACTIVITY_ANNOUNCED_ISSUE=()
PR_RISK_LOADED=0; PR_FROM_MIRROR=0; WATCH_WINDOW_FLAG_RISK=1; WATCHER_AUTOCLOSE=0; WATCHER_AUTOCLOSE_MODE=merged
WATCH_SIDELINED_CI_NOTE=0; WATCH_CONFLICT_BRIEF=0; WATCH_CHECK_ON_DONE=0
ACTIVITY_POLL_OVERLAP_SECS=30; LAST_ACTIVITY_POLL_TS="2026-12-29T00:00:00Z"
SWARM_PARKED_FILE="$T/none"; LAST_BLOCKED_PR_SWEEP=0; WATCH_BLOCKED_PR_SWEEP_SECS=1
FLAGS="$T/flags.log"; ACTIVITY="$T/activity.log"; NOTES="$T/notes.log"; : > "$FLAGS"; : > "$ACTIVITY"; : > "$NOTES"
is_own_worktree_dir() { [ -d "$1" ]; }
worker_pane_busy() { return 1; }
worker_brief_pending() { return 1; }
clear_window_flag() { :; }
set_window_flag() { echo "$1 $2 $3" >> "$FLAGS"; }
pr_ci_green_note() { echo "green $1 $2" >> "$NOTES"; }
pr_ci_green_markers_clear() { :; }
pr_predates_worktree() { return 1; }
has_live_window() { return 1; }
cleanup_eligible_workers() { echo cleanup >> "$NOTES"; }
maybe_run_check() { :; }
swarm_already_reaped() { return 1; }
activity_worktree_still_live() { return 1; }
swarm_self_merged() { return 1; }
on_activity() { printf '%s\n' "$1" >> "$ACTIVITY"; return 0; }
coord_inbox_write() { echo "inbox $1" >> "$NOTES"; }
coord_ring_doorbell() { :; }

OPEN_PR='[{"number":901,"kind":"PR","state":"OPEN","isDraft":false,"title":"t","branch":"fix/issue-77","headSha":"aaaaaaa1111111111111111111111111111111aa","ciStatus":"SUCCESS","mergeable":"MERGEABLE","labels":[],"updatedAtGh":"2026-12-29T10:00:00Z"}]'
MERGED_PR='[{"number":902,"kind":"PR","state":"MERGED","isDraft":false,"title":"m","branch":"fix/issue-77","headSha":"bbbbbbb","ciStatus":"SUCCESS","mergeable":"UNKNOWN","labels":[],"updatedAtGh":"2026-12-29T11:00:00Z"}]'

# ── 1. default gh: behaviour unchanged, zero curl calls ──────────────────────
reset; unset GITHUB_SOURCE; GITHUB_SOURCE=gh
printf '901\tfix/issue-77\n' > /dev/null
printf 'fix/issue-77\tOPEN\t901\t2026-12-29T10:00:00Z\tfalse\n' > "$FIX/gh-pr.out"
pr_poll_pass
check "GITHUB_SOURCE=gh makes no mirror call" 0 "$(curl_calls)"
[ "$(gh_calls)" -ge 1 ] || red "gh mode did not call gh"
green "GITHUB_SOURCE=gh still reads via gh"

# ── 2. cminder hit: pr_poll_pass, pr_ci, activity_poll_pass with 0 gh calls ──
GITHUB_SOURCE=cminder
reset; fresh_all "$OPEN_PR" '[{"number":55,"kind":"ISSUE","state":"CLOSED","title":"iss","branch":null}]'
mirror PR MERGED 30 false true '[{"number":903,"kind":"PR","state":"MERGED","title":"mm","branch":"fix/issue-500"}]'
: > "$FLAGS"; : > "$NOTES"
PR_RISK_LOADED=0; pr_poll_pass
check "cminder pr_poll_pass: zero gh calls" 0 "$(gh_calls)"
grep -q "iss-77 ✅ pr_done_idle pr=901" "$FLAGS" || red "pr_ci mapping SUCCESS->pass did not yield ✅: $(cat "$FLAGS")"
green "pr_ci: ciStatus SUCCESS maps to pass (✅) straight from the mirror"
[ "${PR_CI_CACHE[901]}" = pass ] && [ "${PR_MERGE_CACHE[901]%%$'\t'*}" = MERGEABLE ] || red "mergeable/ci cache not filled from mirror"
for pair in "FAILURE fail" "ERROR fail" "PENDING pending" "EXPECTED pending" "NONE none" "null none"; do
    set -- $pair
    v="\"$1\""; [ "$1" = null ] && v=null
    mirror PR OPEN 30 false true "$(jq -c --argjson v "$v" '.[0].ciStatus=$v' <<< "$OPEN_PR")"
    PR_RISK_LOADED=0; pr_open_details_load
    check "ciStatus $1 -> $2" "$2" "${PR_CI_CACHE[901]}"
done
mirror PR OPEN 30 false true "$OPEN_PR"
reset; LAST_ACTIVITY_POLL_TS="2026-12-29T00:00:00Z"; : > "$ACTIVITY"
activity_poll_pass
check "cminder activity_poll_pass: zero gh calls" 0 "$(gh_calls)"
grep -q "Issue #55 closed: iss" "$ACTIVITY" || red "mirror-closed issue not announced: $(cat "$ACTIVITY")"
grep -q "kind=ISSUE&state=CLOSED&limit=100&updatedSince=2026-12-29T00:00:00Z" "$CURL_LOG" || red "updatedSince not sent: $(cat "$CURL_LOG")"
grep -q "repo=seanoc5/test-repo" "$CURL_LOG" || red "repo not derived/lower-cased from origin: $(cat "$CURL_LOG")"
green "activity poll reads merged PRs + closed issues from the mirror with updatedSince"
# the mirror's lastOkAt is 18:00:00Z (lagging wall clock): the cursor must not pass it
# (minus the 30s overlap), or a merge the mirror syncs late would be skipped for good
check "mirror lag caps the activity cursor at lastOkAt - overlap" "2026-12-29T17:59:30Z" "$LAST_ACTIVITY_POLL_TS"
grep -q "github_source.hit" "$EVENTS_LOG" || red "no github_source.hit event"
green "github_source.hit is logged"
grep -q "secret-key" "$CURL_LOG" && red "API key leaked into curl argv"
green "API key stays out of curl's argv"

# blocked-issue sweep: mirror supplies open blocked issues and PR states
reset; fresh_all "$OPEN_PR"
mirror ISSUE OPEN 30 false true '[{"number":60,"kind":"ISSUE","state":"OPEN","labels":["blocked","blocked:pr-902"]}]'
mirror PR ALL 30 false true "$MERGED_PR"
: > "$NOTES"; LAST_BLOCKED_PR_SWEEP=0; blocked_pr_sweep_pass || true
check "cminder blocked sweep: only label edits touch gh" 0 "$(grep -vc '^issue edit' "$GH_LOG" || true)"
grep -q "issue edit 60 --remove-label blocked" "$GH_LOG" || red "merged blocker not unblocked: $(cat "$GH_LOG")"
green "blocked sweep reads issues + PR state from the mirror, mutates via gh"

# ── 3. fallbacks ─────────────────────────────────────────────────────────────
FALLN=950
fall() {  # <label> <reason-regex>
    FALLN=$((FALLN + 1))  # fresh PR number: the announce-dedup map persists across calls
    : > "$ACTIVITY"; LAST_ACTIVITY_POLL_TS="2026-12-29T00:00:00Z"
    printf '%s\tgh pr\tfix/issue-%s\n' "$FALLN" "$FALLN" > "$FIX/gh-pr.out"; : > "$FIX/gh-issue.out"
    activity_poll_pass
    [ "$(gh_calls)" -ge 2 ] || red "$1: no gh fallback"
    grep -q "PR #$FALLN merged" "$ACTIVITY" || red "$1: gh result not used"
    grep -Eq "github_source.fallback +reason=$2" "$EVENTS_LOG" || red "$1: no fallback event ($2): $(cat "$EVENTS_LOG")"
    green "$1: falls back to gh and logs reason=$2"
}
reset; fresh_all '[]'; mirror PR MERGED 900 false true '[]'; fall "stale mirror" "stale stale_secs=900"
reset; fresh_all '[]'; echo unreachable > "$MODE"; fall "unreachable mirror" "unreachable"
reset; fresh_all '[]'; echo http503 > "$MODE"; fall "HTTP 5xx" "http_503"
reset; fresh_all '[]'; mirror PR MERGED 30 false false '[]'; fall "sync disabled" "sync_disabled"
reset; fresh_all '[]'; mirror PR MERGED null false true '[]'; fall "never synced" "never_synced"
reset; fresh_all '[]'; mirror PR MERGED 30 true true '[]'; fall "closeSkipped activity poll" "close_skipped"
reset; fresh_all '[]'; (unset CMINDER_API_KEY; fall "no key configured" "no_config")

# ── 4. closeSkipped guard in pr_poll_pass ────────────────────────────────────
reset; echo ok > "$MODE"
mirror PR ALL 30 false true "$MERGED_PR"
: > "$NOTES"; PR_RISK_LOADED=0; pr_poll_pass
grep -q "orphan_no_window issue=77" "$EVENTS_LOG" || red "control: merged PR on a live worktree should be reap-detected: $(cat "$EVENTS_LOG")"
green "control: a MERGED PR on an unreaped worktree is detected when closeSkipped=false"
reset; mirror PR ALL 30 true true "$MERGED_PR"
PR_RISK_LOADED=0; pr_poll_pass
grep -q "orphan_no_window\|terminal_pr_detected" "$EVENTS_LOG" && red "closeSkipped=true must skip reap decisions: $(cat "$EVENTS_LOG")"
check "closeSkipped pr_poll_pass: zero gh calls" 0 "$(gh_calls)"
green "closeSkipped=true: no reap decision taken"

# ── 5. mirror stale: pr_ci falls back to gh, counted once per reason ─────────
reset; mirror PR OPEN 900 false true "$OPEN_PR"
PR_RISK_LOADED=0; pr_open_details_load
[ "$PR_FROM_MIRROR" = 0 ] || red "stale mirror must not feed the PR cache"
[ "$(gh_calls)" -ge 1 ] || red "stale pr_ci did not use gh"
green "pr_ci falls back to gh on a stale mirror"

# ── 6. mirror PR cache: body-banner hold is confirmed lazily with ONE gh read ─
reset; mirror PR OPEN 30 false true "$OPEN_PR"
PR_RISK_LOADED=0; pr_open_details_load
check "mirror pr_ci load makes no gh call" 0 "$(gh_calls)"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
[ "$1 $2" = "pr view" ] && printf '🟡 body\n> ⛔ **COORDINATOR HOLD** hold text\n'
exit 0
STUB
pr_body_fill 901; pr_body_fill 901
check "pr_body_fill reads the body once" 1 "$(gh_calls)"
check "body banner marks the PR held" hold "${PR_HOLD_CACHE[901]}"
check "body fill supplies the risk glyph" "🟡" "${PR_RISK_CACHE[901]}"

echo "all github-source checks passed"
