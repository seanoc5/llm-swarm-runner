#!/usr/bin/env bash
#
# requeue.sh — drop a follow-up task brief into a worker's v2 inbox.
#
# Usage:
#   requeue.sh <wt-path|issue-N> <brief-file>     # brief read from file
#   requeue.sh <wt-path|issue-N> -                # brief read from stdin
#   echo "..." | requeue.sh <wt-path|issue-N> -
#
# Wraps the atomic mktemp+mv pattern so the listener never sees a
# half-written brief. Generates a timestamped task id from the wall clock.
#
# If the first arg is purely numeric, it's treated as an issue number and
# resolved via swarm_worktree_dir() (honors SWARM_WORKTREE_GROUPING in
# <PWD>/.swarm/.env — flat: ../wt-issue-<N>, project: ../<project>-worktrees/
# wt-issue-<N>). Otherwise it's a path.
#
# After dropping the brief, prints a hint about whether the listener tmux
# window exists — so you don't sit waiting for a brief that nothing is
# polling.
#
# If the worktree gets reaped (kill-finished-workers.sh --with-worktree)
# before the worker drains its inbox — or even mid-task, since the reap's
# --pr-finalized/--merged-only modes bypass the "listener parked" check —
# the brief is NOT lost: kill-worktree.sh salvages any unprocessed
# inbox/processing/outbox files into <project>/.swarm/salvaged/iss-<N>/
# before removing the worktree (issue #317). Check there — and re-dispatch
# if the work is still relevant — if a queued follow-up seems to have
# vanished.
#
# issue #375: salvage preserves the brief, but not the PR the brief was
# meant to fix — nothing tells a human merging from GitHub that a queued
# fix (a review BLOCK, a privacy caveat, ...) hasn't reached the worker
# yet, so the PR can merge past it. If the target worktree's checked-out
# branch has an OPEN PR, this drops a `<!-- SWARM_PENDING_BRIEF: queued -->`
# marker comment on it. Best-effort (no gh, no network, or a lookup
# failure never blocks the requeue) and idempotent (skipped if the latest
# SWARM_PENDING_BRIEF comment already says "queued" — see
# notify_pr_pending_brief below). worker-listener.sh posts the matching
# `SWARM_PENDING_BRIEF: cleared` comment once the task that drains this
# brief finishes with a PR resolved in its status file.
#
# issue #458: that marker has nowhere to land when the branch has no OPEN
# PR yet — the civicstrata iss-487 incident, where a worker sat parked for
# ~5 hours at an interactive in-pane question with no PR open, a requeued
# brief produced zero externally-visible markers. When no OPEN PR exists,
# notify_pending_brief (below) falls back to posting the same anchor
# comment on the GitHub ISSUE (worktree name must match wt-issue-<N>)
# instead, so a human answering the pane question — or later reviewing
# whatever PR eventually opens, which links the issue — can see it.
# worker-listener.sh clears whichever one (PR or issue) actually got the
# marker once this worktree's queue drains.
#
# Exit codes (issue #766): 5 = an identical brief is already pending —
# duplicate refused, do NOT retry (REQUEUE_ALLOW_DUPLICATE=1 overrides).
# 7 = timed out waiting for the per-worktree dispatch lock (held by
# provision-worker.sh through its spawn check) — nothing queued; check the
# worktree's inbox/ and processing/, then requeue once. Same 5-vs-7 split as
# provision-worker.sh. The wait is PROVISION_DISPATCH_LOCK_TIMEOUT_SECS,
# default PROVISION_SPAWN_CHECK_SECS (120) + 60 so a slow spawn doesn't trip it.
set -euo pipefail

# Self-locate so the printed help text references the actual install path,
# not a hardcoded one. This checkout wins over an inherited LLM_SWARM_DIR
# (#1201); set LLM_SWARM_DIR_FORCE=1 to keep the inherited value.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_swarm-dir.sh
. "$SCRIPT_DIR/_swarm-dir.sh"; swarm_resolve_dir "$SCRIPT_DIR"   # #1201

# issue #594: set_window_flag/clear_window_flag — see scripts/_window-flags.sh.
# shellcheck source=_window-flags.sh
. "$SCRIPT_DIR/_window-flags.sh"

TARGET="${1:?usage: requeue.sh <wt-path|issue-N> <brief-file|->}"
SOURCE="${2:?usage: requeue.sh <wt-path|issue-N> <brief-file|->}"

# Resolve target → absolute worktree dir + (optional) issue hint for filename
ISSUE_HINT=""
if [[ "$TARGET" =~ ^[0-9]+$ ]]; then
    # shellcheck source=_load-env.sh
    . "$SCRIPT_DIR/_load-env.sh" "$PWD"
    WT="$(swarm_worktree_dir "$PWD" "$TARGET")"
    ISSUE_HINT="-$TARGET"
else
    WT="$TARGET"
fi
[ -d "$WT" ] || { echo "ERROR: worktree not found: $WT" >&2; exit 1; }
WT="$(cd "$WT" && pwd)"

# Which delivery path this brief is actually on, as one token. Consumed
# twice — by the PR comment below and by the terminal hint at the bottom
# of this script — so the tmux probing lives in exactly one place while
# the two surfaces stay free to word the verdict differently.
#
# issue #397: the token is the load-bearing half of the PR comment. "A
# brief is queued" is only half an answer; "and nothing is polling it"
# inverts the reader's next move from wait to act, and until now that
# distinction was computed and then printed only to a terminal nobody was
# looking at.
#
#   live-idle        listener window present, pane at a shell → ~2s pickup
#   live-busy:<cmd>  pane inside a live agent process (issue #313 parking)
#   no-listener      session alive, zero iss-* windows → nothing polls
#   no-session       no tmux session at all → nothing polls
listener_state() {
    local session="$1" win="$2"
    [ -n "$session" ] || { echo "no-session"; return; }
    tmux has-session -t "$session" 2>/dev/null || { echo "no-session"; return; }
    local n
    n=$(tmux list-windows -t "$session" -F '#W' 2>/dev/null | grep -c '^iss-' || true)
    [ "$n" -gt 0 ] || { echo "no-listener"; return; }
    # issue #313: "pickup within ~2s" only holds when the listener's own
    # bash loop is in control (headless, or an idle interactive shell —
    # both poll inbox/ directly). An interactive session that finished its
    # task but is still parked INSIDE the live agent process (never ran
    # /quit) is invisible to that loop until the session ends —
    # worker-listener.sh's dispatch_agent is blocked on it. So check this
    # window's actual pane state rather than assuming the fast path.
    local pane_cmd=""
    if [ -n "$win" ]; then
        pane_cmd="$(tmux list-panes -t "$session:$win" -F '#{pane_current_command}' 2>/dev/null | sed -n 1p)"
    fi
    # An empty pane_cmd means the window name didn't resolve (non-standard
    # worktree basename) — assume the fast path, matching the terminal
    # hint's long-standing behavior rather than inventing a fifth state.
    case "$pane_cmd" in
        ""|bash|zsh|sh|fish) echo "live-idle" ;;
        *)                   echo "live-busy:$pane_cmd" ;;
    esac
}

# One sentence answering the only question the reader actually has:
# is waiting going to work? Ends in a bolded verdict either way.
delivery_outlook() {
    local state="$1" session="$2" win="$3"
    case "$state" in
        live-idle)
            printf 'listener window `%s` is live and idle in tmux session `%s`, so the brief should be claimed within ~2s and the fix should land as a commit here shortly. **Waiting is the right move.**' \
                "${win:-iss-*}" "$session" ;;
        live-busy:*)
            printf 'window `%s` in tmux session `%s` is inside a live agent process (`%s`). If that session is parked at rest rather than working, the poll loop cannot see this brief until the session ends — a running `coordinator-watch.sh` releases an idle parked session within ~30s (issue #313). **Waiting is usually right, but confirm a new commit before merging.**' \
                "${win:-?}" "$session" "${state#live-busy:}" ;;
        sidelined)
            printf 'the worker for `%s` is **sidelined** (issue #622: window and container stopped to free its slot, worktree kept). A running `coordinator-watch.sh` re-spawns it for this brief within ~60s once a slot is free. **Waiting is the right move, but confirm a new commit before merging.**' \
                "${win:-?}" ;;
        no-listener)
            printf 'tmux session `%s` is alive but has **no `iss-*` listener window** — nothing is polling this brief, so it will not be delivered on its own. **Do not just wait**: start a listener, or treat the queued fix as not in flight and re-file it (step 3 below).' \
                "$session" ;;
        *)
            printf 'there is **no tmux session running for this project** — nothing is polling this brief, so it will not be delivered on its own. **Do not just wait**: start the swarm, or treat the queued fix as not in flight and re-file it (step 3 below).' ;;
    esac
}

# The head of the brief itself, so severity (a review BLOCK vs a nit) is
# judgeable from the PR page instead of requiring a shell on the swarm
# host — the single most useful input to "should I merge past this?".
#
# Fenced with six backticks, with any run of six-or-more in the content
# defanged, so a brief carrying its own code fences cannot break out of
# the block and reflow the rest of the comment. Emits nothing at all when
# suppressed or unreadable; the caller treats empty as "omit the section".
#
# issue #449: provision-worker.sh prepends prompts/refs.md's Reference
# Docs Index to every brief, so a literal head excerpt showed only that
# preamble and nothing task-specific — the sibling salvaged_excerpt in
# kill-worktree.sh was misread as salvage corruption for this reason.
# Excerpt from the brief's `## Task` heading when present; fall back to
# the head for briefs that don't have one (hand-authored requeues, legacy
# format).
brief_excerpt() {
    local file="$1"
    local max_lines="${SWARM_PR_BRIEF_LINES:-20}"
    [ "${SWARM_PR_BRIEF_EXCERPT:-1}" = "1" ] || return 0
    [ -r "$file" ] || return 0
    local total start remaining
    total="$(wc -l < "$file" 2>/dev/null || echo 0)"
    start="$(grep -n '^## Task$' "$file" 2>/dev/null | sed -n 1p | cut -d: -f1)"
    start="${start:-1}"
    tail -n "+$start" "$file" 2>/dev/null \
        | awk -v n="$max_lines" 'NR <= n' \
        | cut -c1-200 \
        | sed -e 's/`\{6,\}/[fence]/g'
    remaining=$((total - start + 1 - max_lines))
    if [ "$remaining" -gt 0 ]; then
        printf '\n… truncated (%s more lines)\n' "$remaining"
    fi
}

# issue #375: best-effort PR marker so a human merging from GitHub can see
# a follow-up brief is queued for this PR's worker. Mirrors the
# last-comment-wins idiom migration-collision-check.sh uses for
# SWARM_MIGRATION_GATE: state lives in which marker state was posted most
# recently, no comment editing required. Silent no-op on any failure (no
# gh, no remote, branch has no PR, PR not OPEN, or already flagged) — this
# is a signal, never a gate.
#
# Takes pr_num from the caller (notify_pending_brief below), which already
# did the branch→PR lookup to decide between this and the issue-fallback
# path (issue #458) — doing that lookup twice would double the gh calls for
# no benefit.
notify_pr_pending_brief() {
    local wt="$1" pr_num="$2" task_id="$3" state="$4" session="$5" win="$6" brief_file="$7"

    # Anchored to the HTML-comment marker line itself (start of line,
    # `-->` close required) — the comment's own body text explains the
    # OTHER marker state in prose ("...wait for a SWARM_PENDING_BRIEF:
    # cleared follow-up comment...") which a bare substring match would
    # also catch, corrupting "last state" detection.
    local last
    last="$(gh pr view "$pr_num" --json comments \
        -q '[.comments[] | select(.body | test("SWARM_PENDING_BRIEF:"))] | last | .body // empty' 2>/dev/null \
        | grep -oE '^<!-- SWARM_PENDING_BRIEF: (queued|cleared) -->$' \
        | sed -E 's/^<!-- SWARM_PENDING_BRIEF: (queued|cleared) -->$/\1/' || true)"
    [ "$last" = "queued" ] && return 0

    local ts
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    # Assembled line by line rather than as one printf: every static line
    # is single-quoted, so the many `backtick` code spans below stay
    # literal without an escaping thicket. Dynamic lines go through
    # printf with a single-quoted format for the same reason.
    local -a body=()
    body+=('<!-- SWARM_PENDING_BRIEF: queued -->')
    body+=("$(printf ':warning: **Swarm: a follow-up brief is queued for the worker on this PR** (task `%s`, queued %s UTC).' \
        "$task_id" "$ts")")
    body+=('')
    body+=('Merging now may ship without that queued fix.')
    body+=('')
    body+=("$(printf '**Delivery outlook at queue time:** %s' \
        "$(delivery_outlook "$state" "$session" "$win")")")

    local excerpt
    excerpt="$(brief_excerpt "$brief_file")"
    if [ -n "$excerpt" ]; then
        body+=('')
        body+=('<details><summary><b>What was queued</b> (head of the brief — judge severity without leaving this page)</summary>')
        body+=('')
        body+=('``````text')
        body+=("$excerpt")
        body+=('``````')
        body+=('</details>')
    fi

    body+=('')
    body+=('**Next steps — pick one:**')
    body+=('')
    body+=('1. **Wait** — only if the outlook above says a listener is live. A `SWARM_PENDING_BRIEF: cleared` comment is posted here once the worker finishes a task with this PR resolved. Until then this warning stands.')
    body+=("$(printf '2. **Check whether it is still pending** — on the swarm host:\n   ```bash\n   ls -1 %s/.swarm/tasks/{inbox,processing}\n   ```\n   A file in `inbox/` means not yet claimed; in `processing/` means the worker is on it; both empty means it was delivered and this note is stale.' \
        "$wt")")
    body+=("$(printf '3. **Merge anyway.** Nothing re-dispatches the brief for you. If the worktree is later reaped the brief is salvaged and a `SWARM_BRIEF_ORPHANED` comment appears here — but that is a record, not a fix. File a follow-up issue first (`gh issue create`) quoting the excerpt above, so the queued work survives the merge.')")
    body+=("$(printf '4. **Cancel it** if the brief is obsolete:\n   ```bash\n   rm %s/.swarm/tasks/inbox/%s.md\n   ```\n   No effect once the worker has claimed it into `processing/`.' \
        "$wt" "$task_id")")
    body+=('')
    body+=('<sub>scripts/requeue.sh — issue #375 (reap-race signal), #397 (next steps).</sub>')

    local comment
    comment="$(printf '%s\n' "${body[@]}")"
    gh pr comment "$pr_num" --body "$comment" >/dev/null 2>&1 || true
}

# issue #458: fallback for when the target branch has no OPEN PR yet —
# requeue.sh's #375 marker has nowhere to land, so a brief queued while a
# worker is parked mid-task at an interactive question (no PR opened, maybe
# for hours) produces zero externally-visible markers. Posts the same
# anchor comment on the GitHub ISSUE instead: a human answering the
# worker's pane question, or later reviewing whatever PR eventually opens
# (it links the issue), can see a follow-up was queued. Same idempotency
# and best-effort contract as notify_pr_pending_brief, just against
# `gh issue` instead of `gh pr`.
notify_issue_pending_brief() {
    local wt="$1" issue_num="$2" task_id="$3" state="$4" session="$5" win="$6" brief_file="$7"

    local last
    last="$(gh issue view "$issue_num" --json comments \
        -q '[.comments[] | select(.body | test("SWARM_PENDING_BRIEF:"))] | last | .body // empty' 2>/dev/null \
        | grep -oE '^<!-- SWARM_PENDING_BRIEF: (queued|cleared) -->$' \
        | sed -E 's/^<!-- SWARM_PENDING_BRIEF: (queued|cleared) -->$/\1/' || true)"
    [ "$last" = "queued" ] && return 0

    local ts
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    local -a body=()
    body+=('<!-- SWARM_PENDING_BRIEF: queued -->')
    body+=("$(printf ':warning: **Swarm: a follow-up brief is queued for this issue'"'"'s worker** (task `%s`, queued %s UTC) — no open PR exists yet, so this notice is on the issue instead of a PR.' \
        "$task_id" "$ts")")
    body+=('')
    body+=('If you answer an in-pane question from the worker, or a PR later opens and you review or merge it, read this first: that work may not yet reflect the queued brief below.')
    body+=('')
    body+=("$(printf '**Delivery outlook at queue time:** %s' \
        "$(delivery_outlook "$state" "$session" "$win")")")

    local excerpt
    excerpt="$(brief_excerpt "$brief_file")"
    if [ -n "$excerpt" ]; then
        body+=('')
        body+=('<details><summary><b>What was queued</b> (head of the brief — judge severity without leaving this page)</summary>')
        body+=('')
        body+=('``````text')
        body+=("$excerpt")
        body+=('``````')
        body+=('</details>')
    fi

    body+=('')
    body+=('**Next steps — pick one:**')
    body+=('')
    body+=('1. **Wait** — only if the outlook above says a listener is live. A `SWARM_PENDING_BRIEF: cleared` comment is posted here once the worker finishes a task with its inbox drained. Until then this warning stands.')
    body+=("$(printf '2. **Check whether it is still pending** — on the swarm host:\n   ```bash\n   ls -1 %s/.swarm/tasks/{inbox,processing}\n   ```\n   A file in `inbox/` means not yet claimed; in `processing/` means the worker is on it; both empty means it was delivered and this note is stale.' \
        "$wt")")
    body+=("$(printf '3. **Cancel it** if the brief is obsolete:\n   ```bash\n   rm %s/.swarm/tasks/inbox/%s.md\n   ```\n   No effect once the worker has claimed it into `processing/`.' \
        "$wt" "$task_id")")
    body+=('')
    body+=('<sub>scripts/requeue.sh — issue #458 (pre-PR marker gap).</sub>')

    local comment
    comment="$(printf '%s\n' "${body[@]}")"
    gh issue comment "$issue_num" --body "$comment" >/dev/null 2>&1 || true
}

# notify_pending_brief <wt> <task_id> <state> <session> <win> <brief_file>
#
# Dispatcher: looks up whether the target branch has an OPEN PR and routes
# to notify_pr_pending_brief (issue #375) when it does, or to the issue
# #458 fallback (notify_issue_pending_brief) when it doesn't — no PR at
# all, PR not yet opened, or PR closed/merged. Single lookup shared by both
# paths. Silent no-op on any failure (no gh, no remote, detached HEAD) —
# this is a signal, never a gate.
notify_pending_brief() {
    local wt="$1" task_id="$2" state="$3" session="$4" win="$5" brief_file="$6"
    command -v gh >/dev/null 2>&1 || return 0
    local branch
    branch="$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null)" || return 0
    [ -n "$branch" ] || return 0

    local json pr_num pr_state
    json="$(gh pr view "$branch" --json number,state -q '"\(.number)\t\(.state)"' 2>/dev/null)" || true
    if [ -n "${json:-}" ]; then
        IFS=$'\t' read -r pr_num pr_state <<< "$json"
    fi

    if [ -n "${pr_num:-}" ] && [ "$pr_state" = "OPEN" ]; then
        notify_pr_pending_brief "$wt" "$pr_num" "$task_id" "$state" "$session" "$win" "$brief_file"
        return
    fi

    local issue_num
    issue_num="$(basename "$wt" | sed -nE 's/^wt-issue-([0-9]+)$/\1/p')"
    [ -n "$issue_num" ] || return 0
    notify_issue_pending_brief "$wt" "$issue_num" "$task_id" "$state" "$session" "$win" "$brief_file"
}

INBOX="$WT/.swarm/tasks/inbox"
mkdir -p "$INBOX"

TASK_ID="$(date +%Y%m%d-%H%M%S)${ISSUE_HINT}"
TMP="$(mktemp -p "$INBOX" .tmp.XXXXXX.md)"

# Read brief
if [ "$SOURCE" = "-" ]; then
    cat > "$TMP"
else
    [ -f "$SOURCE" ] || { echo "ERROR: brief file not found: $SOURCE" >&2; rm -f "$TMP"; exit 1; }
    cat "$SOURCE" > "$TMP"
fi

# issue #766 (ADR 0006 §3): refuse a duplicate. If a brief with byte-identical
# content is already queued (inbox/) or claimed (processing/) for this
# worktree, a second requeue would run the same instruction twice (the work
# run and the conversation session both answering one question). The check
# and the claim below run under the same per-worktree flock provision-worker.sh
# uses. REQUEUE_ALLOW_DUPLICATE=1 overrides.
if command -v flock >/dev/null 2>&1 && { exec {DISPATCH_LOCK_FD}>"$(dirname "$WT")/.dispatch-$(basename "$WT").lock"; } 2>/dev/null; then
    # provision-worker.sh holds this lock through its spawn health check
    # (PROVISION_SPAWN_CHECK_SECS, default 120), so wait longer than that by
    # default: a requeue during a slow spawn should queue, not time out.
    flock -w "${PROVISION_DISPATCH_LOCK_TIMEOUT_SECS:-$(( ${PROVISION_SPAWN_CHECK_SECS:-120} + 60 ))}" "$DISPATCH_LOCK_FD" \
        || { echo "ERROR: requeue.sh exit 7 (dispatch lock timeout, not exit 5): another dispatch to $WT holds the dispatch lock — nothing queued. Check that worktree's inbox/ and processing/ for the brief, then requeue once." >&2; rm -f "$TMP"; exit 7; }
fi
if [ "${REQUEUE_ALLOW_DUPLICATE:-0}" != "1" ]; then
    for existing in "$INBOX"/*.md "$WT/.swarm/tasks/processing"/*.md; do
        [ -f "$existing" ] || continue
        if cmp -s "$TMP" "$existing"; then
            echo "ERROR: an identical brief is already pending: $existing — nothing queued (duplicate dispatch refused)." >&2
            echo "       Set REQUEUE_ALLOW_DUPLICATE=1 to queue it again anyway." >&2
            rm -f "$TMP"
            exit 5
        fi
    done
fi

# Atomic claim into the inbox
mv "$TMP" "$INBOX/$TASK_ID.md"
if [ -n "${DISPATCH_LOCK_FD:-}" ]; then exec {DISPATCH_LOCK_FD}>&-; fi
echo "✓ requeued: $INBOX/$TASK_ID.md"

# Resolve the main repo via git so the session-name guess is robust to
# unusual layouts (worktrees not parented under the project dir).
MAIN_REPO=""
if GIT_COMMON_DIR=$(git -C "$WT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
    MAIN_REPO="$(dirname "$GIT_COMMON_DIR")"
fi
SESSION_NAME=""
[ -n "$MAIN_REPO" ] && SESSION_NAME="llm-$(basename "$MAIN_REPO")"

# Window name for THIS worktree, when it follows the wt-issue-<N> convention
# (used below to check the specific pane's state, not just whether some
# iss-* window exists).
WT_BASENAME="$(basename "$WT")"
WIN=""
case "$WT_BASENAME" in
    wt-issue-[0-9]*) WIN="iss-${WT_BASENAME#wt-issue-}" ;;
esac

# issue #594: a brief just got requeued into this window — any 📬 (finished,
# no PR) or 👀 (PR ready) flag left over from the PREVIOUS task is stale.
if [ -n "$WIN" ] && [ -n "$SESSION_NAME" ]; then
    clear_window_flag "$WIN" "📬" "new_brief_requeued task_id=$TASK_ID"
    clear_window_flag "$WIN" "👀" "new_brief_requeued task_id=$TASK_ID"
    clear_window_flag "$WIN" "✅" "new_brief_requeued task_id=$TASK_ID"
    clear_window_flag "$WIN" "❌" "new_brief_requeued task_id=$TASK_ID"
fi

# Probed once, rendered twice: as prose in the PR comment (issue #397) and
# as the terminal hint below. The session/window resolution above used to
# sit AFTER the notify call — it moved up so the comment can carry the
# same verdict instead of leaving it in a terminal nobody reads.
LISTENER_STATE="$(listener_state "$SESSION_NAME" "$WIN")"
# issue #622: a sidelined worker has no window by design; the watcher's
# sideline_wake_pass re-spawns it for this brief.
if [ -e "$WT/.swarm/sidelined" ] && [[ "$LISTENER_STATE" != live-* ]]; then
    LISTENER_STATE="sidelined"
fi

notify_pending_brief "$WT" "$TASK_ID" "$LISTENER_STATE" \
    "$SESSION_NAME" "$WIN" "$INBOX/$TASK_ID.md"

# Listener-state hint
case "$LISTENER_STATE" in
    sidelined)
        echo "  (worker is sidelined — coordinator-watch.sh wakes it for this brief within"
        echo "   WATCH_SIDELINE_SWEEP_SECS, default 60s, once a slot is free; by hand:"
        echo "   $LLM_SWARM_DIR/scripts/provision-worker.sh --wake ${WIN#iss-})"
        ;;
    live-idle)
        LISTENERS=$(tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null | grep -c '^iss-' || true)
        echo "  (tmux session '$SESSION_NAME' has $LISTENERS listener window(s); pickup expected within ~2s"
        echo "   once that pane is idle — headless workers or an idle interactive shell pick up immediately,"
        echo "   even an untouched one (issue #589); an interactive shell mid-command finishes that"
        echo "   command first, see issue #43)"
        ;;
    live-busy:*)
        echo "  NOTE: window '$WIN' is running a live agent process (${LISTENER_STATE#live-busy:}) — if it's an interactive"
        echo "        session parked at rest (task finished, but /quit was never run), worker-listener.sh's"
        echo "        own poll loop cannot see this brief until that session ends (issue #313)."
        # issue #1025: don't leave delivery to the watcher's pane-text gates
        # (they failed twice in fand-app on 2026-11-19). A finished worker with
        # a clean, pushed worktree is restarted right here; anything else is
        # refused by release-parked-worker.sh and left to the watcher.
        if [ "${RELEASE_PARKED_WORKER:-0}" = "1" ] && [ -n "$WIN" ] \
            && "$SCRIPT_DIR/release-parked-worker.sh" "$WT"; then
            :
        else
            echo "        A running coordinator-watch.sh sweep (WORKER_AUTO_DELIVER=1, the default) also ends an"
            echo "        idle parked session within one scan interval (WORKER_COMPACT_SCAN_SECS, default 30s)."
            echo "        To release a FINISHED worker yourself (ends its session, so only if nobody is talking to it; no tmux attach needed):"
            echo "          $LLM_SWARM_DIR/scripts/release-parked-worker.sh $WT"
        fi
        ;;
    no-listener)
        echo "  WARN: session '$SESSION_NAME' is alive but has no iss-* listener window."
        echo "        Spawn one with:"
        echo "          tmux new-window -d -t $SESSION_NAME -n iss-XXX \\"
        echo "              \"$LLM_SWARM_DIR/sandbox.sh $WT listener\""
        ;;
    *)
        # shellcheck disable=SC2016  # single quotes are literal in the printed output
        echo "  WARN: no tmux session${SESSION_NAME:+ '$SESSION_NAME'} running."
        echo "        Brief is queued but nothing is polling. Start a listener with:"
        echo "          $LLM_SWARM_DIR/sandbox.sh $WT listener"
        ;;
esac
