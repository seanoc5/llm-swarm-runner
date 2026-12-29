#!/usr/bin/env bash
#
# test-github-source.sh — issue #1210: GITHUB_SOURCE=gh|cminder. With cminder the
# watcher's read-only PR/issue/CI polls (pr_poll_pass, pr_open_details_load /
# pr_ci, activity_poll_pass, blocked_pr_sweep_pass) read corpusminder's
# GET /api/v1/swarm/github-refs with ZERO gh calls, and fall back to gh when the
# mirror is unreachable, erroring, disabled, never synced or stale. closeSkipped
# suppresses reap decisions. The mirror's ciStatus is only a change signal: the
# real CI state is one gh read per changed PR (pass/fail/pending cases below).
# curl and gh are stubs on PATH; no network, no tmux.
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
printf '%s\n' "${*:1:5}" | head -n1 >> "$GH_LOG"   # one line per call: the jq arg is multi-line
case "$1 $2" in
    "pr list")  # issue #1209: the open-PR snapshot (JSON, has statusCheckRollup) vs the per-branch TSV lookup
        case "$*" in
            *statusCheckRollup*) cat "$FIX/gh-open.json" 2>/dev/null || echo '[]' ;;
            *)                   cat "$FIX/gh-pr.out" 2>/dev/null ;;
        esac ;;
    "issue list") cat "$FIX/gh-issue.out" 2>/dev/null ;;
    "pr view")  # one canned file per read kind and PR; a missing file = gh failure
        case "$*" in
            *statusCheckRollup*) f="$FIX/ci-$3.out" ;;
            *createdAt*)         f="$FIX/created-$3.out" ;;
            *body,baseRefName*)  f="$FIX/view-$3.json" ;;
            *)                   f="$FIX/none" ;;
        esac
        [ -f "$f" ] || exit 1
        cat "$f" ;;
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
reset() { pr_open_snapshot_invalidate; : > "$CURL_LOG"; : > "$GH_LOG"; : > "$P/.swarm/events.log"; rm -rf "$P/.swarm/github-source-state"; echo ok > "$MODE"; }

# ── pull the functions under test out of the watcher ─────────────────────────
# shellcheck disable=SC1090
eval "$(sed -n '/^pr_ci_jq() {/,/^}/p; /^pr_ci_read_gh() {/,/^}/p; /^conflict_brief_pass_one() {/,/^}/p; /^sidelined_ci_failing_note() {/,/^}/p; /^pr_body_fill() {/,/^}/p; /^pr_open_details_load() {/,/^}/p; /^pr_open_snapshot() {/,/^}/p; /^pr_open_snapshot_invalidate() {/,/^}/p; /^live_worktree_issues() {/,/^}/p; /^pr_risk_glyph() {/,/^}/p; /^pr_ci_state() {/,/^}/p; /^pr_poll_pass() {/,/^}/p; /^activity_poll_pass() {/,/^}/p; /^blocked_pr_sweep_pass() {/,/^}/p; /^log_event() {/,/^}/p; /^log_skip() {/,/^}/p; /^pr_flag_apply() {/,/^}/p' "$WATCH")"
eval "$(sed -n '/^maybe_run_check() {/,/^}/p' "$WATCH" | sed '1s/maybe_run_check/real_maybe_run_check/')"
eval "$(sed -n '/^pr_ci_green_note() {/,/^}/p' "$WATCH" | sed '1s/pr_ci_green_note/real_pr_ci_green_note/')"
. "$ROOT/scripts/_checkout-staleness.sh"
. "$ROOT/scripts/_github-source.sh"
PROJECT_DIR="$P"; WORKSPACE="$T"; EVENTS_LOG="$P/.swarm/events.log"; DRY_RUN=0
GITHUB_SOURCE_LOG_SECS=0
CI_ROLLUP_DROP_LIVENESS_JQ='def ci_real: map(select((.context // .name // "") != "swarm/worker"));'
declare -gA PR_PREV_OPEN_BRANCHES=() PR_TERM_PR=() PR_BRANCH_LOOKUP_AT=() PR_RISK_CACHE=() PR_CI_CACHE=() PR_HOLD_CACHE=() PR_MERGE_CACHE=() PR_BODY_FILLED=()
PR_BRANCH_LOOKUP_SECS=300
declare -gA PR_CI_SIG=() PR_CI_RES=() PR_CI_AT=() PR_CREATED_AT_CACHE=() CONFLICT_BRIEF_SENT=() SIDELINED_CI_NOTED=()
PR_CI_PENDING_REFRESH_SECS=300; CI_FAILING_RING_DIR="$T/ring"
declare -gA ORPHAN_PR_LOGGED=() FOLLOWUP_SKIP_LOGGED=() ACTIVITY_ANNOUNCED_PR=() ACTIVITY_ANNOUNCED_ISSUE=()
PR_OPEN_SNAP=""; PR_OPEN_SNAP_AT=0; PR_OPEN_SNAP_TTL_SECS=30; PR_RISK_LOADED=0; PR_FROM_MIRROR=0; WATCH_WINDOW_FLAG_RISK=1; WATCHER_AUTOCLOSE=0; WATCHER_AUTOCLOSE_MODE=merged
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
CHECKS="$T/checks.log"; : > "$CHECKS"
maybe_run_check() { printf '%s|' "$@" >> "$CHECKS"; echo >> "$CHECKS"; }
pr_comment_hold() { return 1; }
queue_conflict_brief() { echo "$3" >> "$T/briefs.log"; return 0; }
followup_brief_postdates_pr() { echo "$1" >> "$T/postdates.log"; return 1; }
reconcile_missing_outcome() { :; }
pr_state_for_worktree() { echo MERGED; }
check_json_state() { :; }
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
echo pass > "$FIX/ci-901.out"
reset; fresh_all "$OPEN_PR" '[{"number":55,"kind":"ISSUE","state":"CLOSED","title":"iss","branch":null}]'
mirror PR MERGED 30 false true '[{"number":903,"kind":"PR","state":"MERGED","title":"mm","branch":"fix/issue-500"}]'
: > "$FLAGS"; : > "$NOTES"
PR_RISK_LOADED=0; pr_poll_pass
check "cminder pr_poll_pass: no gh list call (only the one per-PR CI read)" 0 "$(grep -c '^pr list\|^issue list' "$GH_LOG" || true)"
check "cminder pr_poll_pass: exactly one gh CI read for the new PR" 1 "$(gh_calls)"
grep -q "iss-77 ✅ pr_done_idle pr=901" "$FLAGS" || red "gh-resolved pass did not yield ✅: $(cat "$FLAGS")"
green "pr_ci: the PR's CI state comes from the gh rollup read, not the mirror value"
[ "${PR_CI_CACHE[901]}" = pass ] && [ "${PR_MERGE_CACHE[901]%%$'\t'*}" = MERGEABLE ] || red "mergeable/ci cache not filled"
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
reset; fresh_all '[]'; jq '.sync.lastOkAt="not-a-date"' "$FIX/PR-MERGED.json" > "$FIX/x.json" && mv "$FIX/x.json" "$FIX/PR-MERGED.json"
fall "no usable sync time for the cursor cap" "no_sync_time"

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
reset
jq -n '{body:"🟡 body\n> ⛔ **COORDINATOR HOLD** hold text\n", baseRefName:"develop"}' > "$FIX/view-901.json"
pr_body_fill 901; pr_body_fill 901
check "pr_body_fill reads the body once" 1 "$(gh_calls)"
check "body banner marks the PR held" hold "${PR_HOLD_CACHE[901]}"
check "body fill supplies the risk glyph" "🟡" "${PR_RISK_CACHE[901]}"
check "body fill supplies the base branch" develop "$(cut -f3 <<< "${PR_MERGE_CACHE[901]}")"


# ── 7. A1: the mirror's ciStatus is only a change signal ─────────────────────
# open901 <ciStatus> [headSha] [updatedAtGh]: serve PR 901 from the mirror
open901() {
    mirror PR OPEN 30 false true "$(jq -c --arg c "$1" --arg h "${2:-aaaaaaa1111111111111111111111111111111aa}" --arg u "${3:-2026-12-29T10:00:00Z}" \
        '.[0] | .ciStatus=$c | .headSha=$h | .updatedAtGh=$u | [.]' <<< "$OPEN_PR")"
}
load() { PR_RISK_LOADED=0; pr_open_details_load; }
fresh_ci() { reset; PR_CI_SIG=(); PR_CI_RES=(); PR_CI_AT=(); }

# (a) pending swarm/worker hides a green CI: mirror PENDING, real rollup pass
fresh_ci; echo pass > "$FIX/ci-901.out"; open901 PENDING; load
check "mirror PENDING from swarm/worker alone, real checks green -> pass" pass "${PR_CI_CACHE[901]}"
# (b) an error mark on swarm/worker is not failed CI: mirror ERROR, real pass
fresh_ci; echo pass > "$FIX/ci-901.out"; open901 ERROR; load
check "mirror ERROR from swarm/worker alone -> pass, not fail" pass "${PR_CI_CACHE[901]}"
# (c) 'ready' with no CI is not green: mirror SUCCESS, real rollup has no checks
fresh_ci; echo none > "$FIX/ci-901.out"; open901 SUCCESS; load
check "mirror SUCCESS but no real CI -> none, not pass" none "${PR_CI_CACHE[901]}"
# real failure still shows as fail
fresh_ci; echo fail > "$FIX/ci-901.out"; open901 FAILURE; load
check "real failing check -> fail" fail "${PR_CI_CACHE[901]}"

# unchanged signal: no further gh read
reset; load; load
check "unchanged (headSha, ciStatus, updatedAtGh): no gh read" 0 "$(gh_calls)"
# each signal part changing costs exactly one read, and the result follows gh
echo pass > "$FIX/ci-901.out"
reset; open901 FAILURE bbbbbbb2222222222222222222222222222222bb; load
check "headSha changed: one gh read" 1 "$(gh_calls)"
check "headSha changed: new result used" pass "${PR_CI_CACHE[901]}"
reset; open901 SUCCESS bbbbbbb2222222222222222222222222222222bb; load
check "ciStatus changed: one gh read" 1 "$(gh_calls)"
reset; open901 SUCCESS bbbbbbb2222222222222222222222222222222bb 2026-12-29T12:00:00Z; load
check "updatedAtGh changed: one gh read" 1 "$(gh_calls)"
reset; load
check "same signal again: no gh read" 0 "$(gh_calls)"

# pending: re-read at the slower rate even when the signal is unchanged
fresh_ci; echo pending > "$FIX/ci-901.out"; open901 PENDING; load
check "pending result cached" pending "${PR_CI_CACHE[901]}"
reset; echo pass > "$FIX/ci-901.out"; load
check "pending, within PR_CI_PENDING_REFRESH_SECS: no gh read" 0 "$(gh_calls)"
PR_CI_AT[901]=$(( $(date +%s) - 400 )); reset; load
check "pending past PR_CI_PENDING_REFRESH_SECS: one gh read" 1 "$(gh_calls)"
check "pending refresh picks up the finished result" pass "${PR_CI_CACHE[901]}"
PR_CI_AT[901]=$(( $(date +%s) - 4000 )); reset; load
check "a resolved (non-pending) PR is never polled on a timer" 0 "$(gh_calls)"

# A1: none and fail are re-read on the same timer (the mirror signal can stay
# PENDING/FAILURE while the real checks turn green); only pass rests on the signal
for was in none fail; do
    fresh_ci; echo "$was" > "$FIX/ci-901.out"; open901 PENDING; load
    check "A1: $was result cached" "$was" "${PR_CI_CACHE[901]}"
    reset; echo pass > "$FIX/ci-901.out"; load
    check "A1: $was, within the refresh window: no gh read" 0 "$(gh_calls)"
    PR_CI_AT[901]=$(( $(date +%s) - 400 )); reset; load
    check "A1: $was past PR_CI_PENDING_REFRESH_SECS: one gh read (signal unchanged)" 1 "$(gh_calls)"
    check "A1: $was then pass: the PR turns green" pass "${PR_CI_CACHE[901]}"
done

# gh failure: never guess pass/fail; keep the last result, retry next pass
fresh_ci; rm -f "$FIX/ci-901.out"; open901 SUCCESS; load
check "first read fails: unknown stays pending (not mirror SUCCESS)" pending "${PR_CI_CACHE[901]}"
grep -Eq "github_source.fallback +reason=ci_read_failed" "$EVENTS_LOG" || red "ci_read_failed not logged"
reset; echo pass > "$FIX/ci-901.out"; load
check "failed read is retried on the next pass" 1 "$(gh_calls)"
check "retry result used" pass "${PR_CI_CACHE[901]}"
green "A1: mirror ciStatus is a change signal; real CI comes from one gh read per changed PR"

# the shared jq reducer, run for real against rollup samples
CIJQ="$CI_ROLLUP_DROP_LIVENESS_JQ$(pr_ci_jq)"' ci'
ci_of() { jq -r "$CIJQ" <<< "{\"statusCheckRollup\":$1}"; }
W='{"name":"build","workflowName":"CI","status":"COMPLETED","conclusion":"SUCCESS","completedAt":"2026-12-29T10:00:00Z"}'
check "jq: green check + pending swarm/worker -> pass" pass "$(ci_of "[$W,{\"context\":\"swarm/worker\",\"state\":\"PENDING\"}]")"
check "jq: green check + errored swarm/worker -> pass" pass "$(ci_of "[$W,{\"context\":\"swarm/worker\",\"state\":\"ERROR\"}]")"
check "jq: only swarm/worker -> none" none "$(ci_of '[{"context":"swarm/worker","state":"SUCCESS"}]')"
check "jq: failed check -> fail" fail "$(ci_of '[{"name":"build","workflowName":"CI","status":"COMPLETED","conclusion":"FAILURE","completedAt":"2026-12-29T10:00:00Z"}]')"
check "jq: running check -> pending" pending "$(ci_of '[{"name":"build","workflowName":"CI","status":"IN_PROGRESS","conclusion":""}]')"
green "A1: gh rollup reducer ignores swarm/worker"

# ── 8. A2: conflict brief names the real base branch ─────────────────────────
mkdir -p "$T/ring"; BRIEFS="$T/briefs.log"; : > "$BRIEFS"
CONF_PR="$(jq -c '.[0].mergeable="CONFLICTING"' <<< "$OPEN_PR")"
brief_case() {  # <view-json|-> <head-suffix>
    fresh_ci; echo pass > "$FIX/ci-901.out"; CONFLICT_BRIEF_SENT=(); : > "$BRIEFS"
    if [ "$1" = - ]; then rm -f "$FIX/view-901.json"; else printf '%s' "$1" > "$FIX/view-901.json"; fi
    mirror PR OPEN 30 false true "$CONF_PR"; load
    conflict_brief_pass_one 77 901 "$T/wt-issue-77"
}
brief_case '{"body":"b","baseRefName":"develop"}'
check "conflict brief names the PR's real base branch" develop "$(cat "$BRIEFS")"
git -C "$P" update-ref refs/remotes/origin/master HEAD
brief_case '{"body":"b","baseRefName":""}'
check "no base in the gh read: origin's default branch" master "$(cat "$BRIEFS")"
git -C "$P" update-ref -d refs/remotes/origin/master
brief_case '{"body":"b","baseRefName":""}'
check "no base anywhere: no brief written (never 'the default branch')" "" "$(cat "$BRIEFS")"
[ -z "${CONFLICT_BRIEF_SENT[901]:-}" ] || red "skipped brief must not be recorded as sent"
brief_case -
check "gh read fails: no brief this pass" "" "$(cat "$BRIEFS")"
[ -z "${CONFLICT_BRIEF_SENT[901]:-}" ] || red "skipped brief must not be recorded as sent (retry next pass)"
brief_case '{"body":"> ⛔ **COORDINATOR HOLD** x","baseRefName":"develop"}'
check "held PR: no conflict brief" "" "$(cat "$BRIEFS")"
green "A2: conflict brief resolves the base branch (gh read, then origin default) or waits"

# ── 9. A3: real creation time for the follow-up guard ────────────────────────
: > "$CHECKS"; WATCH_CHECK_ON_DONE=1
reset; mirror PR ALL 30 false true "$OPEN_PR"; PR_RISK_LOADED=0; pr_poll_pass
grep -q '^'"$T"'/wt-issue-77|77|||901|$' "$CHECKS" || red "mirror without createdAtGh must pass an EMPTY created time (updatedAtGh is not one): $(cat "$CHECKS")"
: > "$CHECKS"; mirror PR ALL 30 false true "$(jq -c '.[0].createdAtGh="2026-12-28T08:00:00Z"' <<< "$OPEN_PR")"; pr_poll_pass
grep -q '|77||2026-12-28T08:00:00Z|901|$' "$CHECKS" || red "createdAtGh present: pass it through: $(cat "$CHECKS")"
WATCH_CHECK_ON_DONE=0
WT="$T/wt-issue-77"; ST="$WT/.swarm/tasks/status"; rm -rf "$ST"; mkdir -p "$ST"
: > "$T/postdates.log"; reset; echo 2026-12-27T09:00:00Z > "$FIX/created-901.out"
real_maybe_run_check "$WT" 77 "" "" 901
check "A3: the guard gets the real creation time read via gh" "2026-12-27T09:00:00Z" "$(cat "$T/postdates.log")"
check "A3: one gh read" 1 "$(gh_calls)"
rm -rf "$ST"; mkdir -p "$ST"; reset; : > "$T/postdates.log"
real_maybe_run_check "$WT" 77 "" "" 901
check "A3: creation time cached, no second gh read" 0 "$(gh_calls)"
rm -rf "$ST"; mkdir -p "$ST"; reset; : > "$T/postdates.log"
real_maybe_run_check "$WT" 77 "" "2026-12-20T00:00:00Z" 903
check "A3: a time already known (gh mode) is used as is, no gh read" 0 "$(gh_calls)"
rm -rf "$ST"; mkdir -p "$ST"; reset; : > "$T/postdates.log"
real_maybe_run_check "$WT" 77 "" "" 904   # no created-904.out: gh fails
check "A3: unreadable creation time: check skipped" "" "$(ls "$ST")"
check "A3: unreadable creation time: guard never ran on a guess" "" "$(cat "$T/postdates.log")"
green "A3: follow-up guard uses the real PR creation time, or skips"

# ── 10. A4: an unreadable PR body skips the note ─────────────────────────────
fresh_ci; echo fail > "$FIX/ci-901.out"; CONF_FAIL="$(jq -c '.[0].ciStatus="FAILURE"' <<< "$OPEN_PR")"
mirror PR OPEN 30 false true "$CONF_FAIL"; load
mkdir -p "$WT/.swarm"; : > "$WT/.swarm/sidelined"; : > "$NOTES"; SIDELINED_CI_NOTED=()
rm -f "$FIX/view-901.json"
pr_body_fill 901 && red "pr_body_fill must report a failed read"
[ -z "${PR_BODY_FILLED[901]:-}" ] || red "a failed read must not mark the PR filled"
sidelined_ci_failing_note 77 901 false "$WT"
check "failed body read: no note" 0 "$(grep -c '^inbox' "$NOTES" || true)"
printf '%s' '{"body":"plain","baseRefName":"master"}' > "$FIX/view-901.json"
sidelined_ci_failing_note 77 901 false "$WT"
check "readable body: the note is written" 1 "$(grep -c '^inbox' "$NOTES" || true)"
green "A4: body-read failure skips the note"

# ── 11. A2: an already-noted PR costs no gh read ─────────────────────────────
H901=aaaaaaa1111111111111111111111111111111aa
fresh_ci; echo fail > "$FIX/ci-901.out"; mirror PR OPEN 30 false true "$CONF_FAIL"; load
printf '%s' '{"body":"plain","baseRefName":"master"}' > "$FIX/view-901.json"
SIDELINED_CI_NOTED=([901]="$H901"); reset
sidelined_ci_failing_note 77 901 false "$WT"
check "A2: sidelined, already noted: no gh call" 0 "$(gh_calls)"
SIDELINED_CI_NOTED=(); : > "$NOTES"; reset
sidelined_ci_failing_note 77 901 false "$WT"
check "A2: sidelined, not yet noted: one gh read and a note" "1 1" "$(gh_calls) $(grep -c '^inbox' "$NOTES" || true)"
PR_CI_GREEN_NOTED_DIR="$T/green-noted"; PR_CI_GREEN_RING_DIR="$T/green-ring"; mkdir -p "$PR_CI_GREEN_NOTED_DIR"
fresh_ci; echo pass > "$FIX/ci-901.out"; mirror PR OPEN 30 false true "$OPEN_PR"; load
: > "$PR_CI_GREEN_NOTED_DIR/901-$H901"; reset
real_pr_ci_green_note 77 901
check "A2: green note already written: no gh call" 0 "$(gh_calls)"
rm -f "$PR_CI_GREEN_NOTED_DIR/901-$H901"; : > "$NOTES"; reset
real_pr_ci_green_note 77 901
check "A2: green note not yet written: one gh read and a note" "1 1" "$(gh_calls) $(grep -c '^inbox' "$NOTES" || true)"
green "A2: already-noted PRs make no gh call"

echo "all github-source checks passed"
