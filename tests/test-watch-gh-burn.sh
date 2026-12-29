#!/usr/bin/env bash
#
# test-watch-gh-burn.sh — issue #1209: how many `gh pr list|view` calls one watcher
# tick (pr_poll_pass + the pr_ci read + pr_status_sweep_pass) makes, counted with a
# stubbed gh. Asserts: an idle repo (no live worktree) makes 0; a repo with live
# worktrees whose PRs are open makes 1 (one shared snapshot); a worktree whose PR is
# gone from the open list adds exactly one single-branch lookup; never --state all
# --limit 500. WATCH_UNDER_TEST=<file> runs the same scenarios against another
# copy of the watcher (e.g. `git show origin/master:scripts/coordinator-watch.sh`)
# and only prints the counts, for the before/after numbers in the PR body.
set -euo pipefail
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WATCH="${WATCH_UNDER_TEST:-$ROOT/scripts/coordinator-watch.sh}"
REPORT_ONLY=0; [ -z "${WATCH_UNDER_TEST:-}" ] || REPORT_ONLY=1
T="$(mktemp -d -t gh-burn-XXXXXX)"; trap 'rm -rf "$T"' EXIT
PROJECT_DIR="$T/proj"; WORKSPACE="$T/ws"; mkdir -p "$PROJECT_DIR/.swarm" "$WORKSPACE"
EVENTS_LOG="$T/events.log"; : > "$EVENTS_LOG"; CALLS="$T/calls.log"; : > "$CALLS"

# gh stub: serves $T/prs.json (full PR objects incl. state) filtered by --state/--limit, applies --jq if given.
gh() {
    local a prev="" state="" expr="" limit=1000 head=""
    for a in "$@"; do
        case "$prev" in --state) state="$a" ;; --jq) expr="$a" ;; --limit) limit="$a" ;; --head) head="$a" ;; esac; prev="$a"
    done
    case "$1 $2" in
        "pr list")
            printf 'list state=%s limit=%s head=%s\n' "$state" "$limit" "$head" >> "$CALLS"
            [ ! -e "$T/gh-fail" ] || [ -z "$head" ] || return 1
            local f='.'; [ "$state" = "all" ] || f="map(select((.state|ascii_downcase) == \"$state\"))"
            [ -z "$head" ] || f="$f | map(select(.headRefName == \"$head\"))"
            local out; out="$(jq -c "$f | .[0:$limit]" "$T/prs.json")"
            if [ -n "$expr" ]; then jq -r "$expr" <<< "$out"; else printf '%s\n' "$out"; fi ;;
        "pr view") echo "view $3" >> "$CALLS"; echo "-" ;;
        api) return 0 ;;
    esac
}
log_event() { printf '%s %s\n' "$1" "${2:-}" >> "$EVENTS_LOG"; }
log_skip() { shift 2 2>/dev/null || true; :; }
for fn in pr_ci_jq pr_open_snapshot pr_open_snapshot_invalidate live_worktree_issues pr_open_details_load pr_risk_glyph pr_ci_state \
          pr_poll_pass pr_comment_hold_cached pr_status_desc idle_park_marker_live own_wt_dir_for_issue pr_status_sweep_pass pr_flag_apply; do
    eval "$(sed -n "/^${fn}() {/,/^}/p" "$WATCH")"
done
eval "$(sed -n "/^PR_COMMENT_HOLD_JQ='/,/(\.\[-1\] \/\/ \"\")'\$/p" "$WATCH")"
CI_ROLLUP_DROP_LIVENESS_JQ='def ci_real: map(select((.context // .name // "") != "swarm/worker"));'
declare -gA PR_PREV_OPEN_BRANCHES=() PR_TERM_PR=() PR_BRANCH_LOOKUP_AT=() PR_RISK_CACHE=() PR_CI_CACHE=() PR_HOLD_CACHE=() PR_MERGE_CACHE=() PR_BODY_FILLED=() PR_STATUS_LAST=() \
            ORPHAN_PR_LOGGED=() FOLLOWUP_SKIP_LOGGED=() SIDELINED_CI_NOTED=() CONFLICT_BRIEF_SENT=()
PR_BRANCH_LOOKUP_SECS=300; PR_OPEN_SNAP=""; PR_OPEN_SNAP_AT=0; PR_OPEN_SNAP_TTL_SECS=30; PR_RISK_LOADED=0; PR_FROM_MIRROR=0; PR_STATUS_BACKOFF_UNTIL=0
GITHUB_SOURCE=gh; github_source_is_cminder() { return 1; }
WATCH_WINDOW_FLAG_RISK=1; WATCHER_AUTOCLOSE=1; WATCHER_AUTOCLOSE_MODE=merged; WATCH_CHECK_ON_DONE=0
WATCH_SIDELINED_CI_NOTE=0; WATCH_CONFLICT_BRIEF=0; DRY_RUN=0; SWARM_PR_STATUS=1; WATCH_PR_STATUS_SWEEP_SECS=60
is_own_worktree_dir() { [ -d "$1" ]; }
worker_pane_busy() { return 1; }; worker_pane_state() { echo cli; }; worker_brief_pending() { return 1; }
clear_window_flag() { :; }; set_window_flag() { :; }; pr_ci_green_note() { :; }; pr_ci_green_markers_clear() { :; }
pr_predates_worktree() { return 1; }; has_live_window() { return 0; }; cleanup_eligible_workers() { echo cleanup >> "$T/cleanup.log"; }
maybe_run_check() { :; }; pr_comment_hold() { return 1; }

pr() { # number branch state draft
    jq -nc --argjson n "$1" --arg b "$2" --arg s "$3" --argjson d "$4" \
        '{number:$n, headRefName:$b, state:$s, isDraft:$d, createdAt:"2026-12-01T00:00:00Z", updatedAt:"2026-12-29T00:00:00Z", headRefOid:"sha\($n)",
          body:"🟡", mergeable:"MERGEABLE", baseRefName:"master", comments:[],
          statusCheckRollup:[{workflowName:"CI",name:"Fast",status:"COMPLETED",conclusion:"SUCCESS",completedAt:"2026-12-29T00:00:00Z"}]}'
}
tick() { # one timer tick as the watcher runs it: fresh snapshot, then poll, then sweep
    : > "$CALLS"
    pr_open_snapshot_invalidate 2>/dev/null || true
    pr_poll_pass; pr_status_sweep_pass
}
scenario() { # name  expected_calls_after  expected_pattern(optional)
    tick
    local n; n="$(wc -l < "$CALLS" | tr -d ' ')"
    printf '  %-58s gh calls/tick: %s\n' "$1" "$n"
    if [ "$REPORT_ONLY" = 0 ]; then
        [ "$n" = "$2" ] || red "$1: expected $2 gh call(s), got $n: $(tr '\n' ';' < "$CALLS")"
        green "$1: $n call(s)"
    fi
}

# 1. idle repo: 500 PRs, no live worktree
{ for i in $(seq 1 500); do pr "$i" "fix/issue-$i" MERGED false; done; } | jq -s . > "$T/prs.json"
scenario "idle repo (500 PRs, 0 worktrees)" 0
[ "$REPORT_ONLY" = 1 ] || { grep -q 'limit=500' "$CALLS" && red "still asks for --limit 500"; true; }

# 2. one live worktree, its PR is open (idle worker: also reads CI)
mkdir -p "$WORKSPACE/wt-issue-7"
{ pr 7 fix/issue-7 OPEN false; for i in $(seq 1 499); do pr "$((1000 + i))" "fix/issue-$((1000 + i))" MERGED false; done; } | jq -s . > "$T/prs.json"
scenario "1 worktree, PR open, idle worker (poll + CI + sweep)" 1

# 3. live worktree whose PR merged: open snapshot + one --head lookup
{ pr 7 fix/issue-7 MERGED false; for i in $(seq 1 499); do pr "$((1000 + i))" "fix/issue-$((1000 + i))" MERGED false; done; } | jq -s . > "$T/prs.json"
scenario "1 worktree, PR merged (open list + branch lookup)" 2
if [ "$REPORT_ONLY" = 0 ]; then
    grep -qx "list state=all limit=1 head=fix/issue-7" "$CALLS" || red "should look up only the missing branch: $(cat "$CALLS")"
    ! grep -q "limit=500\|limit=30" "$CALLS" || red "still asks for a wide --state all page"
fi

# 3b. the terminal PR is remembered: next tick is the snapshot alone
scenario "same worktree, merged PR already known (snapshot only)" 1

if [ "$REPORT_ONLY" = 0 ]; then
    reset_state() { PR_PREV_OPEN_BRANCHES=(); PR_TERM_PR=(); PR_BRANCH_LOOKUP_AT=(); : > "$T/cleanup.log"; rm -f "$T/gh-fail"; }

    # 3c. an OLD PR merges after 40 newer ones were opened: still found, still reaped
    reset_state
    { for i in $(seq 1 40); do pr "$((2000 + i))" "fix/issue-$((2000 + i))" MERGED false; done; pr 7 fix/issue-7 OPEN false; } | jq -s . > "$T/prs.json"
    tick   # worker's PR is open: seen in the open list
    { for i in $(seq 1 40); do pr "$((2000 + i))" "fix/issue-$((2000 + i))" MERGED false; done; pr 7 fix/issue-7 MERGED false; } | jq -s . > "$T/prs.json"
    : > "$T/cleanup.log"; tick
    grep -qx "list state=all limit=1 head=fix/issue-7" "$CALLS" || red "merged old PR not looked up by branch: $(cat "$CALLS")"
    [ -s "$T/cleanup.log" ] || red "old PR merged after 40 newer ones was missed (no cleanup)"
    green "old PR merging after 40 newer ones is found and its worktree handled"

    # 3d. a worker with no PR yet does not cost a call every tick
    reset_state; rmdir "$WORKSPACE/wt-issue-7"; mkdir -p "$WORKSPACE/wt-issue-8"
    { pr 9001 fix/issue-9001 OPEN false; } | jq -s . > "$T/prs.json"
    tick; n1="$(wc -l < "$CALLS" | tr -d ' ')"
    tick; n2="$(wc -l < "$CALLS" | tr -d ' ')"
    tick; n3="$(wc -l < "$CALLS" | tr -d ' ')"
    [ "$n1" = 2 ] && [ "$n2" = 1 ] && [ "$n3" = 1 ] || red "PR-less worker calls per tick: $n1/$n2/$n3 (want 2/1/1)"
    PR_BRANCH_LOOKUP_AT[fix/issue-8]=$(( $(date +%s) - 301 ))
    tick; [ "$(wc -l < "$CALLS" | tr -d ' ')" = 2 ] || red "PR-less worker not re-checked after the retry interval: $(cat "$CALLS")"
    green "PR-less worker: lookup once, then only every PR_BRANCH_LOOKUP_SECS (calls/tick 2,1,1, then 2 after expiry)"

    # 3e. a failed lookup is retried, not remembered as "no PR"
    reset_state; rmdir "$WORKSPACE/wt-issue-8"; mkdir -p "$WORKSPACE/wt-issue-9"
    { pr 9 fix/issue-9 MERGED false; } | jq -s . > "$T/prs.json"
    : > "$T/gh-fail"; tick
    [ ! -s "$T/cleanup.log" ] || red "cleanup ran despite a failed lookup"
    rm -f "$T/gh-fail"; tick
    [ -s "$T/cleanup.log" ] || red "failed lookup was not retried on the next tick"
    green "a failed lookup is retried on the next tick"

    # 3f. watcher restart (empty state) with an already merged PR: found by one lookup
    reset_state
    tick
    grep -qx "list state=all limit=1 head=fix/issue-9" "$CALLS" || red "restart did not look the merged PR up: $(cat "$CALLS")"
    [ -s "$T/cleanup.log" ] || red "restart did not handle the already merged PR"
    green "restart with an already merged PR: found by one lookup and handled"
    rmdir "$WORKSPACE/wt-issue-9"; mkdir -p "$WORKSPACE/wt-issue-7"
fi

# 4. two ticks inside one TTL window without invalidation share one open snapshot
if [ "$REPORT_ONLY" = 0 ]; then
    { pr 7 fix/issue-7 OPEN false; } | jq -s . > "$T/prs.json"
    pr_open_snapshot_invalidate; : > "$CALLS"; pr_poll_pass; pr_status_sweep_pass
    [ "$(wc -l < "$CALLS" | tr -d ' ')" = 1 ] || red "poll+sweep in one tick should share one snapshot: $(cat "$CALLS")"
    green "pr_poll_pass and pr_status_sweep_pass share one open-PR read per tick"
fi

# 5. llm-start.sh's pane scan treats a watcher from a sibling checkout as live
if [ "$REPORT_ONLY" = 0 ]; then
    eval "$(sed -n '/^watcher_pane_scan() {/,/^}/p' "$ROOT/llm-start.sh")"
    tmux() { printf '0 0 /opt/work/llm-swarm-runner-agy/scripts/coordinator-watch.sh /opt/work/proj\n'; }
    [ "$(watcher_pane_scan s:util /opt/work/llm-swarm-runner/scripts/coordinator-watch.sh)" = "live" ] \
        || red "a sibling checkout's live watcher was not detected"
    green "watcher_pane_scan sees a watcher launched from a sibling llm-swarm-runner checkout"
    tmux() { printf '1 3 /opt/work/llm-swarm-runner-agy/scripts/coordinator-watch.sh /opt/work/proj\n'; }
    [ "$(watcher_pane_scan s:util /opt/work/llm-swarm-runner/scripts/coordinator-watch.sh)" = "3" ] \
        || red "a sibling checkout's dead corpse was not reported"
    green "…and its dead corpse is still reaped"
fi
