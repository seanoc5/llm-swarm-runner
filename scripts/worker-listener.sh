#!/usr/bin/env bash
#
# worker-listener.sh — Asynchronous queue watcher for worker agents.
#
# Runs inside a worktree sandbox. Watches the per-worktree task queue at
# `.swarm/tasks/inbox/`, claims one task at a time via atomic mv to
# `processing/`, dispatches to the configured LLM agent, then writes a
# structured outcome JSON to `done/`. Polls every 2 seconds.
#
# Queue protocol (v2 — recommended):
#   <wt>/.swarm/tasks/inbox/<id>.md       coordinator writes here (atomic
#                                         via mktemp+mv); listener reads
#   <wt>/.swarm/tasks/processing/<id>.md  listener mv on pickup (atomic claim)
#   <wt>/.swarm/tasks/done/<id>.md        mv'd here when finished (audit trail)
#                                         — by scripts/task-done.sh (issue
#                                         #451, the worker's own mandatory
#                                         last step) if the worker got there,
#                                         else by this listener's fallback
#                                         below once the agent process exits
#   <wt>/.swarm/tasks/done/<id>.{ok,err}.json
#                                         structured outcome (started/
#                                         finished/duration/exit_code/agent/
#                                         model + check_cmd/check_exit/
#                                         check_output_tail). task-done.sh
#                                         may write a PROVISIONAL record
#                                         first (unblocks the coordinator's
#                                         wake for an interactive dispatch
#                                         that may not exit for a long
#                                         time) — but write_outcome() below
#                                         always still runs afterward and is
#                                         the sole authority: it applies the
#                                         executed-check gate and the #287
#                                         minimum-interaction floor, and
#                                         reconciles/replaces the
#                                         provisional record if the real
#                                         outcome differs, so exactly ONE
#                                         file survives per task_id.
#   <wt>/.swarm/tasks/done/<id>.check.log full acceptance-check output (audit)
#   <wt>/.swarm/tasks/status/<id>.json    worker-written state declaration
#                                         (not this script — see worker.md)
#   <wt>/.swarm/tasks/outbox/<ts>-<slug>.md
#                                         worker-written message to the
#                                         coordinator (not this script —
#                                         coordinator-watch.sh wakes on it,
#                                         issue #129)
#   <wt>/.swarm/tasks/claims/<id>.claim   this listener's own marker for a
#                                         self-heal claim of a queued v2
#                                         brief (issue #506) — forwarded
#                                         into the coordinator's events.log
#                                         as worker.listener.selfheal and
#                                         deleted; see record_selfheal_claim()
#
# Coordinator polls done/*.json to know what happened (no need to scrape pane).
#
# Executed acceptance checks (v2 tasks only):
#   After the agent exits, the listener runs a per-issue acceptance check and
#   stamps the result into the outcome JSON. `outcome: ok` requires exit 0,
#   no failed check, and no explicit blocked status. It can still be unchecked:
#   use `verification` (passed/failed/not-run), not `ok`, as check evidence.
#   Concept adopted from Nate B. Jones's ringer (see docs/ringer-adoptions.md
#   for attribution and pointers); implementation here is original.
#   Check command resolution order:
#     1. brief marker:  a `<!-- SWARM_CHECK: <cmd> -->` line in the task brief
#     2. worktree file: .swarm/check.sh (standing per-issue check)
#     3. env default:   WORKER_CHECK_CMD (listener-wide, e.g. project test suite)
#   No match → check skipped, check_* fields null (behavior identical to
#   pre-check versions). Kill switch: WORKER_CHECK=0. Timeout:
#   WORKER_CHECK_TIMEOUT seconds (default 600; timeout exit 124 = fail).
#   On check failure the agent is re-dispatched ONCE with the failure output
#   injected into the prompt, then the check re-runs (retry-once; disable
#   with WORKER_CHECK_RETRY=0). The first attempt's check output is kept at
#   done/<id>.check.attempt1.log and the outcome JSON records retried: true.
#
#   issue #579: before running $CHECK_CMD, the listener first looks for a
#   check-on-done result (coordinator-watch.sh's execute_check, run from the
#   watcher the moment this same task's status file went ready-for-review)
#   already recorded for this exact task_id against this exact commit, at
#   .swarm/tasks/status/<task_id>.check.json (worktree-local — both sides
#   write/read it without crossing the worker's sandbox boundary; the
#   watcher never gets a path into the main checkout's own .swarm/checks/
#   mirrored back to the listener, so reuse is keyed off this worktree-local
#   file, not that one). A `pass`/`fail` recorded against the current HEAD is
#   reused outright (no second $CHECK_CMD run in this worktree); `checking`
#   (still in flight) is waited out, bounded by WORKER_CHECK_TIMEOUT, then
#   reused; `skipped`, a HEAD mismatch (new commits landed since), or no
#   file at all falls through to running the check exactly as before. A
#   reused `fail` still drives retry-once like a fresh one. See
#   try_reuse_check_on_done() below. When there is nothing to reuse, the
#   check still doesn't run unconditionally: run_check_claimed() first
#   mkdir's the same <task_id>.check-claim directory maybe_run_check() uses,
#   so a watcher poll landing moments later sees the claim and backs off
#   instead of starting its own concurrent run — closing the half of this
#   race try_reuse_check_on_done() alone can't (the listener getting there
#   first). Losing that claim (the watcher already got there first) falls
#   back into try_reuse_check_on_done()'s own wait-and-reuse loop.
#
# Minimum-interaction floor (issue #287, claude agent only):
#   An agent exit code of 0 is not proof the agent ever ran the task — an
#   interactive startup dialog (corrupt config, trust prompt, login screen;
#   see #286) can idle, get dismissed, and exit 0 having done nothing. When
#   a task would otherwise be recorded "ok" with NO executed check, NO new
#   commits ahead of the default branch, and NO worker-authored status file
#   (worker.md requires one for every terminal state, so its absence means
#   the worker never got that far), the listener falls back to checking
#   whether the claude CLI's own session transcript under
#   ~/.claude/projects/<worktree-slug>/*.jsonl actually grew during this
#   dispatch. No transcript activity (or only a sliver of it — smaller than
#   a real task turn) downgrades the outcome to "err" with a
#   `reason: "agent-startup-failure: ..."` field. A passed check or a
#   worker-written status file is independent proof of real work and is
#   never second-guessed. Kill switch: WORKER_NOOP_DETECT=0. Threshold:
#   WORKER_MIN_TRANSCRIPT_BYTES (default 200).
#
# Legacy single-file protocol (v1) — still supported for backward compat:
#   <wt>/.agent-task.md       drop a task brief here
#   <wt>/.agent-task-last.md  listener archives to here on pickup
#   (no structured outcome)
#
# Listener checks v2 queue first, falls back to v1 file. Both can be used.
#
# Mode (controlled by WORKER_HEADLESS env var):
#   default            — interactive. Agent runs the seeded prompt, then stays
#                        alive in REPL so an attached user can answer questions
#                        the agent asks. Exit with /quit (claude) or Ctrl-D.
#                        First run per worktree: claude prompts "Trust this
#                        folder? Y/n" — answer Y to proceed.
#                        Once the agent exits and no other task is queued,
#                        the pane drops to a normal interactive `bash -i`
#                        prompt (issue #43) instead of blocking silently.
#                        A background subshell keeps polling inbox/; when a
#                        new brief lands it's picked up the next time the
#                        shell returns to an idle prompt (never mid-command),
#                        and the agent is relaunched automatically. See
#                        run_idle_shell() below for the mechanism.
#   WORKER_HEADLESS=1  — agent runs with -p (claude) / -p (gemini) /
#                        codex exec, prints, and exits. Skips the trust
#                        dialog. Used by e2e tests and any automation where
#                        no human is attached. Idle time uses the original
#                        silent `sleep 2` poll — no interactive shell is
#                        spawned (there's no operator to hand it to, and
#                        `bash -i` needs a real tty).

# issue #529: without job control, a foreground command this script runs
# (claude/gemini/codex, or their `bash -c`/pipeline stages) shares THIS
# process's own process group — a plain fork/exec never calls setpgid.
# An agent that resolves its own pgid and runs `kill -TERM -<pgid>` meaning
# to stop only the command tree it started (observed: a Codex worker
# killing a Gradle test run it had launched) therefore also kills this
# listener and everything else sharing that group, with no outcome ever
# written and the brief stranded in processing/ (the 2026-10-01
# corpusminder incident this issue documents). `set -m` turns on job
# control in this script too (it defaults off for non-interactive bash):
# every foreground command dispatch_agent() below runs then gets ITS OWN
# new process group (verified: the dispatched process's own pgid differs
# from this script's), so a `kill -<pgid>` from inside it can only reach
# its own descendants. When a controlling terminal is attached (the normal
# interactive tmux-pane case) bash also gives that new group the terminal
# in the usual job-control way and restores this script's own group
# afterward, so interactive TTY behavior (claude reopening /dev/tty for its
# REPL, Ctrl-C reaching the running agent) is unaffected — same session,
# only the process group differs. No tty (headless dispatch, tests) still
# gets the new pgid; it just skips the terminal handoff, same as any
# foreground command run from a non-interactive shell with monitor mode on.
# Not a `setsid`: that would start a new SESSION with no controlling
# terminal at all, breaking /dev/tty reopen in interactive mode — and the
# command still runs and is waited on in the foreground exactly as before,
# so this isn't the background/detached pattern worker.md prohibits.
set -m

# issue #451 self-review finding: scripts/task-done.sh resolves its queue
# root via `git rev-parse --show-toplevel`, which is cwd-dependent — a
# worker that `cd`s into a scratch clone mid-task and calls task-done.sh
# from there without cd'ing back would silently write its completion
# record into the WRONG repo (no error, no wake, indistinguishable from
# having simply forgotten the call). This process's own cwd IS always the
# correct worktree root (worker-listener.sh never cd's away from it once
# started) and is inherited by every dispatched agent subprocess
# regardless of what THAT process later does with its own cwd — export it
# once, here, so task-done.sh can prefer it over `git rev-parse` when set.
export SWARM_WORKTREE_DIR="$PWD"

AGENT="${1:-claude}"
# bash = test backend: runs each brief as a shell script (tests/test-shape-*).
case "$AGENT" in
    claude|gemini|codex|agy|bash) ;;
    *) echo "ERROR: unsupported WORKER_CMD: $AGENT" >&2; exit 1 ;;
esac
MODEL="${WORKER_MODEL:-}"
HEADLESS="${WORKER_HEADLESS:-0}"
CHECK_ENABLED="${WORKER_CHECK:-1}"
CHECK_TIMEOUT="${WORKER_CHECK_TIMEOUT:-600}"
CHECK_RETRY="${WORKER_CHECK_RETRY:-1}"
# issue #1161: longest the listener keeps waiting for a watcher check that is
# still queued for a host-wide check slot (that time is not part of CHECK_TIMEOUT).
CHECK_QUEUE_MAX_SECS="${WORKER_CHECK_QUEUE_MAX_SECS:-3600}"
CHECK_QUEUE_EXPIRED=0
# issue #494: seconds between "check still running" lines while a check runs
# (0 disables them).
CHECK_HEARTBEAT="${WORKER_CHECK_HEARTBEAT:-30}"
NOOP_DETECT_ENABLED="${WORKER_NOOP_DETECT:-1}"
MIN_TRANSCRIPT_BYTES="${WORKER_MIN_TRANSCRIPT_BYTES:-200}"

# Queue v2 directories (per-worktree)
QUEUE_ROOT=".swarm/tasks"
INBOX="$QUEUE_ROOT/inbox"
PROCESSING="$QUEUE_ROOT/processing"
DONE="$QUEUE_ROOT/done"
STATUS="$QUEUE_ROOT/status"
# issue #506: see record_selfheal_claim() below.
CLAIMS="$QUEUE_ROOT/claims"
mkdir -p "$INBOX" "$PROCESSING" "$DONE" "$STATUS" "$CLAIMS"

# Sentinel used by run_idle_shell()'s background poller to signal the
# interactive shell that a brief has arrived. Not inside INBOX itself so it
# can never be mistaken for a queued task.
IDLE_SENTINEL="$QUEUE_ROOT/.brief-pending"

# Written by the idle shell's rcfile ($$ of the `bash -i` itself) so
# poll_for_brief can find its PID without ever backgrounding it — see the
# PID-sourcing comment on run_idle_shell's `bash --rcfile` call.
IDLE_SHELL_PIDFILE="$QUEUE_ROOT/.idle-shell-pid"

# issue #536: marker that this pane's bare shell is run_idle_shell's
# deliberate park (listener alive, waiting for a brief), not a crashed CLI.
# coordinator-watch.sh's swarm/worker status reads it to tell "idle" from
# "worker exited"; it exists exactly while the idle shell runs.
IDLE_PARKED_MARKER="$QUEUE_ROOT/.idle-parked"

# Sentinel touched by the idle shell's `close-worker` command to tell the
# listener the operator wants this listener ended and the window closed.
# Needed because a plain `exit` from the idle shell deliberately respawns it
# (the slot must survive stray exits / Ctrl-D — see run_idle_shell), which
# left no in-pane way to close a worker at all: the watcher's autoclose
# never touches no-PR workers (their worktrees may hold unpushed or
# untracked work), so a worker that finishes without opening a PR would
# otherwise sit parked forever unless reaped host-side. Swept at startup so
# a leftover sentinel from a killed container can't instantly close a fresh
# listener.
CLOSE_SENTINEL="$QUEUE_ROOT/.close-requested"
rm -f "$CLOSE_SENTINEL"

# Double-Ctrl-D close: a respawned idle shell (IDLE_RESPAWNS >= 2, i.e. not
# the first shell of this parked stretch) that exits again within this many
# seconds is read as the operator hammering "get me out" — the pre-#43
# muscle memory. Guarded by an inbox-empty check so a brief-arrival relaunch
# (which also exits the shell quickly) can never be mistaken for it.
# IDLE_RESPAWNS resets on every task dispatch, so the first shell after a
# task completes never quick-closes on a single Ctrl-D.
IDLE_QUICK_EXIT_SECS="${WORKER_IDLE_QUICK_EXIT_SECS:-3}"
IDLE_RESPAWNS=0
# PR the last task handed back for review; the idle-shell banner names it
# (with a clickable URL) as what this parked worker is waiting on.
HANDBACK_PR=""

# Per-worktree label used in user-visible messages so it's obvious which
# worktree's inbox this listener is bound to (and that it does NOT serve
# briefs for other issues — those need their own provision-worker.sh /
# worktree). E.g. "wt-issue-215".
WT_LABEL="$(basename "$PWD")"

# Legacy v1 file
LEGACY_TASK_FILE=".agent-task.md"

# Build per-agent model flag from WORKER_MODEL. When unset, claude workers
# default to the CLI alias `sonnet`, the newest Sonnet (claude-sonnet-5-5 as of
# 2026-10-31; it moves with the next Sonnet). Sonnet keeps quota burn down with
# MAX_WORKERS running in parallel; escalate a hard issue with
# WORKER_MODEL=default (the account default, Opus today). gemini/codex workers
# keep their CLI's own default. claude uses --model, gemini/codex use -m.
if [ -z "$MODEL" ] && [ "$AGENT" = "claude" ]; then
    MODEL="sonnet"
fi
MODEL_OPTS=()
if [ -n "$MODEL" ]; then
    case "$AGENT" in
        claude) MODEL_OPTS=(--model "$MODEL") ;;
        gemini|codex) MODEL_OPTS=(-m "$MODEL") ;;
        agy) MODEL_OPTS=(--model "$MODEL") ;;
    esac
fi

# Project MCP servers (issue #1116). A committed <project>/.mcp.json server
# sits at "Pending approval" until someone answers an interactive prompt, and
# nobody answers one in a worker container. --settings applies for this
# session only (the host's ~/.claude/settings.json, mounted into the
# container, is not touched). Workers already run with
# --dangerously-skip-permissions, so this adds no new trust.
WORKER_MCP_SETTINGS='{"enableAllProjectMcpServers":true}'
MCP_OPTS=()
[ "$AGENT" = "claude" ] && MCP_OPTS=(--settings "$WORKER_MCP_SETTINGS")

echo "--- Worker Listener Active ---"
echo "Worktree: $WT_LABEL  (this listener serves ONLY $WT_LABEL's inbox)"
echo "Agent:    $AGENT${MODEL:+ (model: $MODEL)}"
echo "Prompt:   ${WORKER_PROMPT_FILE:-worker.md}"
echo "Mode:     $([ "$HEADLESS" = "1" ] && echo headless || echo interactive)"
echo "Queue:    $INBOX/  →  $PROCESSING/  →  $DONE/"
echo "Legacy:   $LEGACY_TASK_FILE (v1, still supported)"
[ "$HEADLESS" = "1" ] || cat <<'NOTE'

  Interactive mode: agent will run the seeded prompt and then drop to
  its REPL. Attach with `tmux a -t <session>` and switch to this window
  to interact. On first run claude will ask "Trust this folder?" — say Y.
  When done, /quit (claude) or Ctrl-D (gemini) to release the listener
  for the next task. Set WORKER_HEADLESS=1 to disable.

  Between tasks, once the queue is empty, this pane drops to a normal
  bash prompt in this worktree — poke around freely (git status, logs,
  etc). Polling continues in the background; a new brief relaunches the
  agent automatically once you're back at an idle prompt.

NOTE
echo "------------------------------"

# reap_stale_processing_entries (issue #559)
#
# A processing/<id>.md whose outcome ALREADY exists in done/<id>.{ok,err}.json
# means some earlier mv of the brief itself into done/ silently failed (both
# task-done.sh's own move and this script's own fallback mv right before
# write_outcome tolerate a missing source with `|| true`, so a genuinely
# failed destination write — e.g. a transient done/ permission or disk
# issue — leaves the stale .md behind with no error surfaced anywhere).
# Nothing else ever revisits processing/ once its outcome is recorded, so
# a stale entry here sits forever: worker_current_task_terminal() in
# coordinator-watch.sh treats a non-empty processing/ as "task still in
# flight" (by design — see its own header comment), permanently wedging
# WORKER_AUTO_DELIVER/WORKER_AUTO_COMPACT for this window even though the
# task genuinely finished. Checked once per main-loop iteration (every
# claim_next_task poll) rather than only right after write_outcome, so an
# entry stranded by an OLDER, already-restarted listener process also
# self-heals rather than needing a human to notice and move it by hand.
#
# The mv itself can keep failing (the same persistent done/ permission or
# disk problem that stranded the entry in the first place) — REAP_WARNED
# below keyed by task_id makes that failure path log once, with the actual
# error, instead of flooding stderr with the same line every poll tick
# forever.
declare -A REAP_WARNED=()
reap_stale_processing_entries() {
    local f task_id mv_err
    for f in "$PROCESSING"/*.md; do
        [ -e "$f" ] || continue
        task_id="$(basename "$f" .md)"
        if [ -e "$DONE/${task_id}.ok.json" ] || [ -e "$DONE/${task_id}.err.json" ]; then
            if mv_err="$(mv "$f" "$DONE/${task_id}.md" 2>&1)"; then
                echo "[$(date +%T)] WARNING: processing/$(basename "$f") had an outcome already recorded in done/ (task_id=$task_id) but was never moved out of processing/ — moved it to done/${task_id}.md." >&2
                unset "REAP_WARNED[$task_id]"
            elif [ -z "${REAP_WARNED[$task_id]:-}" ]; then
                REAP_WARNED[$task_id]=1
                echo "[$(date +%T)] WARNING: processing/$(basename "$f") has an outcome already recorded in done/ (task_id=$task_id) but moving it out of processing/ failed and will keep being retried silently: $mv_err" >&2
            fi
        fi
    done
}

# Returns the path of the next task to process, or empty if none.
# Sets globals: TASK_PATH (where the brief now lives, after claim),
#               TASK_ID (identifier for this run),
#               IS_LEGACY (1 if v1, 0 if v2).
claim_next_task() {
    TASK_PATH=""
    TASK_ID=""
    IS_LEGACY=0

    # v2 queue: oldest non-tmp file in inbox
    local next_inbox
    next_inbox=$(find "$INBOX" -maxdepth 1 -type f -not -name '.tmp.*' 2>/dev/null \
                  | sort | sed -n 1p)
    if [ -n "$next_inbox" ]; then
        TASK_ID=$(basename "$next_inbox" .md)
        local target
        target="$PROCESSING/$(basename "$next_inbox")"
        # Atomic claim. If another process beat us to it, mv fails — try again.
        if mv "$next_inbox" "$target" 2>/dev/null; then
            TASK_PATH="$target"
            IS_LEGACY=0
            return 0
        fi
    fi

    # v1 legacy: single file in worktree root
    if [ -f "$LEGACY_TASK_FILE" ]; then
        # Atomic claim by renaming to a sentinel — we'll move to last.md after.
        local stash=".agent-task.md.processing.$$"
        if mv "$LEGACY_TASK_FILE" "$stash" 2>/dev/null; then
            TASK_PATH="$stash"
            TASK_ID="legacy-$(date +%s)-$$"
            IS_LEGACY=1
            return 0
        fi
    fi

    return 1
}

# issue #506: this listener's OWN main-loop claim of a queued v2 brief — an
# idle listener (or one draining several back-to-back after a previous task
# just finished) claiming the next brief with no human and no coordinator
# auto_deliver ever touching it (see coordinator-watch.sh's
# worker_deliver_detect_claim header comment for why that script
# deliberately does NOT cover this "shell state" case) — had no record
# anywhere coordinator-watch.sh's human-presence gate
# (watcher_paste_epochs/human_typed_since) could see, so a freshly
# relaunched interactive session's own piped-in brief could misread as a
# human pasting it.
#
# This process cannot call coordinator-watch.sh's log_event itself: it runs
# fully inside this worktree's own sandboxed container (sandbox.sh "$WT"
# listener), which mounts only this worktree — never $PROJECT_DIR, where
# events.log actually lives (see #514's sibling-worktree-admin-dir
# lockdown, same reasoning). Drop a cheap one-line marker into this
# worktree instead; coordinator-watch.sh's run_poll/run_inotify (which
# already scan every own-worktree's done/ and outbox/ dirs this same way)
# pick it up within a few seconds — comfortably inside
# WORKER_HUMAN_PASTE_GRACE_SECS — and forward it into events.log as
# worker.listener.selfheal (dispatch_selfheal_claim/on_selfheal_claim),
# deleting the marker once forwarded. The marker is a one-shot handoff
# buffer, never a second copy of the event record, so it can't drift from
# events.log the way a standing duplicate log would.
#
# v2 tasks only (IS_LEGACY callers skip this) — the v1 single-file protocol
# has no task_id to key the marker on and no structured-event contract.
record_selfheal_claim() {
    local task_id="$1"
    local tmp
    tmp=$(mktemp "$CLAIMS/.tmp.XXXXXX" 2>/dev/null) || return 0
    date -u +'%Y-%m-%dT%H:%M:%SZ' > "$tmp" 2>/dev/null
    mv "$tmp" "$CLAIMS/${task_id}.claim" 2>/dev/null || rm -f "$tmp" 2>/dev/null
}

# Guard against a stale $LLM_SWARM_DIR (issue #251). $LLM_SWARM_DIR is the
# runner sandbox's own checkout — the source of prompts/worker.md, injected
# as a system prompt into every dispatched agent below. Worktrees always
# fetch fresh from origin/<default> in provision-worker.sh, so if the runner
# checkout itself falls behind (e.g. only the coordinator's checkout got
# pulled), the staleness is invisible from the worktree side and workers
# silently get outdated conventions. Fast-forward when it's safe to; warn
# only when the checkout is dirty, diverged, or the remote is unreachable —
# never mutate in those cases. Cheap: one fetch + rev-list per task dispatch.
refresh_stale_runner_checkout() {
    local dir="${LLM_SWARM_DIR:-}"
    [ -n "$dir" ] && [ -d "$dir/.git" ] || return 0

    if ! git -C "$dir" fetch --quiet origin 2>/dev/null; then
        echo "WARN stale-prompts: git fetch failed in \$LLM_SWARM_DIR ($dir) — remote unreachable, proceeding with local prompts as-is." >&2
        return 0
    fi

    local default_ref
    default_ref="$(git -C "$dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)"
    if [ -z "$default_ref" ]; then
        local cand
        for cand in main master; do
            if git -C "$dir" show-ref --verify --quiet "refs/remotes/origin/$cand"; then
                default_ref="origin/$cand"
                break
            fi
        done
    fi
    [ -n "$default_ref" ] || return 0

    local behind ahead
    behind="$(git -C "$dir" rev-list --count "HEAD..$default_ref" 2>/dev/null || echo 0)"
    ahead="$(git -C "$dir" rev-list --count "$default_ref..HEAD" 2>/dev/null || echo 0)"
    [ "${behind:-0}" -gt 0 ] || return 0

    if [ "${ahead:-0}" -gt 0 ]; then
        echo "WARN stale-prompts: \$LLM_SWARM_DIR ($dir) has diverged from $default_ref ($behind behind, $ahead ahead) — not auto-mutating a diverged checkout; pull manually." >&2
        return 0
    fi

    if [ -n "$(git -C "$dir" status --porcelain 2>/dev/null)" ]; then
        echo "WARN stale-prompts: \$LLM_SWARM_DIR ($dir) is $behind commit(s) behind $default_ref but has uncommitted changes — not auto-mutating a dirty checkout; pull manually." >&2
        return 0
    fi

    if git -C "$dir" merge --ff-only --quiet "$default_ref" 2>/dev/null; then
        echo "[$(date +%T)] Fast-forwarded \$LLM_SWARM_DIR ($dir) $behind commit(s) to $default_ref before prompt injection."
    else
        echo "WARN stale-prompts: \$LLM_SWARM_DIR ($dir) is $behind commit(s) behind $default_ref and fast-forward failed — proceeding with stale prompts." >&2
    fi
}

# ── claude config validation before every launch (issue #630) ───────────────
# sandbox.sh validates/reseeds this container's ~/.claude.json only at
# CONTAINER start (#286), but this listener relaunches `claude` once per brief
# inside a long-lived container. The file is a single-file bind mount, so the
# CLI's write-temp-then-rename save can't replace it and falls back to an
# in-place truncate+write; an interrupt in between leaves 0 bytes (fand-app
# iss-1616, 2026-10-13: empty target + complete .claude.json.tmp.* beside it,
# and the next launch sat at the "invalid JSON" dialog for an hour).
#
# So check before EVERY claude launch. Restore order: newest valid
# of ~/.claude.json.tmp.* (the CLI's finished-but-unrenamed save) and our own
# last-known-good copy (~/.claude.json.lkg, refreshed on each good check) by
# mtime, so a stale orphan .tmp never beats a fresher snapshot; then the newest
# valid CLI backup in ~/.claude/backups. The write is in-place (cat >), since a rename can't replace the bind-mount target.
# No valid source = return 1: the caller fails the launch with an err outcome
# naming the cause instead of parking at the dialog. Needs jq (always present
# in the image); without it the check is skipped.
CLAUDE_CONFIG_FILE="${CLAUDE_CONFIG_FILE:-$HOME/.claude.json}"

claude_config_valid() { [ -s "$1" ] && jq -e 'type == "object"' "$1" >/dev/null 2>&1; }

ensure_claude_config() {
    CLAUDE_CONFIG_REPAIR_SOURCE=""
    command -v jq >/dev/null 2>&1 || return 0
    local cfg="$CLAUDE_CONFIG_FILE" lkg="$CLAUDE_CONFIG_FILE.lkg"
    # Absent file: the CLI creates it fresh (sandbox.sh always touches it, so
    # this only happens outside the container). Only empty/invalid is the bug.
    [ -e "$cfg" ] || return 0
    if claude_config_valid "$cfg"; then
        cp "$cfg" "$lkg.tmp" 2>/dev/null && mv -f "$lkg.tmp" "$lkg" 2>/dev/null || true
        return 0
    fi

    local why="empty" src="" cand
    [ -s "$cfg" ] && why="invalid-json"
    for cand in $(ls -t "$cfg".tmp.* "$lkg" 2>/dev/null) \
                $(ls -t "$(dirname "$cfg")"/.claude/backups/.claude.json.* 2>/dev/null); do
        if claude_config_valid "$cand"; then src="$cand"; break; fi
    done
    if [ -z "$src" ]; then
        CLAUDE_CONFIG_REPAIR_SOURCE="none"
        echo "ERROR: $cfg is $why and no valid .tmp.*/last-known-good/backup copy exists — cannot launch claude." >&2
        return 1
    fi
    if ! cat "$src" > "$cfg" 2>/dev/null || ! claude_config_valid "$cfg"; then
        CLAUDE_CONFIG_REPAIR_SOURCE="write-failed"
        echo "ERROR: restoring $cfg from $src failed — cannot launch claude." >&2
        return 1
    fi
    CLAUDE_CONFIG_REPAIR_SOURCE="$src"
    echo "[$(date +%T)] worker.config.repaired: $cfg was $why; restored from $src (issue #630)."
    # The listener can't write events.log (container mounts only this
    # worktree, see record_selfheal_claim); an outbox fyi gets it to the
    # coordinator, which logs it.
    local ob="$QUEUE_ROOT/outbox" tmp
    mkdir -p "$ob" 2>/dev/null
    if tmp=$(mktemp -p "$ob" .tmp.XXXXXX 2>/dev/null); then
        printf -- '---\nkind: fyi\ntask_id: %s\nts: %s\n---\nworker.config.repaired task_id=%s was=%s source=%s\n' \
            "${TASK_ID:-}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${TASK_ID:-}" "$why" "$src" > "$tmp" &&
            mv "$tmp" "$ob/$(date -u +%Y%m%dT%H%M%SZ)-config-repaired.md" || rm -f "$tmp"
    fi
    return 0
}

# Dispatch the configured agent on a task text. Sets DISPATCH_RC.
# Relies on globals set per-task in the main loop: MODEL_OPTS,
# WORKER_SYSTEM_PROMPT_OPTS, WORKER_SYSTEM_PROMPT_ENV, CODEX_PREFIX.
# Callable more than once per task (used by the check-failure retry).
dispatch_agent() {
    local task_text="$1"
    # issue #630: validate/repair ~/.claude.json before EVERY claude launch.
    LAUNCH_BLOCKED=""
    if [[ "$AGENT" == "claude" ]] && ! ensure_claude_config; then
        LAUNCH_BLOCKED="claude-config-unrecoverable: $CLAUDE_CONFIG_FILE empty/invalid and no valid restore source ($CLAUDE_CONFIG_REPAIR_SOURCE)"
        DISPATCH_RC=78
        return 0
    fi
    # issue #610: prompts/worker.md tells the agent to call task-done.sh
    # "$TASK_ID" and name its status file after it, but TASK_ID was only a
    # listener-shell variable. Agents guessed it from processing/, and a
    # follow-up session (requeued brief) refused to guess, so its
    # completion was never recorded and coordinator holds never lifted.
    export TASK_ID
    # issue #587: a pane's scrollback can lose the listener's "Task received!"
    # echo (seen after a WORKER_AUTO_DELIVER relaunch), so also lead the
    # prompt itself with one header line. The agent TUI renders its first user
    # turn, so the id and the brief file stay visible in the pane, and a
    # worker whose $TASK_ID is unset can read the id from here. The bash
    # backend runs the text as a script, so it gets none.
    if [[ "$AGENT" != "bash" && -n "${TASK_ID:-}" ]]; then
        task_text="[swarm] task_id=$TASK_ID brief=${TASK_PATH:-unknown}"$'\n\n'"$task_text"
    fi
    local codex_task="$task_text"
    [ -n "$CODEX_PREFIX" ] && codex_task="$CODEX_PREFIX"$'\n\n---\n\n'"$task_text"

    if [[ "$AGENT" == "claude" ]]; then
        # task_text goes on stdin, never argv (issue #415): claude reads the
        # initial prompt from stdin when no positional prompt is given, then
        # (interactive only) reopens /dev/tty for the live REPL, so an
        # attached human can still type once the piped prompt is consumed.
        # Confirmed against the installed CLI (2.1.259) before relying on it.
        #
        # --disallowedTools Agent,Task,Workflow (issue #476): workers must
        # not spawn subagents (prompts/worker.md § foreground-only /
        # no-subagents) — out-of-scope work a subagent does bypasses the
        # follow-up-suggestion gate entirely (see #476's incident).
        # --disallowedTools removes the tool from the toolset outright, so
        # --dangerously-skip-permissions below cannot resurrect it. "Agent"
        # is the current subagent tool name, "Task" is kept for older CLI
        # versions that used that name, and "Workflow" is included because
        # it orchestrates its own subagents and its only guard is prompt
        # wording — the exact enforcement gap this fix closes for Agent
        # (self-review finding on #476's PR). Confirmed against the
        # installed CLI (2.1.283): a denied session's tool listing omits all
        # three where an undenied control run includes them.
        if [ "$HEADLESS" = "1" ]; then
            printf '%s' "$task_text" | claude "${MODEL_OPTS[@]}" "${WORKER_SYSTEM_PROMPT_OPTS[@]}" "${MCP_OPTS[@]}" --disallowedTools Agent,Task,Workflow --no-chrome -p --dangerously-skip-permissions
        else
            printf '%s' "$task_text" | claude "${MODEL_OPTS[@]}" "${WORKER_SYSTEM_PROMPT_OPTS[@]}" "${MCP_OPTS[@]}" --disallowedTools Agent,Task,Workflow --no-chrome --dangerously-skip-permissions
        fi
    elif [[ "$AGENT" == "gemini" ]]; then
        if [ "$HEADLESS" = "1" ]; then
            "${WORKER_SYSTEM_PROMPT_ENV[@]}" gemini "${MODEL_OPTS[@]}" -p "$task_text" --yolo --skip-trust
        else
            "${WORKER_SYSTEM_PROMPT_ENV[@]}" gemini "${MODEL_OPTS[@]}" -i "$task_text" --yolo --skip-trust
        fi
    elif [[ "$AGENT" == "codex" ]]; then
        if [ "$HEADLESS" = "1" ]; then
            codex exec "${MODEL_OPTS[@]}" --dangerously-bypass-approvals-and-sandbox "$codex_task"
        else
            codex "${MODEL_OPTS[@]}" --dangerously-bypass-approvals-and-sandbox --no-alt-screen "$codex_task"
        fi
    elif [[ "$AGENT" == "agy" ]]; then
        if [ "$HEADLESS" = "1" ]; then
            agy "${MODEL_OPTS[@]}" --dangerously-skip-permissions --print "$codex_task"
        else
            agy "${MODEL_OPTS[@]}" --dangerously-skip-permissions --prompt-interactive "$codex_task"
        fi
    elif [[ "$AGENT" == "bash" ]]; then
        bash -c "$task_text"
    else
        echo "ERROR: unsupported worker backend: $AGENT" >&2
        return 1
    fi && DISPATCH_RC=0 || DISPATCH_RC=$?
}

# ── Executed acceptance checks ──────────────────────────────────────────────
# Concept adopted from Nate B. Jones's ringer (PolyForm Shield license):
# a task only truly passes when an *executed* check exits 0 — not when the
# agent merely declares done. No ringer code is copied; this is an original
# bash implementation against our queue-v2 outcome schema. Attribution and
# concept pointers: docs/ringer-adoptions.md.

# Resolve the check command for the current task into $CHECK_CMD (may be
# empty = no check). See header for the resolution order.
resolve_check_cmd() {
    CHECK_CMD=""
    [ "$CHECK_ENABLED" = "1" ] || return 0
    # 1. per-task marker in the brief (mirrors ringer's per-task `check` field)
    CHECK_CMD=$(printf '%s\n' "$TASK" \
                | sed -n 's/.*<!-- SWARM_CHECK: \(.*\) -->.*/\1/p' | sed -n 1p)
    [ -n "$CHECK_CMD" ] && return 0
    # 2. standing per-issue check in the worktree
    if [ -r ".swarm/check.sh" ]; then
        CHECK_CMD="bash .swarm/check.sh"
        return 0
    fi
    # 3. listener-wide env default
    CHECK_CMD="${WORKER_CHECK_CMD:-}"
}

# json_str_field <path> <field> — extracts a "field":"value" scalar string
# from a single-line JSON file without requiring jq. Mirrors
# coordinator-watch.sh's own check_json_state() (same sed trick, same
# single-line-record assumption) so both sides agree on the format with no
# shared library and no new hard dependency.
json_str_field() {
    sed -n "s/.*\"$2\":\"\([^\"]*\)\".*/\1/p" "$1" 2>/dev/null | sed -n 1p
}

# json_num_field <path> <field> — a bare number field; echoes "" for `null`
# (or anything else unparseable), matching CHECK_EXIT's own "" = not run
# convention used throughout this file.
json_num_field() {
    sed -n "s/.*\"$2\":\([0-9-][0-9]*\).*/\1/p" "$1" 2>/dev/null | sed -n 1p
}

# check_timed_out <exit> (issue #1160) — 124 is timeout(1)'s own status, 137 is
# the SIGKILL that timeout -k sends a check that ignored SIGTERM. Either way the
# check never finished, so it says nothing about the code.
check_timed_out() { [ "$1" = 124 ] || [ "$1" = 137 ]; }

# try_reuse_check_on_done (issue #579) — see the "Executed acceptance
# checks" header above for the full rationale. Looks for
# .swarm/tasks/status/<task_id>.check.json (coordinator-watch.sh's
# check-on-done result for THIS task_id), and reuses it when it was run
# against the exact commit this worktree is at right now instead of
# starting a second, concurrent $CHECK_CMD in the same worktree (the
# corpusminder #1043 incident this issue documents: a redundant run that
# corrupts build/ and stalls delivery).
#
# On success (a terminal pass/fail recorded for the current HEAD), sets
# CHECK_EXIT/CHECK_TAIL exactly as run_check() would and returns 0 — the
# caller skips calling run_check() entirely. Returns 1 (nothing usable;
# caller must run_check() as normal) when: no check.json for this task_id
# and no check-claim either, its state is "skipped", the HEAD it was run
# against no longer matches (new commits landed since — the retry-once
# path always hits this), or the claim never clears within
# WORKER_CHECK_TIMEOUT (gives up waiting rather than blocking forever).
try_reuse_check_on_done() {
    CHECK_EXIT=""
    CHECK_TAIL=""
    local check_json="$STATUS/${TASK_ID}.check.json"
    local claim_dir="$STATUS/${TASK_ID}.check-claim"
    [ -f "$check_json" ] || [ -d "$claim_dir" ] || return 1

    local current_head waited=0
    current_head="$(git rev-parse HEAD 2>/dev/null || true)"
    [ -n "$current_head" ] || return 1

    # issue #579 self-review finding: wait out an ACTIVE claim purely on
    # the claim dir's presence, not on whether its check.json (if any yet
    # exists at all — the narrow window right after mkdir, before the
    # "checking" write lands) matches our current HEAD. A mismatch here
    # doesn't mean "nothing to reuse, safe to run fresh right now" — it can
    # mean the watcher is mid-run against an OLDER commit (the agent
    # committed again after going ready-for-review), and running our own
    # check concurrently would hit the exact same build/ resources that run
    # is using right now: corpusminder #1043's actual failure mode. Only
    # once the claim clears do we know it's safe to either reuse (if its
    # result does match current HEAD) or run fresh ourselves (nothing else
    # is using the worktree any more).
    # issue #1161: while the watcher's check is queued for a check slot (marker
    # <task_id>.check-queued, written by its runner) the wait doesn't count
    # against CHECK_TIMEOUT — only running time does — but is capped by
    # CHECK_QUEUE_MAX_SECS. Past that we report it and do NOT run our own
    # check: that would collide with the watcher's in this worktree and add
    # the very load the slot cap removes.
    local queued_mark="$STATUS/${TASK_ID}.check-queued" qwaited=0
    CHECK_QUEUE_EXPIRED=0
    while [ -d "$claim_dir" ]; do
        if [ -e "$queued_mark" ]; then
            if [ "$qwaited" -ge "$CHECK_QUEUE_MAX_SECS" ]; then
                CHECK_QUEUE_EXPIRED=1
                CHECK_EXIT=124
                CHECK_TAIL="check queued too long: still waiting for a check slot after ${qwaited}s (WORKER_CHECK_QUEUE_MAX_SECS=$CHECK_QUEUE_MAX_SECS); not running our own check — the watcher's is still pending"
                echo "[$(date +%T)] $CHECK_TAIL"
                return 0
            fi
            qwaited=$((qwaited + 2))
        else
            [ "$waited" -lt "$CHECK_TIMEOUT" ] || return 1
            waited=$((waited + 2))
        fi
        sleep 2
    done

    [ -f "$check_json" ] || return 1
    local state head_sha
    state="$(json_str_field "$check_json" state)"
    head_sha="$(json_str_field "$check_json" head_sha)"
    [ -n "$head_sha" ] && [ "$head_sha" = "$current_head" ] || return 1
    case "$state" in
        pass|fail) ;;
        *) return 1 ;;   # skipped, a stale "checking" left by a crashed run, or unrecognized
    esac

    CHECK_EXIT="$(json_num_field "$check_json" check_exit)"
    [ -n "$CHECK_EXIT" ] || return 1   # malformed record (pass/fail must carry an exit code) — don't trust it
    local check_log="$DONE/${TASK_ID}.check.log"
    [ -r "$check_log" ] && CHECK_TAIL=$(tail -n 20 "$check_log" 2>/dev/null)
    echo "[$(date +%T)] worker.check.reused task_id=$TASK_ID state=$state check_exit=$CHECK_EXIT head_sha=${current_head:0:12} — check-on-done already ran this commit; not re-running: $CHECK_CMD"
    return 0
}

# run_check_claimed (issue #579 self-review finding) — try_reuse_check_on_done()
# alone only covers the watcher starting first: if THIS listener reaches its
# check before coordinator-watch.sh's next poll does, nothing stopped that
# poll from independently claiming and running the same $CHECK_CMD a moment
# later, the exact duplicate-run race this issue exists to close. Wraps
# run_check() in the same worktree-local <task_id>.check-claim mkdir lock
# maybe_run_check() uses, so whichever side gets there first is visible to
# the other: winning it means run_check() proceeds (recording "checking",
# then the real pass/fail, under the same task_id.check.json path/schema the
# watcher writes, so a racing poll backs off via its own check_json_state()
# read); losing it means the watcher already owns this check, so this falls
# into try_reuse_check_on_done()'s wait-and-reuse loop instead of running a
# second time.
run_check_claimed() {
    [ -n "$CHECK_CMD" ] || { run_check; return; }
    local claim_dir="$STATUS/${TASK_ID}.check-claim"
    if ! mkdir "$claim_dir" 2>/dev/null; then
        try_reuse_check_on_done || run_check
        return
    fi
    local head_sha check_json="$STATUS/${TASK_ID}.check.json"
    head_sha="$(git rev-parse HEAD 2>/dev/null || true)"
    printf '{"task_id":"%s","state":"checking","check_exit":null,"head_sha":"%s","ts":"%s"}\n' \
        "$TASK_ID" "$head_sha" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$check_json" 2>/dev/null || true
    run_check
    local state=pass
    [ "$CHECK_EXIT" -eq 0 ] 2>/dev/null || state=fail
    printf '{"task_id":"%s","state":"%s","check_exit":%s,"head_sha":"%s","ts":"%s"}\n' \
        "$TASK_ID" "$state" "$CHECK_EXIT" "$head_sha" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$check_json" 2>/dev/null || true
    rmdir "$claim_dir" 2>/dev/null || true
}

# Run $CHECK_CMD (if any). Sets CHECK_EXIT ("" = check not run) and
# CHECK_TAIL (last 20 lines of combined output). Full output is kept at
# done/<id>.check.log as the audit artifact.
run_check() {
    CHECK_EXIT=""
    CHECK_TAIL=""
    [ -n "$CHECK_CMD" ] || return 0
    local check_log="$DONE/${TASK_ID}.check.log"
    # issue #494: a long check used to print one line and then nothing, which
    # read as a hang. Say what runs, since when and for how long at most, and
    # (below) print the log's last line every CHECK_HEARTBEAT seconds.
    echo "[$(date +%T)] Running acceptance check: $CHECK_CMD"
    echo "[$(date +%T)]   started $(date +%T), timeout ${CHECK_TIMEOUT}s, full log: $check_log"
    local hb_pid="" t0
    t0=$(date +%s)
    if [ "${CHECK_HEARTBEAT:-0}" -gt 0 ] 2>/dev/null; then
        (
            while sleep "$CHECK_HEARTBEAT"; do
                last=$(tail -n 1 "$check_log" 2>/dev/null | cut -c1-160)
                echo "[$(date +%T)]   check still running ($(( $(date +%s) - t0 ))s of max ${CHECK_TIMEOUT}s): ${last:-<no output yet>}"
            done
        ) &
        hb_pid=$!
    fi
    timeout "$CHECK_TIMEOUT" bash -c "$CHECK_CMD" > "$check_log" 2>&1 \
        && CHECK_EXIT=0 || CHECK_EXIT=$?
    if [ -n "$hb_pid" ]; then
        kill "$hb_pid" 2>/dev/null || true
        wait "$hb_pid" 2>/dev/null || true
    fi
    CHECK_TAIL=$(tail -n 20 "$check_log" 2>/dev/null)
    if [ "$CHECK_EXIT" -eq 0 ]; then
        echo "[$(date +%T)] Acceptance check PASS (exit 0)."
    else
        if check_timed_out "$CHECK_EXIT"; then
            echo "[$(date +%T)] Acceptance check TIMED OUT (exit $CHECK_EXIT; killed after ${CHECK_TIMEOUT}s) — not a test failure. Output tail:"
        else
            echo "[$(date +%T)] Acceptance check FAIL (exit $CHECK_EXIT). Output tail:"
        fi
        printf '%s\n' "$CHECK_TAIL" | sed 's/^/    /'
    fi
}

# issue #494: true only when this session provably changed nothing — HEAD is
# the commit the task started on AND the working tree is clean (ignored paths
# such as .swarm/ don't count). Anything we can't establish (not a git repo,
# git error, no recorded start commit) returns false, so the check runs as
# before. Sets nothing; the caller records CHECK_SKIPPED.
no_change_since_start() {
    [ -n "${TASK_START_HEAD:-}" ] || return 1
    local head_now porcelain
    head_now="$(git rev-parse HEAD 2>/dev/null)" || return 1
    [ "$head_now" = "$TASK_START_HEAD" ] || return 1
    porcelain="$(git status --porcelain 2>/dev/null)" || return 1
    [ -z "$porcelain" ]
}

# Append one JSONL eval row per completed v2 task — the durable record the
# scoreboard (scripts/swarm-scoreboard.sh) aggregates per (agent, model).
# Eval-loop concept adopted from ringer (docs/ringer-adoptions.md #3).
# Default location is per-worktree (.swarm/eval-log.jsonl); point
# SWARM_EVAL_LOG at a path outside the worktree to survive worktree reaping
# and to pool rows across workers. Requires jq (skipped silently without it —
# the outcome JSON in done/ is unaffected).
append_eval_log() {
    local outcome="$1" finished="$2" duration="$3" rc="$4"
    command -v jq >/dev/null 2>&1 || return 0
    local log="${SWARM_EVAL_LOG:-.swarm/eval-log.jsonl}"
    local issue=""
    case "$WT_LABEL" in wt-issue-*) issue="${WT_LABEL#wt-issue-}" ;; esac
    jq -cn \
        --arg ts "$finished" --arg task_id "$TASK_ID" --arg issue "$issue" \
        --arg agent "$AGENT" --arg model "$MODEL" \
        --arg check_cmd "${CHECK_CMD:-}" --arg check_exit "${CHECK_EXIT:-${CHECK_SKIPPED:-}}" \
        --arg task_state "${TASK_STATE:-}" --arg verification "$VERIFICATION" \
        --argjson duration "$duration" --argjson exit_code "$rc" \
        --argjson retried "${RETRIED:-false}" --arg outcome "$outcome" \
        '{ts: $ts, task_id: $task_id,
          issue: (if $issue == "" then null else ($issue | tonumber? // $issue) end),
          agent: $agent,
          model: (if $model == "" then null else $model end),
          duration_seconds: $duration, exit_code: $exit_code,
          check_cmd: (if $check_cmd == "" then null else $check_cmd end),
          check_exit: (if $check_exit == "" then null else ($check_exit | tonumber? // $check_exit) end),
          retried: $retried, outcome: $outcome,
          task_state: (if $task_state == "" then null else $task_state end),
          verification: $verification}' >> "$log" 2>/dev/null \
        || echo "WARN: could not append eval row to $log" >&2
}

# Resolve the current worktree's default-branch ref (e.g. "origin/master"),
# same resolution order used by refresh_stale_runner_checkout() above but
# against the worktree itself (cwd) rather than $LLM_SWARM_DIR. Empty output
# means it couldn't be resolved (no origin, detached checkout, etc.) — callers
# treat that as "unknown" rather than erroring.
worktree_default_ref() {
    local ref
    ref="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)"
    if [ -z "$ref" ]; then
        local cand
        for cand in main master; do
            if git show-ref --verify --quiet "refs/remotes/origin/$cand" 2>/dev/null; then
                ref="origin/$cand"
                break
            fi
        done
    fi
    printf '%s' "$ref"
}

# ── Minimum-interaction floor (issue #287) ──────────────────────────────────
# A claude agent that never got past an interactive startup dialog (corrupt
# config, trust prompt, login screen — see #286) can still exit 0 once the
# dialog is dismissed or times out, producing a false "outcome: ok" with zero
# actual work performed (#287's incident: 19 idle minutes, no commits, no PR,
# recorded as ok). Exit code alone can't tell that apart from a real run. The
# claude CLI's own session transcript JSONL under
# ~/.claude/projects/<worktree-slug>/ is a liveness signal exit code isn't: a
# session that never wrote there during this dispatch (or wrote only a
# sliver — smaller than a real task turn, since worker.md alone is appended
# as a multi-KB system prompt) did not actually engage with the task. Only
# implemented for the claude agent — gemini/codex have no equivalent
# transcript convention here yet. Sets NOOP_REASON (empty = looks like the
# agent actually ran).
check_min_interaction() {
    NOOP_REASON=""
    [ "$NOOP_DETECT_ENABLED" = "1" ] || return 0
    [ "$AGENT" = "claude" ] || return 0
    [ -n "${HOME:-}" ] || return 0

    local slug transcript_dir f m size newest_mtime=0 newest_file=""
    # claude's own project-slug convention replaces every non-alphanumeric
    # character in the cwd path with '-' (verified empirically against a
    # real claude session — NOT just '/', so a plain `tr '/' '-'` misses
    # dots/underscores in the path, e.g. a project dir like "my.project").
    slug="$(printf '%s' "$PWD" | sed 's/[^A-Za-z0-9]/-/g')"
    transcript_dir="$HOME/.claude/projects/$slug"
    if [ ! -d "$transcript_dir" ]; then
        NOOP_REASON="no transcript dir for this worktree ($transcript_dir)"
        return 0
    fi

    for f in "$transcript_dir"/*.jsonl; do
        [ -e "$f" ] || continue
        m=$(stat -c %Y "$f" 2>/dev/null || echo 0)
        if [ "$m" -ge "$newest_mtime" ]; then
            newest_mtime=$m
            newest_file="$f"
        fi
    done

    if [ -z "$newest_file" ] || [ "$newest_mtime" -lt "$((STARTED_EPOCH - 2))" ]; then
        NOOP_REASON="no session transcript written during this dispatch"
        return 0
    fi

    size=$(stat -c %s "$newest_file" 2>/dev/null || echo 0)
    if [ "$size" -lt "$MIN_TRANSCRIPT_BYTES" ]; then
        NOOP_REASON="session transcript is only ${size}b (< ${MIN_TRANSCRIPT_BYTES}b) — looks like the agent never got past startup"
    fi
}

# Write a structured outcome record for v2 tasks. No-op for v1 (no contract).
# Sets global TASK_OUTCOME ("ok"/"err") so the caller can build the
# post-task status block without recomputing the check-gating logic.
write_outcome() {
    local rc="$1" started="$2" finished="$3" duration="$4"
    [ "$IS_LEGACY" = "1" ] && return 0

    # An executed check gates the pass: agent exit 0 alone is not "ok" if
    # the acceptance check ran and failed.
    TASK_OUTCOME="ok"
    [ "$rc" -ne 0 ] && TASK_OUTCOME="err"
    [ -n "${CHECK_EXIT:-}" ] && [ "$CHECK_EXIT" -ne 0 ] && TASK_OUTCOME="err"

    VERIFICATION="not-run"
    if [ -n "${CHECK_EXIT:-}" ]; then
        VERIFICATION="failed"
        [ "$CHECK_EXIT" -eq 0 ] && VERIFICATION="passed"
    fi
    TASK_STATE=""
    local reason="" task_state_json="null"
    if command -v jq >/dev/null 2>&1 && [ -r "$STATUS/${TASK_ID}.json" ]; then
        TASK_STATE=$(jq -r '.state | select(type == "string")' "$STATUS/${TASK_ID}.json" 2>/dev/null) || TASK_STATE=""
        task_state_json=$(printf '%s' "$TASK_STATE" | jq -Rs 'if . == "" then null else . end')
    fi

    # self-review finding: $rc (the dispatched CLI process's bare exit
    # code) and an executed check's exit code are both much weaker signals
    # than the worker's own explicit self-report via scripts/task-done.sh
    # — a claude/gemini/codex process almost always exits 0 regardless of
    # whether the AGENT itself believes the task failed, so trusting $rc
    # alone would silently turn an honest task-done.sh err declaration
    # into a recorded "ok" the moment this reconciliation pass runs (the
    # stale-file cleanup below would delete the worker's own err.json and
    # replace it with a wrong ok.json — a corrupted record, not merely a
    # duplicate one).
    #
    # issue #468: this used to be gated on "no check configured"
    # ([ -z "${CHECK_EXIT:-}" ]), on the theory that an executed check is
    # always the stronger ground truth. That's true when the check FAILS
    # (TASK_OUTCOME is already "err" from the block above either way), but
    # not when it PASSES — a check that exits 0 on an untouched tree (the
    # common shape: the worker gave up before touching anything, or before
    # its change could matter) proves nothing was actually delivered, and
    # prompts/worker.md's `err` contract means "nothing usable delivered",
    # not "blocked, please double-check". A passing check must never
    # silently upgrade an explicit err to ok — so this now applies
    # unconditionally, regardless of whether a check ran or what it found.
    # Carries the worker's own reason forward so it isn't lost in the
    # reconciled record.
    local prior_err_reason=""
    if [ -f "$DONE/${TASK_ID}.err.json" ]; then
        if [ -n "${CHECK_EXIT:-}" ] && [ "$CHECK_EXIT" -eq 0 ] && [ "$TASK_OUTCOME" = "ok" ]; then
            echo "[$(date +%T)] OVERRIDE: acceptance check passed (exit 0) but the worker's own err declaration stands — an explicit err is never silently upgraded by a passing check (issue #468)."
        fi
        TASK_OUTCOME="err"
        if command -v jq >/dev/null 2>&1; then
            prior_err_reason="$(jq -r '.reason // empty' "$DONE/${TASK_ID}.err.json" 2>/dev/null)"
        fi
    fi

    # A successful process (or check) does not resolve a worker's blocker.
    # Keep the existing ok/err protocol; preserve the distinct task state.
    # Runs after the explicit-err reconciliation above so a worker's own
    # task-done.sh declaration (and its reason) always takes precedence.
    if [ "$TASK_STATE" = "blocked" ] && [ "$TASK_OUTCOME" != "err" ]; then
        TASK_OUTCOME="err"
        reason="worker-blocked: resolve the blocker in the worker status before continuing"
    fi

    # Minimum-interaction floor (#287): an apparent "ok" backed by no
    # executed check is only trustworthy if the agent actually engaged with
    # the task. A passed check or a worker-written status file is
    # independent proof of real work and is never second-guessed below —
    # only reached when neither exists, on top of zero new commits.
    [ -n "$prior_err_reason" ] && reason="worker-reported: $prior_err_reason"
    # issue #630: the launch never happened; name the real cause. Issue #714:
    # the check-failure retry also launches, so this can fire after attempt 1
    # already produced a more specific reason (worker-reported / worker-blocked);
    # append rather than overwrite so that label survives.
    if [ -n "${LAUNCH_BLOCKED:-}" ]; then
        TASK_OUTCOME="err"
        # The retry path archives attempt 1's err record (see the check-retry
        # block in the main loop), so recover its reason from the archive.
        if [ -z "$reason" ] && [ -f "$DONE/${TASK_ID}.err.attempt1.json" ] && command -v jq >/dev/null 2>&1; then
            prior_err_reason="$(jq -r '.reason // empty' "$DONE/${TASK_ID}.err.attempt1.json" 2>/dev/null)"
            [ -n "$prior_err_reason" ] && reason="worker-reported (attempt 1): $prior_err_reason"
        fi
        if [ -n "$reason" ]; then
            reason="$reason; then $LAUNCH_BLOCKED"
        else
            reason="$LAUNCH_BLOCKED"
        fi
    fi

    # issue #529 optional extra safety: $rc > 128 is bash's own-process-died-
    # by-signal convention (128 + signal number). Several distinct things
    # can cause this — the dispatched agent killing its own process group
    # (the incident this issue is about, now possible to survive at all
    # thanks to set -m above), but also an OOM kill (137 = SIGKILL) or,
    # now that the listener itself survives a dispatch's own group signal,
    # an operator's Ctrl-C reaching the running agent (130 = SIGINT) — so
    # this only names the signal itself, not a guessed cause (self-review
    # finding on this PR: an earlier version guessed "agent killed its own
    # process group" unconditionally, which is simply wrong for 137/130).
    # Never overrides a more specific reason (worker's own report or
    # blocked state) already set above.
    if [ -z "$reason" ] && [ "$TASK_OUTCOME" = "err" ] && [ "$rc" -gt 128 ]; then
        local sig signame
        sig=$((rc - 128))
        signame="$(kill -l "$sig" 2>/dev/null)"
        reason="agent-process-signaled: signal $sig${signame:+ (SIG$signame)} — dispatch did not exit normally"
    fi

    if [ "$TASK_OUTCOME" = "ok" ] && [ -z "${CHECK_EXIT:-}" ]; then
        local default_ref ahead=0 has_status=0
        default_ref="$(worktree_default_ref)"
        [ -n "$default_ref" ] && ahead="$(git rev-list --count "${default_ref}..HEAD" 2>/dev/null || echo 0)"
        [ -r "$STATUS/${TASK_ID}.json" ] && has_status=1
        if [ "${ahead:-0}" -eq 0 ] && [ "$has_status" -eq 0 ]; then
            check_min_interaction
            if [ -n "$NOOP_REASON" ]; then
                TASK_OUTCOME="err"
                reason="agent-startup-failure: $NOOP_REASON"
            fi
        fi
    fi

    local outcome="$TASK_OUTCOME"
    local outcome_file="$DONE/${TASK_ID}.${outcome}.json"

    # issue #451: this call may be reconciling a PROVISIONAL record the
    # worker itself already wrote via scripts/task-done.sh (its mandatory
    # last step, called mid-session — i.e. before this executed check even
    # ran). That self-report is a best guess, not the final word: THIS
    # function, with the actual check result in hand, is still the sole
    # authority on ok vs err. If the provisional record picked the other
    # outcome level (different filename — .ok.json vs .err.json), remove
    # it here before writing the corrected one, so exactly one outcome
    # file survives per task_id — never both.
    local stale
    for stale in "$DONE/${TASK_ID}.ok.json" "$DONE/${TASK_ID}.err.json"; do
        [ "$stale" = "$outcome_file" ] && continue
        [ -e "$stale" ] && rm -f "$stale" 2>/dev/null
    done

    # self-review finding: sweep-swarm-outcomes.sh's `.posted` marker must
    # be cleared unconditionally, not just on a level flip — even the
    # SAME-level case (task-done.sh's provisional "ok" and the real,
    # check-gated "ok" below) has materially different content
    # (duration_seconds/agent/model/check_exit go from null to real
    # values). Pre-#451, a POST_OUTCOMES=1 hook always eventually saw the
    # real record because the coordinator's synthesized file had a
    # DIFFERENT name from the listener's own write; now both can share the
    # SAME filename by design (that's the whole point — one record per
    # task_id), so if the marker survives from an earlier post of the
    # provisional content, the real content this write is about to record
    # (fuller, or a corrected outcome level) never gets announced. Clear
    # it for whichever file is about to be (re)written, every time — cheap
    # (sweep-swarm-outcomes.sh only re-posts a handful of finished tasks
    # per run) and never wrong (re-posting a genuinely-unchanged record is
    # harmless idempotent noise, not a correctness issue).
    rm -f "$outcome_file.posted" 2>/dev/null

    # JSON-escape the model field (may be empty)
    local model_json="null"
    [ -n "$MODEL" ] && model_json="\"$MODEL\""

    # JSON-escape the reason field (blocked task or noop tripwire).
    local reason_json="null"
    if [ -n "$reason" ]; then
        if command -v jq >/dev/null 2>&1; then
            reason_json=$(printf '%s' "$reason" | jq -Rs .)
        else
            reason_json="\"agent-startup-failure\""
        fi
    fi

    # Check fields: null when no check resolved/ran. check_cmd and the output
    # tail need real JSON escaping (arbitrary shell text) — jq does it; if jq
    # is absent, record exit code only and null the strings.
    local check_cmd_json="null" check_exit_json="null" check_tail_json="null"
    if [ -n "${CHECK_EXIT:-}" ]; then
        check_exit_json="$CHECK_EXIT"
        if command -v jq >/dev/null 2>&1; then
            check_cmd_json=$(printf '%s' "$CHECK_CMD" | jq -Rs .)
            check_tail_json=$(printf '%s' "$CHECK_TAIL" | jq -Rs .)
        fi
    elif [ -n "${CHECK_SKIPPED:-}" ]; then
        # issue #494: check resolved but deliberately not run. check_exit is
        # the string "skipped_no_change" (numbers mean a check ran).
        check_exit_json="\"$CHECK_SKIPPED\""
        command -v jq >/dev/null 2>&1 && check_cmd_json=$(printf '%s' "$CHECK_CMD" | jq -Rs .)
    fi

    # Atomic publish (#722): readers poll for this file and parse it the moment
    # it exists; a plain `cat >` exposes an empty/partial file in between.
    local outcome_tmp
    outcome_tmp="$(mktemp "$DONE/.${TASK_ID}.outcome.XXXXXX")"
    cat > "$outcome_tmp" <<EOF
{
  "task_id": "$TASK_ID",
  "started":  "$started",
  "finished": "$finished",
  "duration_seconds": $duration,
  "exit_code": $rc,
  "outcome": "$outcome",
  "task_state": $task_state_json,
  "verification": "$VERIFICATION",
  "reason": $reason_json,
  "agent": "$AGENT",
  "model": $model_json,
  "headless": $([ "$HEADLESS" = "1" ] && echo true || echo false),
  "check_cmd": $check_cmd_json,
  "check_exit": $check_exit_json,
  "check_output_tail": $check_tail_json,
  "retried": ${RETRIED:-false}
}
EOF
    chmod 644 "$outcome_tmp" 2>/dev/null || true
    mv -f "$outcome_tmp" "$outcome_file"
    echo "[$(date +%T)] Wrote outcome: $outcome_file"
    append_eval_log "$outcome" "$finished" "$duration" "$rc"
}

# issue #375: requeue.sh best-effort posts a `SWARM_PENDING_BRIEF: queued`
# marker comment on a target PR when it drops a follow-up brief into
# inbox/ — so a human merging from GitHub doesn't merge past a queued
# review-fix. Once THIS task (the one that drained that brief) finishes
# with a PR resolved in its status file, the marker MAY be stale: if this
# was the only queued brief, the fix this task delivered is already
# reflected in that PR. Post the matching `SWARM_PENDING_BRIEF: cleared`
# comment so a human reading the PR sees the warning was resolved, not
# just abandoned.
#
# But a second brief can be queued behind the first (e.g. two independent
# review-fix follow-ups back to back, or one queued mid-task) — clearing
# unconditionally on ANY task completion would then tell a human "resolved"
# while that second brief is still sitting unclaimed, a false green that's
# worse than staying silent (self-review catch during #375's own PR
# review). Only clear when this worktree's queue is actually drained:
# inbox and processing empty. processing/ should already be empty here in
# practice (this task's own entry was archived to done/ before this runs,
# and the listener is single-threaded), checked anyway as a cheap belt.
#
# Takes inbox/processing dirs as args rather than reading the script's own
# $INBOX/$PROCESSING globals so the function stays testable in isolation.
clear_pr_pending_brief_marker() {
    local pr="$1" inbox="$2" processing="$3"
    command -v gh >/dev/null 2>&1 || return 0
    if find "$inbox" -maxdepth 1 -type f -not -name '.tmp.*' 2>/dev/null | grep . >/dev/null \
        || find "$processing" -maxdepth 1 -type f -not -name '.tmp.*' 2>/dev/null | grep . >/dev/null; then
        return 0
    fi
    # See requeue.sh's notify_pr_pending_brief for why this must anchor to
    # the marker line itself rather than a bare substring match.
    local last
    last="$(gh pr view "$pr" --json comments \
        -q '[.comments[] | select(.body | test("SWARM_PENDING_BRIEF:"))] | last | .body // empty' 2>/dev/null \
        | grep -oE '^<!-- SWARM_PENDING_BRIEF: (queued|cleared) -->$' \
        | sed -E 's/^<!-- SWARM_PENDING_BRIEF: (queued|cleared) -->$/\1/' || true)"
    [ "$last" = "queued" ] || return 0
    gh pr comment "$pr" --body $'<!-- SWARM_PENDING_BRIEF: cleared -->\n:white_check_mark: Swarm: the previously queued follow-up brief has been delivered — this PR reflects it.\n' \
        >/dev/null 2>&1 || true
}

# issue #458: requeue.sh falls back to a marker comment on the GitHub
# ISSUE (not a PR) when it queues a brief against a branch with no OPEN PR
# yet — see notify_issue_pending_brief in requeue.sh. Mirrors
# clear_pr_pending_brief_marker's drained-queue gate exactly, just against
# `gh issue` instead of `gh pr`: only clear once inbox/processing are both
# empty, so a second brief queued behind the first doesn't get a false
# "resolved" while it's still sitting unclaimed.
clear_issue_pending_brief_marker() {
    local issue_num="$1" inbox="$2" processing="$3"
    command -v gh >/dev/null 2>&1 || return 0
    if find "$inbox" -maxdepth 1 -type f -not -name '.tmp.*' 2>/dev/null | grep . >/dev/null \
        || find "$processing" -maxdepth 1 -type f -not -name '.tmp.*' 2>/dev/null | grep . >/dev/null; then
        return 0
    fi
    local last
    last="$(gh issue view "$issue_num" --json comments \
        -q '[.comments[] | select(.body | test("SWARM_PENDING_BRIEF:"))] | last | .body // empty' 2>/dev/null \
        | grep -oE '^<!-- SWARM_PENDING_BRIEF: (queued|cleared) -->$' \
        | sed -E 's/^<!-- SWARM_PENDING_BRIEF: (queued|cleared) -->$/\1/' || true)"
    [ "$last" = "queued" ] || return 0
    gh issue comment "$issue_num" --body $'<!-- SWARM_PENDING_BRIEF: cleared -->\n:white_check_mark: Swarm: the previously queued follow-up brief has been delivered.\n' \
        >/dev/null 2>&1 || true
}

# Full https URL for PR #$1 in this worktree's origin repo, or empty when
# origin isn't a GitHub remote. A bare "#N" isn't clickable in a terminal;
# a full URL is (Ctrl+click), so operator-facing PR mentions carry one.
pr_url() {
    local origin slug
    origin="$(git remote get-url origin 2>/dev/null)" || return 0
    slug="$(printf '%s\n' "$origin" | sed -nE 's#^(git@github\.com:|ssh://git@github\.com/|https://([^@/]*@)?github\.com/)([^/]+/[^/]+)$#\3#p')"
    slug="${slug%.git}"
    [ -n "$slug" ] && printf 'https://github.com/%s/pull/%s' "$slug" "$1"
}

# Print a compact result after the worker process exits. Process exit, task
# state and executed-check evidence are distinct; none implies merge approval.
#
# The literal marker "[polling for next brief" on the final line
# is load-bearing: it's what check-stuck-workers.sh and
# kill-finished-workers.sh grep for to detect an idle/parked listener.
# Keep that exact substring if you touch this function.
print_completion_block() {
    local rc="$1" duration="$2" outcome="$3" is_legacy="$4" brief_ref="$5"
    local issue_num="${WT_LABEL#wt-issue-}"
    local subject="Worker $WT_LABEL"
    [[ "$WT_LABEL" =~ ^wt-issue-[0-9]+$ ]] && subject="Issue #$issue_num"

    # Pull PR/blocked/done-no-pr status from the worker's own status file
    # (queue-v2 protocol: .swarm/tasks/status/<task_id>.json), when present.
    local pr="" pr_state="" pr_note="" outcome_reason=""
    if [ "$is_legacy" != "1" ] && command -v jq >/dev/null 2>&1; then
        local status_file="$STATUS/${TASK_ID}.json"
        if [ -r "$status_file" ]; then
            pr=$(jq -r '.pr | select(type == "number" or type == "string") | tostring' "$status_file" 2>/dev/null) || pr=""
            pr_state=$(jq -r '.state | select(type == "string")' "$status_file" 2>/dev/null) || pr_state=""
            pr_note=$(jq -r '.note | select(type == "string") | gsub("[\\r\\n\\t]+"; " ")' "$status_file" 2>/dev/null) || pr_note=""
        fi
        local outcome_file="$DONE/${TASK_ID}.${outcome}.json"
        [ -r "$outcome_file" ] && outcome_reason=$(jq -r '.reason // empty' "$outcome_file" 2>/dev/null)
    fi
    # Do not clear a queued-fix warning when that fix is still blocked/failed.
    if [ -n "$pr" ] && [ "$outcome" = "ok" ] && [ "$pr_state" != "blocked" ]; then
        clear_pr_pending_brief_marker "$pr" "$INBOX" "$PROCESSING"
    fi
    # issue #458: also clear the issue-level fallback marker (posted when a
    # brief was queued before any PR existed) whenever the queue drains,
    # whether or not this task ended up with a PR of its own yet.
    if [ "$outcome" = "ok" ] && [ "$pr_state" != "blocked" ] && [[ "$WT_LABEL" =~ ^wt-issue-[0-9]+$ ]]; then
        clear_issue_pending_brief_marker "$issue_num" "$INBOX" "$PROCESSING"
    fi

    echo ""
    if [ "$pr_state" = "blocked" ]; then
        printf '%s: blocked%s.\n' "$subject" "${pr_note:+ — $pr_note}"
        echo "Next: resolve the blocker before continuing; this is not a completed result."
    elif [ "$outcome" != "ok" ]; then
        printf '%s: work did not finish successfully%s.\n' "$subject" "${outcome_reason:+ — $outcome_reason}"
        echo "Next: inspect the failure evidence before retrying or considering a merge."
    elif [ -n "$pr" ]; then
        printf '%s: worker handed back PR #%s for review%s.\n' "$subject" "$pr" "${pr_note:+ — $pr_note}"
        local url
        url="$(pr_url "$pr")"
        printf 'Next: review PR #%s%s and its verification limits before deciding whether to merge.\n' "$pr" "${url:+ ($url)}"
        HANDBACK_PR="$pr"
    elif [ "$pr_state" = "done-no-pr" ]; then
        printf '%s: worker reports delivery without a PR%s.\n' "$subject" "${pr_note:+ — $pr_note}"
        echo "Next: no merge is needed; check the result against the task's acceptance criteria."
    else
        printf '%s: worker exited; task completion is not established by exit status alone.\n' "$subject"
        echo "Next: confirm the delivered result against the brief before calling this done."
    fi
    local verification="not run; result is not verified by the listener" evidence="$brief_ref"
    if [ "$is_legacy" != "1" ]; then
        evidence="$DONE/${TASK_ID}.${outcome}.json"
        if [ -n "${CHECK_EXIT:-}" ]; then
            verification="failed (exit $CHECK_EXIT)"
            [ "$CHECK_EXIT" -eq 0 ] && verification="passed; this is not merge approval"
        fi
    fi
    printf 'Acceptance check: %s. Evidence: %s\n' "$verification" "$evidence"
    if [[ "$WT_LABEL" =~ ^wt-issue-[0-9]+$ ]]; then
        printf 'Worker idle. Continue: requeue.sh %s "<brief>"; close: close-worker.\n' "$issue_num"
    else
        printf 'Worker idle. Continue via %s/; close: close-worker.\n' "$INBOX"
    fi
    # Neutral process marker: watcher compatibility without calling blocked
    # or unchecked work "TASK COMPLETE". Preserve the parked-listener marker.
    printf '[worker-run-ended exit=%s duration=%ss] [polling for next brief in %s/%s/ ...]\n' "$rc" "$duration" "$WT_LABEL" "$INBOX"
}

# ── Interactive idle shell (issue #43, #589) ────────────────────────────────
# Between agent invocations, hand the pane to the operator as a normal bash
# shell instead of blocking the pane on a silent `sleep 2` poll. Two pieces:
#
#   poll_for_brief  — background subshell; sleeps 2s at a time watching
#                      inbox/ (same emptiness check claim_next_task uses) and
#                      touches IDLE_SENTINEL the moment a brief shows up.
#                      PROMPT_COMMAND (below) only runs when bash redraws a
#                      prompt, i.e. after the operator hits Enter — nothing
#                      redraws an UNTOUCHED prompt on its own, so issue #589
#                      found a requeued brief could sit unclaimed forever in
#                      that state. Once a brief is pending, this function
#                      additionally watches whether the shell is genuinely
#                      idle (no child process running under it — the same
#                      "mid-command" guarantee issue #43 established, just
#                      checked externally via pgrep -P instead of waiting for
#                      a redraw) and, once it is, sends it SIGHUP to end it
#                      itself. SIGHUP, not SIGTERM: an interactive bash with
#                      no job control ignores SIGTERM by design, but still
#                      reacts to SIGHUP the way a dropped terminal connection
#                      would — and this script runs with `set -m` (issue
#                      #529's pgid isolation, above), so "no job control" is
#                      NOT a safe assumption to fall back on here either; see
#                      the PID-sourcing note on run_idle_shell's `bash
#                      --rcfile` call for why that matters. It never claims
#                      the task itself — that stays claim_next_task's job
#                      once control returns to the main loop below.
#                      Known trade-off: a line the operator has typed but not
#                      yet submitted is invisible from outside the process
#                      (no pty to inspect without a real tmux pane), so it
#                      can be lost if a brief lands mid-keystroke — accepted
#                      as the rare, non-destructive edge case; a foreground
#                      command actually running is never interrupted.
poll_for_brief() {
    while true; do
        sleep 2
        # Heartbeat (#925): coordinator-watch.sh reads this marker's mtime from the host, where this container's PIDs mean nothing.
        touch -c "$IDLE_PARKED_MARKER" 2>/dev/null
        [ -d "$INBOX" ] && [ -d "$PWD" ] || return 0
        local next
        next=$(find "$INBOX" -maxdepth 1 -type f -not -name '.tmp.*' 2>/dev/null | sed -n 1p)
        if [ -n "$next" ]; then
            touch "$IDLE_SENTINEL" 2>/dev/null
            break
        fi
    done

    # The shell's PID isn't known yet here — see run_idle_shell's PID-sourcing
    # comment for why it can't just be `$!` from a backgrounded launch. Wait
    # for it to write its own pidfile instead (self-review finding on this
    # PR's first draft: PROMPT_COMMAND may already have raced this and
    # ended the shell on its own by the time the pidfile ever appears, in
    # which case the pidfile check below just never succeeds and this exits
    # on the next `[ -d "$PWD" ]`-style liveness check once run_idle_shell
    # kills this whole function off).
    local shell_pid=""
    while [ -z "$shell_pid" ]; do
        [ -d "$PWD" ] || return 0
        shell_pid=$(cat "$IDLE_SHELL_PIDFILE" 2>/dev/null)
        [ -n "$shell_pid" ] && break
        sleep 0.2
    done

    while kill -0 "$shell_pid" 2>/dev/null; do
        touch -c "$IDLE_PARKED_MARKER" 2>/dev/null  # heartbeat (#925)
        if [ -z "$(pgrep -P "$shell_pid" 2>/dev/null)" ]; then
            kill -HUP "$shell_pid" 2>/dev/null
            return 0
        fi
        sleep 2
    done
}

# check_claim_active — is a check-on-done run (coordinator-watch.sh's
# execute_check) genuinely still running for this worktree right now? A
# check command's own process lives in a PANE split into this same
# window (issue #561), not this listener — so if this listener's own
# pane (index 0) exits cleanly while that check is still mid-run, tmux
# renumbers the still-alive check pane down into slot 0 the instant pane
# 0 is destroyed, and every
# pane_dead(head -1) reader in the codebase (provision-worker.sh's
# reclaim guard, has_live_window_draining_brief, check-stuck-workers.sh)
# reads that genuinely-running check command as a live worker until it
# finishes. Same claim-dir ground truth kill-worktree.sh's reap-defer
# path (issue #181) already uses for the identical "real or abandoned"
# question — a stale claim (crashed check, nothing left to ever release
# it) must not block a close forever.
mtime_epoch() {
    stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null
}

check_claim_active() {
    local stale_secs="${CHECK_CLAIM_STALE_SECS:-$((CHECK_TIMEOUT + 300))}"
    local claim mtime age
    for claim in "$STATUS"/*.check-claim; do
        [ -d "$claim" ] || continue
        mtime="$(mtime_epoch "$claim")" || continue
        age=$(( $(date +%s) - mtime ))
        [ "$age" -lt "$stale_secs" ] && return 0
    done
    return 1
}

# close_window_and_exit — a plain `exit 0` here only destroys THIS pane.
# When the worker's own pane was the only pane in its window, that was
# enough — destroying it destroyed the window too. Now that a
# check-on-done run can share this same window as a second pane (issue
# #561, execute_check() in coordinator-watch.sh splits a pane into iss-N
# rather than always opening a separate window), a check pane that has
# already exited (passed and not yet reaped, or a crashed run) is still
# in the window and survives this pane's exit — tmux just renumbers it
# down into slot 0, and the window stays open holding only that dead
# pane. It then reads as a DEAD-PANE to check-stuck-workers.sh and keeps
# counting toward MAX_TMUX_WINDOWS until something else notices it, which
# contradicts the "window will close" message both call sites below print.
# Killing the whole window explicitly (not just this pane) makes that
# promise true unconditionally, whatever else is left in it. No-op outside
# tmux (unset $TMUX_PANE — e.g. this file's own FIFO-driven test, which
# has no real tmux at all).
close_window_and_exit() {
    if [ -n "${TMUX_PANE:-}" ]; then
        local win_id
        win_id="$(tmux display-message -p -t "$TMUX_PANE" -F '#{window_id}' 2>/dev/null)"
        [ -n "$win_id" ] && tmux kill-window -t "$win_id" 2>/dev/null
    fi
    exit 0
}

run_idle_shell() {
    rm -f "$IDLE_SENTINEL" "$IDLE_SHELL_PIDFILE"
    date +%s > "$IDLE_PARKED_MARKER" 2>/dev/null || true

    poll_for_brief &
    local poll_pid=$!

    local rcfile
    rcfile=$(mktemp)
    # Unquoted heredoc: $IDLE_SENTINEL is baked in as a literal path below.
    # PROMPT_COMMAND is chained (not overwritten) so anything ~/.bashrc set
    # still runs — our check runs LAST so its INT-trap re-assert wins (see
    # __swarm_check_brief's comment).
    cat > "$rcfile" <<EOF
# poll_for_brief (background, started by run_idle_shell below) reads this
# to get the shell's PID without ever backgrounding the shell itself — see
# the PID-sourcing comment on the \`bash --rcfile\` call for why.
echo \$\$ > "$IDLE_SHELL_PIDFILE"

[ -r ~/.bashrc ] && source ~/.bashrc

__swarm_check_brief() {
    # Re-assert the double-Ctrl-C trap every prompt: some ~/.bashrc hook
    # stacks (observed with a bash-preexec/atuin setup, exact culprit
    # rc-dependent) clear user INT traps before the first prompt draws.
    # This hook runs LAST in the PROMPT_COMMAND chain, so it wins over
    # whatever earlier hooks did to the trap this cycle.
    trap __swarm_on_int INT
    if [ -f "$IDLE_SENTINEL" ]; then
        rm -f "$IDLE_SENTINEL"
        echo
        echo "[new brief detected — launching claude]"
        sleep 1
        exit 0
    fi
}
PROMPT_COMMAND="\${PROMPT_COMMAND:+\$PROMPT_COMMAND; }__swarm_check_brief"

# Operator-facing close affordance: plain \`exit\` deliberately respawns the
# idle shell (the slot must survive stray exits), so this is the one way to
# end the listener from inside the pane. Touches CLOSE_SENTINEL, which
# run_idle_shell checks the moment this shell exits.
close-worker() {
    touch "$CLOSE_SENTINEL"
    echo "[close requested — ending listener]"
    exit 0
}

# Double-Ctrl-C close (pre-#43 muscle memory): interactive bash runs INT
# traps at the readline prompt, so two Ctrl-C within 2s close the worker
# via the same sentinel as close-worker. A lone Ctrl-C just prints the
# hint. While a foreground command is running, Ctrl-C still goes to that
# command as usual — this only fires once bash is back in control.
__swarm_int_last=-10
__swarm_on_int() {
    if [ \$((SECONDS - __swarm_int_last)) -le 2 ]; then
        touch "$CLOSE_SENTINEL"
        echo
        echo "[double ctrl-c — ending listener]"
        exit 0
    fi
    __swarm_int_last=\$SECONDS
    echo
    echo "(ctrl-c again within 2s to close this worker window)"
}
trap __swarm_on_int INT
EOF

    IDLE_RESPAWNS=$((IDLE_RESPAWNS + 1))
    local spawned=$SECONDS

    echo ""
    echo "[$(date +%T)] Queue empty — dropping to interactive shell in $WT_LABEL/. Polling continues in the background."
    echo "               (a plain 'exit' respawns this shell — close the worker with Ctrl-D twice, Ctrl-C twice, or 'close-worker')"
    if [ -n "$HANDBACK_PR" ]; then
        local url
        url="$(pr_url "$HANDBACK_PR")"
        echo "               Waiting on: your merge decision for PR #$HANDBACK_PR${url:+ — $url}"
    fi
    # Run in the FOREGROUND, not backgrounded: this script runs with `set -m`
    # (issue #529's pgid isolation, near the top of the file), and under
    # active job control, backgrounding a command puts it in a NEW process
    # group without handing it the controlling terminal — an interactive
    # shell that doesn't own the terminal immediately stops itself
    # (SIGTTIN-style) the moment it tries to read a keystroke, which would
    # freeze this pane for the operator and leave it unresponsive even to
    # poll_for_brief's own SIGHUP (a stopped process doesn't act on signals
    # until resumed). That's why poll_for_brief can't just take `$!` as a
    # parameter here (issue #589 self-review, first draft of this PR) — it
    # instead reads the shell's own PID back from IDLE_SHELL_PIDFILE, which
    # the rcfile writes as its first line, letting this run normally in the
    # foreground the whole time.
    bash --rcfile "$rcfile" -i
    local lifetime=$((SECONDS - spawned))

    # poll_for_brief first: it heartbeats the marker, so killing it after the rm could resurrect it.
    kill "$poll_pid" 2>/dev/null
    wait "$poll_pid" 2>/dev/null
    rm -f "$rcfile" "$IDLE_SHELL_PIDFILE" "$IDLE_PARKED_MARKER"

    # `close-worker` or the double-Ctrl-C trap ran in the idle shell: end
    # the listener process and explicitly close the whole tmux window
    # (close_window_and_exit, round 14 — a bare `exit` here would only
    # destroy this pane, not any check pane sharing the window with it).
    # The reaped-worktree guard further down exits plainly instead,
    # because kill-worktree.sh already closed the window itself from
    # outside before deleting the worktree out from under this process.
    # The worktree is deliberately left in place — it may hold unpushed or
    # untracked material; clean it up host-side with kill-worktree.sh when
    # genuinely done with it.
    if [ -f "$CLOSE_SENTINEL" ]; then
        # issue #555 self-review round 13: wait out a genuinely still-
        # running check (see check_claim_active above) before actually
        # exiting — this already-exited idle shell, not an interactive
        # one, so this just pauses the listener process itself, with the
        # pane showing the wait message.
        #
        # self-review finding on PR #566: this script has no INT/TERM
        # trap of its own at this point (the one set earlier only runs
        # inside the inner `bash --rcfile ... -i` subshell, already
        # exited by now) — an impatient Ctrl-C during this wait would hit
        # bash's default disposition and kill the process outright,
        # skipping close_window_and_exit below and leaving exactly the
        # dead-pane-survives-and-gets-renumbered window this function
        # exists to prevent. Since the only thing left to do past this
        # point either way is close the window, trap INT/TERM to just do
        # that immediately instead of waiting out the rest of the sleep.
        #
        # sleep backgrounded + waited on, not a plain foreground `sleep 5`:
        # bash only runs a trap once the command it's synchronously waiting
        # on completes, so a plain foreground sleep would swallow the
        # signal for up to 5s instead of reacting to it right away. `wait`
        # on an async child returns the moment the signal arrives, letting
        # the trap run immediately instead.
        trap close_window_and_exit INT TERM
        while check_claim_active; do
            echo "[$(date +%T)] close requested, but $WT_LABEL's check-on-done is still running — waiting for it to finish before closing."
            sleep 5 & wait $!
        done
        trap - INT TERM
        rm -f "$CLOSE_SENTINEL"
        echo "[$(date +%T)] close requested: listener exiting — window will close. Worktree $WT_LABEL/ is left intact (remove later with kill-worktree.sh)."
        close_window_and_exit
    fi

    # Double-Ctrl-D close: this was already a respawned shell (not the first
    # of this parked stretch) and it exited again almost immediately —
    # operator is hammering exit/Ctrl-D to get out. The inbox guard keeps a
    # brief-arrival relaunch (which also exits the shell quickly) from ever
    # matching; with a brief pending, the main loop dispatches as normal.
    if [ "$IDLE_RESPAWNS" -ge 2 ] && [ "$lifetime" -le "$IDLE_QUICK_EXIT_SECS" ]; then
        local pending
        pending=$(find "$INBOX" -maxdepth 1 -type f -not -name '.tmp.*' 2>/dev/null | sed -n 1p)
        if [ -z "$pending" ]; then
            # Same Ctrl-C-during-the-wait guard as the close-worker branch
            # above — see that one's comment for why, including the
            # backgrounded sleep.
            trap close_window_and_exit INT TERM
            while check_claim_active; do
                echo "[$(date +%T)] double exit requested, but $WT_LABEL's check-on-done is still running — waiting for it to finish before closing."
                sleep 5 & wait $!
            done
            trap - INT TERM
            echo "[$(date +%T)] double exit: listener exiting — window will close. Worktree $WT_LABEL/ is left intact (remove later with kill-worktree.sh)."
            close_window_and_exit
        fi
    fi
}

while true; do
    # If the worktree was reaped out from under us (e.g., the worker
    # self-deregistered after filing successor issues and deleted its
    # own worktree), the inbox dir disappears. Without this guard the
    # listener would spin forever on `find` returning nothing, leaving
    # a zombie tmux window. Exit cleanly so the window closes.
    if [ ! -d "$INBOX" ] || [ ! -d "$PWD" ]; then
        echo "[$(date +%T)] Worktree $WT_LABEL appears reaped (inbox or cwd missing). Listener exiting cleanly."
        exit 0
    fi

    reap_stale_processing_entries

    if claim_next_task; then
        echo "[$(date +%T)] Task received! id=$TASK_ID brief=$TASK_PATH$([ "$IS_LEGACY" = "1" ] && echo " (v1 legacy)")"
        IDLE_RESPAWNS=0   # new parked stretch after this task — see IDLE_QUICK_EXIT_SECS
        HANDBACK_PR=""

        TASK=$(cat "$TASK_PATH")

        # Echo the task brief so anyone attached can see what the worker is
        # actually working on. Truncate at 40 lines; full text always lives
        # in the processing/done file regardless.
        echo "--- Task brief (first 40 lines) ---"
        printf '%s\n' "$TASK" | sed -n '1,40p'
        TASK_LINES=$(printf '%s\n' "$TASK" | wc -l)
        if [ "$TASK_LINES" -gt 40 ]; then
            echo "... [truncated; $TASK_LINES total lines] ..."
        fi
        echo "------------------------------------"

        echo "[$(date +%T)] Executing task..."
        STARTED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        STARTED_EPOCH=$(date +%s)
        # issue #494: remember where the worktree started so the acceptance
        # check can be skipped when the session changed nothing.
        TASK_START_HEAD="$(git rev-parse HEAD 2>/dev/null || true)"
        CHECK_SKIPPED=""
        [ "$IS_LEGACY" = "1" ] || record_selfheal_claim "$TASK_ID"

        # Worker system prompt: prompts/worker.md (the universal worker
        # conventions — summary block, decision framing, NBA hint, PR risk
        # rating, refresh-from-master, tiered self-merge). Delivered as a
        # system prompt to both agents for stronger adherence than when it
        # was concatenated into the user message in earlier versions:
        #   - claude: --append-system-prompt-file <path> — the file path
        #     goes on argv, never its content (issue #415; a plain
        #     --append-system-prompt "$(cat worker.md)" put the entire
        #     worker-conventions text, keywords and all, into this process's
        #     argv, where any substring-matching process search inside the
        #     sandbox could match the worker's own process)
        #   - gemini: GEMINI_SYSTEM_MD=<path> env var (per gemini-cli docs;
        #     already file-based, no argv exposure)
        #   - codex: prepend worker.md to the task prompt (codex CLI does not
        #     expose an append-system-prompt flag)
        refresh_stale_runner_checkout
        # WORKER_PROMPT_FILE (issue #510): swap the system prompt per swarm,
        # e.g. WORKER_PROMPT_FILE=worker-bare.md in <project>/.swarm/.env.
        # Relative names resolve under $LLM_SWARM_DIR/prompts/ (mounted
        # into the sandbox); absolute paths are used as-is. Unset = worker.md.
        case "${WORKER_PROMPT_FILE:-}" in
            "")  WORKER_MD="${LLM_SWARM_DIR:-}/prompts/worker.md" ;;
            /*)  WORKER_MD="$WORKER_PROMPT_FILE" ;;
            *)   WORKER_MD="${LLM_SWARM_DIR:-}/prompts/$WORKER_PROMPT_FILE" ;;
        esac
        WORKER_SYSTEM_PROMPT_OPTS=()
        WORKER_SYSTEM_PROMPT_ENV=()
        CODEX_PREFIX=""
        if [ -n "${LLM_SWARM_DIR:-}" ] && [ -r "$WORKER_MD" ]; then
            case "$AGENT" in
                claude) WORKER_SYSTEM_PROMPT_OPTS=(--append-system-prompt-file "$WORKER_MD") ;;
                gemini) WORKER_SYSTEM_PROMPT_ENV=(env "GEMINI_SYSTEM_MD=$WORKER_MD") ;;
                codex|agy) CODEX_PREFIX="$(cat "$WORKER_MD")" ;;
            esac
        else
            case "$AGENT" in
                claude|gemini|codex|agy)
                    echo "WARN: worker system prompt not found at $WORKER_MD (WORKER_PROMPT_FILE=${WORKER_PROMPT_FILE:-unset}) — worker conventions will NOT be injected as system prompt." >&2
                    echo "      Expected LLM_SWARM_DIR to be set and the file readable. Briefs will lack the universal conventions." >&2
                    ;;
            esac
        fi

        # Dispatch agent
        # Default: interactive — agent runs the seeded prompt, prints tool
        # calls + final answer, then drops to its REPL so an attached user
        # can answer follow-up questions. The listener loop is blocked here
        # until the agent exits (/quit or Ctrl-D).
        #
        # WORKER_HEADLESS=1: revert to print-and-exit semantics. Used by the
        # e2e test path (which has no human attached) and any automation.
        # `-p` also skips claude's "Trust this folder?" dialog by design.
        dispatch_agent "$TASK"
        RC=$DISPATCH_RC

        # Acceptance check + retry-once-with-failure-context (v2 only).
        # On check failure, re-dispatch the agent ONCE with the check's
        # failure output injected into the prompt, then re-run the check —
        # ringer's retry concept (see docs/ringer-adoptions.md #5). Kill
        # switch: WORKER_CHECK_RETRY=0. Failure context goes BEFORE the
        # original brief so the final instruction the agent reads is the
        # task itself.
        RETRIED=false
        if [ "$IS_LEGACY" != "1" ]; then
            resolve_check_cmd
            # issue #579: reuse coordinator-watch.sh's check-on-done result
            # for this task_id/commit instead of running a second, redundant
            # $CHECK_CMD in this worktree — see try_reuse_check_on_done()'s
            # own header and the "Executed acceptance checks" section above.
            if [ -n "$CHECK_CMD" ] && no_change_since_start; then
                # issue #494: clean tree, same HEAD as at task start — nothing
                # for the check to verify, and a full suite can take minutes.
                CHECK_EXIT=""
                CHECK_TAIL=""
                CHECK_SKIPPED="skipped_no_change"
                echo "[$(date +%T)] Acceptance check SKIPPED (skipped_no_change): worker changed nothing (clean tree, HEAD ${TASK_START_HEAD:0:12} unchanged). Would have run: $CHECK_CMD"
            elif [ -z "$CHECK_CMD" ] || ! try_reuse_check_on_done; then
                run_check_claimed
            fi
            if [ -n "$CHECK_EXIT" ] && [ "$CHECK_EXIT" -ne 0 ] && [ "$CHECK_RETRY" = "1" ] && [ "$CHECK_QUEUE_EXPIRED" != 1 ] && [ -z "${LAUNCH_BLOCKED:-}" ]; then
                echo "[$(date +%T)] Check failed — retrying once with failure output injected."
                mv "$DONE/${TASK_ID}.check.log" "$DONE/${TASK_ID}.check.attempt1.log" 2>/dev/null || true
                # issue #1301: fresh marker (mtime = now) the watcher's deliver loop
                # reads to tell "retry session started after my /quit" from an
                # ignored /quit. Needed because the attempt1 log can be missing
                # (nothing to mv) or carry an old mtime (mv keeps it).
                : > "$DONE/${TASK_ID}.check.retry-started" 2>/dev/null || true

                # issue #468 self-review finding: a provisional outcome record
                # task-done.sh already wrote for attempt 1 (most commonly an
                # honest err — the worker believed it failed) must not leak
                # into write_outcome()'s reconciliation of attempt 2. Left in
                # place, the honest-err guard above would honor attempt 1's
                # belief forever, even after the retry fixes the problem and
                # the check goes on to pass — permanently misrecording a
                # successful retry as err. Archive it (never delete outright —
                # it's real signal about what attempt 1 believed, kept for
                # audit) so (a) the guard only ever sees the LATEST attempt's
                # declaration, and (b) task-done.sh's duplicate-suppression
                # doesn't block attempt 2 from calling it again fresh.
                for stale in "$DONE/${TASK_ID}.ok.json" "$DONE/${TASK_ID}.err.json"; do
                    [ -e "$stale" ] && mv "$stale" "${stale%.json}.attempt1.json" 2>/dev/null || true
                done

                if check_timed_out "$CHECK_EXIT"; then
                    RETRY_HEAD="## Retry — previous attempt's acceptance check timed out

The acceptance check \`$CHECK_CMD\` TIMED OUT (exit $CHECK_EXIT) before it
finished. This is NOT a test failure: no test was shown to be red, and the host
may simply have been busy. Do not change code just to make it pass. Re-run the
check yourself, and fix only what it actually reports. Last lines of its output:"
                else
                    RETRY_HEAD="## Retry — previous attempt failed the acceptance check

A previous attempt at the task below did not pass its acceptance check.
The check command \`$CHECK_CMD\` exited $CHECK_EXIT. Last lines of its
output:"
                fi
                RETRY_TASK="$RETRY_HEAD

\`\`\`
$CHECK_TAIL
\`\`\`

Diagnose what is wrong, fix it, and make sure the check passes this time.
The original task follows.

---

$TASK"
                RETRIED=true
                dispatch_agent "$RETRY_TASK"
                RC=$DISPATCH_RC
                run_check_claimed
            fi
        fi

        FINISHED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        DURATION=$(( $(date +%s) - STARTED_EPOCH ))

        # Move brief into the appropriate archive location, then write outcome.
        #
        # issue #451: for a v2 task, the worker itself may already have
        # called scripts/task-done.sh as its mandatory last step (see
        # prompts/worker.md § "Task completion") — the common case for an
        # interactive dispatch, since this loop only reaches this point
        # once the agent process actually exits, which for a default
        # (non-headless) claude session means a human/agent typed /quit,
        # something that may never happen on its own. That write is
        # PROVISIONAL, not final — it landed BEFORE the executed check
        # above even ran, so write_outcome() below still runs
        # UNCONDITIONALLY: it is the only place the check result (and the
        # #287 minimum-interaction floor, and the eval-log row) actually
        # gets applied, and it reconciles/corrects task-done.sh's guess
        # rather than leaving it as final (see write_outcome's own stale-
        # record cleanup). The mv here tolerates task-done.sh having
        # already moved the brief into $DONE.
        BRIEF_REF=""
        if [ "$IS_LEGACY" = "1" ]; then
            mv "$TASK_PATH" ".agent-task-last.md"
            TASK_OUTCOME="ok"
            [ "$RC" -ne 0 ] && TASK_OUTCOME="err"
            BRIEF_REF=".agent-task-last.md"
        else
            mv "$TASK_PATH" "$DONE/$(basename "$TASK_PATH")" 2>/dev/null || true
            write_outcome "$RC" "$STARTED" "$FINISHED" "$DURATION"
            BRIEF_REF="$DONE/$(basename "$TASK_PATH")"
        fi

        print_completion_block "$RC" "$DURATION" "$TASK_OUTCOME" "$IS_LEGACY" "$BRIEF_REF"

        # Loop straight back to claim_next_task rather than falling through
        # to the idle branch below — if more briefs are already queued,
        # drain them in order before handing the pane to the operator.
        continue
    fi

    # Queue empty. Headless (automation, e2e tests) keeps the original
    # silent poll — no operator to hand the pane to, and `bash -i` needs a
    # real tty. Interactive mode drops to a real shell (see run_idle_shell).
    if [ "$HEADLESS" = "1" ]; then
        sleep 2
    else
        run_idle_shell
    fi
done
