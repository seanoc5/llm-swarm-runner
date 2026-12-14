#!/usr/bin/env bash
#
# llm-start.sh - Bootstrap the multi-agent tmux session
#
# This script creates a dedicated tmux session for the current project,
# spawns the coordinator agent (claude by default; gemini or codex if
# COORDINATOR_CMD selects one) in the first window, and issues its initial
# startup command.
#
# Optional flags (env vars):
#   COORDINATOR_CMD={claude,gemini,codex,agy}   Default: claude
#   COORDINATOR_MODEL=<id>            Per-coordinator default; see below
#   COORDINATOR_VERBOSE=1             Stay interactive in coordinator pane
#   WATCH=1                           Spawn coordinator-watch.sh as a pane in
#                                     the util window (default: on; carries
#                                     POST_OUTCOMES, OUTCOME_HOOK,
#                                     DEBOUNCE_SECS, etc. from caller env).
#                                     Set WATCH=0 to disable.
#   STATUS=1                          Spawn gh-status-bar.sh in a 'status'
#                                     tmux window — updates the session's
#                                     status-right with live open-issue/
#                                     open-PR/closed-today counts. Carries
#                                     STATUS_INTERVAL, STATUS_LENGTH,
#                                     STATUS_FORMAT, GH_TIMEOUT.
#   NON_INTERACTIVE=1                 Don't auto-attach to the session
set -euo pipefail

# Configuration
# Self-locate so the sandbox tree works from any clone path (not tied to
# /opt/work/sysadmin/...). LLM_SWARM_DIR overrides if you want to point at
# a different install while running this script from elsewhere.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Prefer this checkout over an ambient LLM_SWARM_DIR (e.g. ~/.bashrc pointing
# at master) so invoking a trial worktree's llm-start.sh runs that worktree's
# scripts/prompts. Set LLM_SWARM_DIR_FORCE=1 to override.
if [ "${LLM_SWARM_DIR_FORCE:-0}" != "1" ] && [ -n "${LLM_SWARM_DIR:-}" ] && [ "$LLM_SWARM_DIR" != "$SCRIPT_DIR" ]; then
    echo "NOTE: using this checkout ($SCRIPT_DIR) instead of env LLM_SWARM_DIR=$LLM_SWARM_DIR" >&2
    LLM_SWARM_DIR="$SCRIPT_DIR"
else
    LLM_SWARM_DIR="${LLM_SWARM_DIR:-$SCRIPT_DIR}"
fi

SESSION_NAME="llm-$(basename "$PWD")"
SYSTEM_PROMPT_FILE="$LLM_SWARM_DIR/prompts/coordinator.md"
# Matches install-tmux-binding.sh's own default — same file, same override.
TMUX_CONF="${TMUX_CONF:-$HOME/.tmux.conf}"

# Per-repo tmux socket isolates swarm sessions from the user's default tmux
# server. Different `-L name` = different tmux server = independent
# resurrect/continuum state. Without this, swarm sessions land on the default
# socket alongside `main`, and tmux-continuum on the default socket
# auto-restores all of them on next server start — clobbering `main` as the
# expected attach target.
#
# Resurrect state for the swarm lives inside the repo (.swarm/tmux-resurrect/),
# so save/restore is genuinely per-project. tmux-continuum is left disabled on
# the swarm server; rely on manual prefix+Ctrl-s / prefix+Ctrl-r when desired.
SWARM_SOCKET="swarm-$(basename "$PWD")"
SWARM_RESURRECT_DIR="$PWD/.swarm/tmux-resurrect"

# Shadow `tmux` for the lifetime of this script so every tmux call below
# routes to the swarm socket. Commands sent into panes (via send-keys) run in
# child shells that don't see this function — but those shells already have
# $TMUX set by the swarm server, so their bare `tmux` invocations hit the
# right server automatically.
tmux() { command tmux -L "$SWARM_SOCKET" "$@"; }

# --- Help / usage ----------------------------------------------------------

usage() {
    cat <<EOF
llm-start.sh — Bootstrap a multi-agent tmux coordinator session

USAGE
    llm-start.sh [FLAGS] [PROMPT]

ARGUMENTS
    PROMPT          Initial prompt for the coordinator
                    (default: "Execute the Initial Startup Checklist.")
                    Only sent on a fresh/idle/dead coordinator. A bare
                    re-run (no PROMPT) against an already-live coordinator
                    just attaches — pass PROMPT explicitly to reprompt it.

FLAGS
    -h, --help                       Show this help and exit
        --restart                    Replace live coordinator + watcher (keeps util bash & workers)
    -w, --watch                      Spawn coordinator-watch.sh   (= WATCH=1)
    -y, --yolo                       Opinionated automation bundle (see below)
        --status                     Spawn gh-status-bar window   (= STATUS=1)
        --max-workers N              Concurrent worker tmux windows
        --max-windows N              Total session window cap (HARD)
        --target-available N         AVAILABLE backlog target
        --include-others             Claim others' tickets        (= INCLUDE_ASSIGNED_TO_OTHERS=1)
        --owner-labels L1,L2         Comma-sep labels meaning "human-owned"

YOLO BUNDLE
    --yolo sets, only when not already set: WATCH=1 STATUS=1 MAX_WORKERS=5
    INCLUDE_ASSIGNED_TO_OTHERS=1 DEBOUNCE_SECS=15.
    Explicit flags and shell env still win, so 'MAX_WORKERS=8 ./llm-start.sh
    --yolo' gives 8 workers. MAX_TMUX_WINDOWS stays at 10 — the runaway
    brake is never disabled by yolo.

ENV VARS  (precedence: flag > shell env > <project>/.swarm/.env > <sandbox>/.env
           > <sandbox>/.env.example)

  Coordinator
    COORDINATOR_CMD              claude    claude | gemini | codex | agy
    COORDINATOR_MODEL            (varies)  per-coordinator default
    COORDINATOR_VERBOSE          0         gemini -i instead of -p
    COORDINATOR_HEADLESS         0         1 = claude -p (exits after each prompt)
    COORD_MODE                   resident  split = launch only the conversation session (docs/split-coordinator.md)
    COORDINATOR_USE_API_KEY      0         keep ANTHROPIC_API_KEY (bills API)

  Caps & filters  [also loadable from <project>/.swarm/.env]
    MAX_WORKERS                  5         concurrent worker tmux windows
    MAX_TMUX_WINDOWS             10        total session window cap (HARD)
    HOST_MAX_WORKERS             8         running worker containers, ALL swarms on host (HARD)
    TARGET_AVAILABLE             10        AVAILABLE backlog target
    OWNER_LABELS                 (empty)   comma-sep labels = "human-owned"
    INCLUDE_ASSIGNED_TO_OTHERS   0         1 = claim others' tickets

  Watcher (on by default)
    WATCH                        1         spawn coordinator-watch.sh as a pane
                                            in the util window; 0 disables
    DEBOUNCE_SECS                30        wake coalescing window
    POLL_SECS                    2         poll-mode latency
    POST_OUTCOMES                0         run sweep on each outcome
    OUTCOME_HOOK                 (none)    path to per-outcome poster script

  Misc
    STATUS                       0         spawn gh-status-bar window
    NON_INTERACTIVE              0         don't auto-attach (for tests)
    COMPACT_SUBMIT_SETTLE_SECS   1         settle delay around the live-REPL
                                            reprompt's submitting Enter
                                            (shared with coordinator-watch.sh's
                                            /compact injection; issue #290/#295)

EXAMPLES
    ./llm-start.sh                              # one-shot triage, defaults
    ./llm-start.sh -w                           # one-shot + auto top-up
    ./llm-start.sh --yolo                       # unattended sprint mode
    ./llm-start.sh --max-workers 8 -w           # 8 workers, watcher on
    MAX_WORKERS=8 ./llm-start.sh --yolo         # 8 (env wins over yolo's 5)
    ./llm-start.sh "claim Radesh's tickets"     # free-text override

DOCS
    README:    $LLM_SWARM_DIR/README.md
    Overview:  $LLM_SWARM_DIR/docs/llm-swarm-runner-overview.md
EOF
}

# --- Flag parsing ----------------------------------------------------------
# Flags export immediately, beating shell env (so --max-workers 10 wins over
# MAX_WORKERS=8). The env loader (sourced after this loop) only sets unset
# vars, giving the standard precedence: flag > shell env > project .env >
# sandbox .env > sandbox .env.example.

require_value() {
    if [ -z "${2:-}" ] || [[ "${2:-}" == -* ]]; then
        echo "ERROR: $1 requires a value" >&2
        exit 1
    fi
}

YOLO=0
RESTART=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)              usage; exit 0 ;;
        --restart)              RESTART=1; shift ;;
        -w|--watch)             export WATCH=1; shift ;;
        -y|--yolo)              YOLO=1; shift ;;
        --status)               export STATUS=1; shift ;;
        --include-others)       export INCLUDE_ASSIGNED_TO_OTHERS=1; shift ;;
        --max-workers)          require_value "$1" "${2:-}"; export MAX_WORKERS="$2"; shift 2 ;;
        --max-workers=*)        export MAX_WORKERS="${1#*=}"; shift ;;
        --max-windows)          require_value "$1" "${2:-}"; export MAX_TMUX_WINDOWS="$2"; shift 2 ;;
        --max-windows=*)        export MAX_TMUX_WINDOWS="${1#*=}"; shift ;;
        --target-available)     require_value "$1" "${2:-}"; export TARGET_AVAILABLE="$2"; shift 2 ;;
        --target-available=*)   export TARGET_AVAILABLE="${1#*=}"; shift ;;
        --owner-labels)         require_value "$1" "${2:-}"; export OWNER_LABELS="$2"; shift 2 ;;
        --owner-labels=*)       export OWNER_LABELS="${1#*=}"; shift ;;
        --)                     shift; break ;;
        -*)                     echo "ERROR: unknown flag: $1 (try --help)" >&2; exit 1 ;;
        *)                      break ;;   # positional PROMPT starts here
    esac
done

# --yolo bundle: apply opinionated defaults AFTER explicit flags. The
# `:= ` form only sets when unset, so any flag/env value the user already
# supplied wins. MAX_TMUX_WINDOWS deliberately not bumped — runaway brake
# is never relaxed by yolo.
if [ "$YOLO" = "1" ]; then
    : "${WATCH:=1}";                      export WATCH
    : "${STATUS:=1}";                     export STATUS
    : "${MAX_WORKERS:=5}";                export MAX_WORKERS
    : "${INCLUDE_ASSIGNED_TO_OTHERS:=1}"; export INCLUDE_ASSIGNED_TO_OTHERS
    : "${DEBOUNCE_SECS:=15}";             export DEBOUNCE_SECS
fi

#
# issue #593: PROMPT_EXPLICIT distinguishes "operator passed a prompt" from
# "no positional arg, default filled in" — the live-REPL reprompt path below
# needs this so a bare re-run against an already-live coordinator doesn't
# silently resend the startup-checklist default (which looked, from the
# pane, like the coordinator had woken up on its own).
PROMPT_EXPLICIT=0
[ -n "${1:-}" ] && PROMPT_EXPLICIT=1
INITIAL_PROMPT="${1:-Execute the Initial Startup Checklist.}"

# Load <project>/.swarm/.env, <sandbox>/.env, then <sandbox>/.env.example.
# Vars set above by flags or yolo (or by the caller's shell env) survive — the
# loader only fills in still-unset vars. Final precedence:
#   flag > shell env > <project>/.swarm/.env > <sandbox>/.env
#        > <sandbox>/.env.example
# COORD_MODE is read from <project>/.swarm/.env only (#767): the caller's value is
# remembered here just to warn about it below, then ignored.
_caller_coord_mode="${COORD_MODE:-}"
# Remember which coordinator backend knobs the caller explicitly exported in
# their shell env (vs loaded from .swarm/.env / .env.example). Only caller-
# supplied values get baked into the tmux session env (TMUX_ENV_OPTS) so:
#   - CLI launches (`COORDINATOR_CMD=agy ./llm-start.sh`) survive watcher wakes
#     and bare follow-up `./llm-start.sh "prompt"` runs without falling back to
#     claude.
#   - `.swarm/.env` stays the live source of truth when configured there (no
#     stale tmux session env shadowing edits or symlink flips).
_CALLER_COORD_KEYS=""
for _v in COORDINATOR_CMD COORDINATOR_MODEL COORDINATOR_HEADLESS COORDINATOR_VERBOSE; do
    [ -n "${!_v:-}" ] && _CALLER_COORD_KEYS+=" $_v "
done
unset _v
# shellcheck source=scripts/_load-env.sh
. "$LLM_SWARM_DIR/scripts/_load-env.sh" "$PWD"

# --- COORD_MODE (issue #767, ADR 0006) ----------------------------------------
# One source of truth: COORD_MODE in <project>/.swarm/.env, read straight from the
# file on every run (a wake is a fresh run, so it follows an edit at once). The
# caller's env and the tmux session env are ignored for this one setting.
# resident (default): one coordinator session does everything, as before.
# split: this script launches only the conversation session, with the chat
# prompt; nothing is ever typed into it (work runs do triage and dispatch).
# shellcheck source=scripts/_coord-split.sh
. "$LLM_SWARM_DIR/scripts/_coord-split.sh"
. "$LLM_SWARM_DIR/scripts/_coord-layout.sh"
_file_coord_mode="$(coord_mode_raw "$PWD")"
case "$_file_coord_mode" in
    ""|resident|split) ;;
    *) echo "ERROR: COORD_MODE must be resident or split (got '$_file_coord_mode' in $PWD/.swarm/.env)." >&2; exit 2 ;;
esac
COORD_MODE="$(coord_mode "$PWD")"
if [ -n "$_caller_coord_mode" ] && [ "$_caller_coord_mode" != "$COORD_MODE" ]; then
    echo "WARN: ignoring COORD_MODE=$_caller_coord_mode from the environment; $PWD/.swarm/.env says ${_file_coord_mode:-nothing} (so $COORD_MODE). Edit that file to change the mode." >&2
fi
if [ "$COORD_MODE" = "split" ] && [ "$PROMPT_EXPLICIT" = "0" ]; then
    INITIAL_PROMPT="Read .swarm/needs-you.md and .swarm/operator-notes.md, tell me in two sentences what needs me, then wait for my questions."
fi

# --- Legacy flat-worktree detection (issue #271) ----------------------------
# SWARM_WORKTREE_GROUPING flipped its shipped default to `project` in #271.
# A host upgrading onto that default (or a project that already set it) can
# still have worktrees sitting in the old flat layout (<parent>/wt-issue-N)
# from before the flip — swarm_worktree_dir()/swarm_worktree_parent()
# (scripts/_load-env.sh) only ever look at the *current* grouping, so those
# worktrees become invisible to discovery, reap, and the watcher: unmanaged,
# and easy to forget about entirely. This is exactly the failure mode #271's
# real incident (minti9, 2026-08-12) turned on — a stale/orphaned worktree
# nobody was watching for. Migration stays manual (out of scope for #271);
# this is the loud, non-fatal detection half of that trade.
#
# Detection mirrors provision-worker.sh's existing gitdir-mismatch guard: a
# candidate <parent>/wt-issue-* path counts as "legacy flat" only if its
# common gitdir actually resolves back to this project's .git (a same-named
# worktree belonging to an unrelated sibling repo at the same parent dir is
# not this project's problem to report).
warn_legacy_flat_worktrees() {
    local project_dir="$1" parent expected_common wt existing_common
    parent="$(dirname "$project_dir")"
    expected_common="$(cd "$project_dir" && realpath "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null)" || return 0
    [ -n "$expected_common" ] || return 0

    local -a legacy=()
    for wt in "$parent"/wt-issue-*; do
        [ -d "$wt" ] || continue
        existing_common="$(git -C "$wt" rev-parse --git-common-dir 2>/dev/null || true)"
        [ -n "$existing_common" ] || continue
        existing_common="$(cd "$wt" && realpath "$existing_common" 2>/dev/null || true)"
        [ "$existing_common" = "$expected_common" ] && legacy+=("$wt")
    done

    if [ "${#legacy[@]}" -gt 0 ]; then
        echo "WARN: found ${#legacy[@]} legacy flat worktree(s) — unmanaged under project grouping; finish them out or \`git worktree move\` them:" >&2
        printf '  %s\n' "${legacy[@]}" >&2
    fi
}

if [ "${SWARM_WORKTREE_GROUPING:-}" = "project" ]; then
    warn_legacy_flat_worktrees "$PWD"
fi

# --- Stranded worktree brief detection (issue #376) -------------------------
# A tmux session restart (server reboot, `tmux kill-server`, etc.) leaves
# worker worktrees on disk with their branch/queue state intact but with no
# corresponding `iss-N` window — a brief still sitting in
# `.swarm/tasks/{inbox,processing}/` for that worktree then has no listener
# left to drain it, and sits invisible indefinitely. kill-worktree.sh's
# salvage-on-reap path (issue #317) doesn't help here: it only fires when a
# worktree is actually reaped, and a session restart never reaps anything.
# Real incident, 2026-09-08: a 2026-09-05 session restart stranded a queued
# BLOCK-fix brief in wt-issue-271's inbox/ for 3 days, and a claimed-but-dead
# brief in wt-issue-298's processing/, with nothing surfacing either.
#
# Detection only (this issue's scope) — never auto-respawn or auto-deliver;
# the coordinator decides re-provision vs. archive (a stranded brief may be
# moot, e.g. its PR already merged while the session was down). See
# prompts/coordinator.md's "Stranded worktree briefs" subsection.
#
# Uses swarm_own_worktree_dirs (scripts/_load-env.sh, sourced above) rather
# than a hardcoded `../wt-issue-*` glob — that pattern was PR #356's BLOCK
# verdict (issue #357: a flat-grouping glob silently matches a same-numbered
# worktree belonging to a different project's swarm at the same parent dir).
# swarm_own_worktree_dirs is immune to that regardless of
# SWARM_WORKTREE_GROUPING, so this check needs no grouping gate of its own
# (unlike warn_legacy_flat_worktrees above).
#
# Live-window check runs BEFORE this script's own session-existence check
# further below, on purpose: if no swarm session exists yet at all (the
# exact restart scenario), `tmux list-windows` fails harmlessly (2>/dev/null
# → empty), which correctly treats every worktree with a queued brief as
# stranded rather than skipping the check.
warn_stranded_worktree_briefs() {
    local project_dir="$1" session_name="$2"
    local -A live=()
    local w wt issue inbox_n proc_n

    while IFS= read -r w; do
        [ -n "$w" ] || continue
        live["$w"]=1
    done < <(tmux list-windows -t "$session_name" -F '#W' 2>/dev/null || true)

    while IFS= read -r wt; do
        [ -n "$wt" ] || continue
        issue="$(basename "$wt" | sed -n 's/^wt-issue-\([0-9][0-9]*\)$/\1/p')"
        [ -n "$issue" ] || continue
        [ -n "${live[iss-$issue]:-}" ] && continue

        inbox_n=0
        proc_n=0
        [ -d "$wt/.swarm/tasks/inbox" ] && inbox_n="$(find "$wt/.swarm/tasks/inbox" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')"
        [ -d "$wt/.swarm/tasks/processing" ] && proc_n="$(find "$wt/.swarm/tasks/processing" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')"

        # A reap-grace worktree (kill-worktree.sh --grace) has no window by
        # design and its queue was salvaged when the grace began, so a brief
        # here arrived later — still stranded, but say when it gets reaped.
        local grace_note="" grace_marker="$project_dir/.swarm/reap-deferred/iss-$issue"
        if [ -f "$grace_marker" ]; then
            grace_note=" (in reap grace until $(sed -n 's/^until_utc=//p' "$grace_marker" | sed -n 1p) — salvaged then, see $grace_marker)"
        fi
        if [ "${inbox_n:-0}" -gt 0 ] || [ "${proc_n:-0}" -gt 0 ]; then
            echo "WARN: stranded worktree wt-issue-$issue — no live iss-$issue window; undelivered brief(s) queued (inbox=$inbox_n processing=$proc_n)$grace_note — re-provision or archive, see prompts/coordinator.md \"Stranded worktree briefs\"" >&2
        fi
    done < <(swarm_own_worktree_dirs "$project_dir")
}

warn_stranded_worktree_briefs "$PWD" "$SESSION_NAME"

# When re-entering an already-running swarm session from outside tmux (e.g. a
# bare `./llm-start.sh "prompt"` after starting with `COORDINATOR_CMD=agy
# ./llm-start.sh`), inherit coordinator backend settings stored in the live
# session env unless the caller or <project>/.swarm/.env explicitly set them.
# Precedence: caller env > <project>/.swarm/.env > live session env > default.
if tmux has-session -t "$SESSION_NAME" 2>/dev/null; then
    for _v in COORDINATOR_CMD COORDINATOR_MODEL COORDINATOR_HEADLESS COORDINATOR_VERBOSE; do
        [[ "$_CALLER_COORD_KEYS" == *" $_v "* ]] && continue
        if [ -f "$PWD/.swarm/.env" ] && grep -qE "^[[:space:]]*(export[[:space:]]+)?$_v=" "$PWD/.swarm/.env" 2>/dev/null; then
            continue
        fi
        _line="$(tmux show-environment -t "$SESSION_NAME" "$_v" 2>/dev/null || true)"
        case "$_line" in
            "$_v="*)
                export "$_v=${_line#"$_v="}"
                ;;
        esac
    done
    unset _v _line
fi

# Allow overriding the coordinator command and model
COORD_CMD="${COORDINATOR_CMD:-claude}"
case "$COORD_CMD" in
    claude|gemini|codex|agy) ;;
    *) echo "ERROR: unsupported COORDINATOR_CMD: $COORD_CMD" >&2; exit 1 ;;
esac
# Default model depends on which coordinator is running:
#   claude → 'opus', the Claude CLI alias for the newest Opus model
#     (claude-opus-5-5 with a 1M context as of 2026-10-05). The alias
#     auto-upgrades when Anthropic ships the next Opus; pin a full id
#     (e.g. COORDINATOR_MODEL=claude-opus-5-5) to freeze it. We use 'opus'
#     rather than 'default' because 'default' follows Anthropic's
#     per-account recommendation, which need not stay an Opus model.
#     Older '[1m]'-suffixed ids like 'claude-opus-4-7[1m]' still work as
#     overrides; single-quote them at the shell to suppress glob expansion.
#   gemini → gemini-2.5-flash (stable). gemini-3-flash-preview returns
#     INVALID_ARGUMENT on multi-step tool sequences (which is the
#     coordinator's whole job), so it's not a viable default.
#   codex → CLI-configured default. Set COORDINATOR_MODEL to pin one.
# Override either via COORDINATOR_MODEL=<id>.
case "$COORD_CMD" in
    claude) COORD_MODEL_DEFAULT='opus' ;;
    gemini) COORD_MODEL_DEFAULT='gemini-2.5-flash' ;;
    codex|agy) COORD_MODEL_DEFAULT='' ;;
esac
COORD_MODEL="${COORDINATOR_MODEL:-$COORD_MODEL_DEFAULT}"

# Auto-discover GEMINI_API_KEY when running legacy gemini CLI (or agy with
# AGY_USE_API_KEY=1 / no host OAuth token). Antigravity (agy) uses host OAuth
# (~/.gemini/antigravity-cli/antigravity-oauth-token) by default and must not
# fall back to pay-as-you-go GEMINI_API_KEY when OAuth is present.
GEMINI_ENV_SOURCED=""
_AGY_OAUTH_TOKEN="$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
_NEEDS_GEMINI_API_KEY=0
if [ "$COORD_CMD" = "gemini" ] || [ "${WORKER_CMD:-}" = "gemini" ]; then
    _NEEDS_GEMINI_API_KEY=1
elif { [ "$COORD_CMD" = "agy" ] || [ "${WORKER_CMD:-}" = "agy" ]; } \
     && { [ "${AGY_USE_API_KEY:-0}" = "1" ] || [ ! -r "$_AGY_OAUTH_TOKEN" ]; }; then
    _NEEDS_GEMINI_API_KEY=1
fi
if [ "$_NEEDS_GEMINI_API_KEY" = "1" ] && [ -z "${GEMINI_API_KEY:-}" ]; then
    _env_candidates=(
        "$PWD/.env"
        "$HOME/.gemini/.env"
        "$LLM_SWARM_DIR/.env"
        "/opt/work/sysadmin/.env"
    )
    if [ -n "${LLM_ENV_FILES:-}" ]; then
        IFS=':' read -ra _extra_envs <<< "$LLM_ENV_FILES"
        _env_candidates+=("${_extra_envs[@]}")
    fi
    for _candidate in "${_env_candidates[@]}"; do
        if [ -f "$_candidate" ] && grep -q '^GEMINI_API_KEY=' "$_candidate" 2>/dev/null; then
            set -a
            # shellcheck source=/dev/null
            . "$_candidate"
            set +a
            if [ -n "${GEMINI_API_KEY:-}" ]; then
                GEMINI_ENV_SOURCED="$_candidate"
                break
            fi
        fi
    done
    if [ -z "${GEMINI_API_KEY:-}" ]; then
        if { [ "$COORD_CMD" = "agy" ] || [ "${WORKER_CMD:-}" = "agy" ]; } && [ "${AGY_USE_API_KEY:-0}" != "1" ]; then
            echo "WARN: Antigravity OAuth token not found at $_AGY_OAUTH_TOKEN (and GEMINI_API_KEY unset)." >&2
            echo "      Run 'agy login' to authenticate with OAuth (default), or set AGY_USE_API_KEY=1 + GEMINI_API_KEY." >&2
        else
            echo "WARN: GEMINI_API_KEY not in env and not found in any of:" >&2
            printf '      %s\n' "${_env_candidates[@]}" >&2
            echo "      (extend the search list via LLM_ENV_FILES=path1:path2:...)" >&2
            echo "      gemini will fail with 'specify the GEMINI_API_KEY' on launch." >&2
        fi
    fi
fi

# --- Reprompt-submit verification (issue #295) ------------------------------
# The live-REPL reprompt path below (paste-buffer + send-keys Enter) is the
# exact same injection shape issue #290 found losing the submitting Enter on
# coordinator-watch.sh's /compact injection, and issue #291 fixed there with
# a settle-then-verify-then-retry-once sequence. This file has no shared lib
# with coordinator-watch.sh, so the pieces are duplicated here rather than
# sourced — kept in sync by hand, same convention that file's own
# WORKER_COMPACT_BUSY_PATTERN already uses against AUTO_COMPACT_BUSY_PATTERN.
# Defined here (after flag parsing/--help/env loading, not at file top) so
# --help and argument errors don't pay for the EVENTS_LOG mkdir below.
#
# Append-only structured event log, same format as coordinator-watch.sh's
# EVENTS_LOG (<utc-iso8601>  <category>  k=v k=v ...) so its pane-echo
# tooling (format_event_line) can render lines this file appends too.
EVENTS_LOG="$PWD/.swarm/events.log"
mkdir -p "$(dirname "$EVENTS_LOG")" 2>/dev/null || true
log_event() {
    local cat="$1"; shift
    local ts
    ts="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    printf '%s  %-15s %s\n' "$ts" "$cat" "$*" >> "$EVENTS_LOG" 2>/dev/null || true
}

# Reused (not re-declared under a new name) so a single knob controls the
# settle delay around every paste+Enter injection in the swarm — see
# coordinator-watch.sh's COMPACT_SUBMIT_SETTLE_SECS header comment for why
# it defaults to a positive delay (issue #290: pasted text is reliably
# eaten by an immediate Enter with no settle time at all).
COMPACT_SUBMIT_SETTLE_SECS="${COMPACT_SUBMIT_SETTLE_SECS:-1}"

# issue #295: same busy-indicator anchors as coordinator-watch.sh's
# AUTO_COMPACT_BUSY_PATTERN (see that file's header comment for the
# transcript-verified forensics behind each token) — keep in sync.
COORD_BUSY_PATTERN="${COORD_BUSY_PATTERN:-\(esc to interrupt\)|Press Ctrl-C again to .xit|· ↓ [0-9.,]+k? tokens|Press up to edit queued messages|Compacting conversation}"

# reprompt_last_pane_line <tmux-target>
#
# Same technique as coordinator-watch.sh's compact_last_pane_line: echoes
# the last non-blank rendered line of <target>'s pane, ANSI-stripped and
# trimmed of common composer chrome, after excluding a persistent ctx:
# statusline. See that function's header comment for the caveats this
# inherits (an unverified guess at TUI composer framing).
#
# `-J` (issue #422 self-review finding): capture-pane WITHOUT it reports
# one output line per rendered PANE ROW, so a single long logical line
# that soft-wraps across several rows (the default WAKE_PROMPT is ~300
# chars — routinely several rows in a normal-width pane) comes back as
# several separate "lines," and a plain `tail -1` would only see the
# LAST wrapped fragment, not the composer's actual last logical line. `-J`
# rejoins tmux's own soft-wrapped rows before this function ever sees
# them, so `tail -1` below gets the true last logical line — PROVIDED the
# wrap is actually tmux's own soft-wrap (the terminal auto-wrapping raw
# unbroken output, which is what `-J` is documented to rejoin).
#
# UNVERIFIED (self-review, second round — flag for live-pane verification
# before trusting the retry-Enter path on a real long prompt): Claude
# Code's TUI is Ink-based, and Ink-style renderers commonly do their OWN
# width-aware line-wrapping client-side and emit an explicit hard newline
# at each wrap point, rather than relying on the terminal's ambient
# auto-wrap. If that's how the real composer renders a long WAKE_PROMPT,
# those are hard newlines from tmux's point of view — NOT soft-wrapped
# rows — and `-J` would not rejoin them; reprompt_retry_safe's exact-
# equality check (below) would then never match a wrapped multi-row
# prompt, and the #290/#291 eaten-first-Enter retry would keep reading a
# still-unsubmitted paste as "foreign," deferring it every retry. This is
# FAIL-SAFE, not corrupting, if wrong (coord_wake_retry_pass's bounded
# COORD_WAKE_DEFER_WARN_SECS WARN still fires and nothing is dropped or
# force-submitted) — but it's an open question this PR could not verify
# without an attached real Claude Code session. If you can check: paste a
# long (~300 char) single-line prompt into a real idle coordinator
# composer and compare `tmux capture-pane -p` against `tmux capture-pane
# -p -J` — identical output means Ink is hard-newlining (this guess is
# wrong; the fix would be comparing the whole composer body, not one
# line); different output confirms tmux soft-wrap (this guess holds).
#
# Either way, `-J` is strictly an improvement over no-`-J` here — it's
# never WRONG to rejoin actual soft-wraps, it just may not be SUFFICIENT
# on its own if Ink is also hard-newlining. Load-bearing for
# reprompt_retry_safe's content comparison below, which would otherwise
# compare a full pasted prompt against a truncated tail fragment of
# itself and never match.
reprompt_last_pane_line() {
    local target="$1" content clean
    content="$(tmux capture-pane -e -t "$target" -p -J 2>/dev/null)" || { echo ""; return 1; }
    clean="$(printf '%s\n' "$content" | LC_ALL=C sed -E 's/\x1b\[((0|1|3|4|5|7|9|22|23|24|27|29|3[0-79]|4[0-79]|9[0-7]|10[0-7]);)*2(;[0-9;]*)?m([^\x1b]|\x1b\[[349][0-9;]*m)*//g' | LC_ALL=C sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b\][^\x07]*\x07//g; s/\x1b[()][AB012]//g; s/\r/\n/g; s/\xc2\xa0/ /g')"
    # (issue #440) Three things the pre-#440 version misread as composer
    # content, each of which made an EMPTY idle composer look "dirty":
    #   1. Claude Code 2.1.x's persistent mode footer ("⏵⏵ bypass permissions
    #      on (shift+tab to cycle) · ← for agents", plus accept-edits / plan /
    #      auto variants) renders BELOW the composer, so it was the pane's
    #      last non-blank line whenever the composer was empty — every idle
    #      coordinator deferred (364/367 wakes on corpusminder-spring,
    #      2026-09-16 → 09-19). Dropped by the "(shift+tab to cycle)" hint,
    #      which every mode variant carries.
    #   2. The full-width ─ rule the TUI draws under the composer. Dropped as
    #      a box-drawing-only line — necessary once (1) is gone, or the rule
    #      becomes the last line and a REAL draft above it reads as clear.
    #   3. Framework-generated dim text in the composer itself: the empty-
    #      composer placeholder (Try "edit <filepath> to...") and the
    #      suggested-next-prompt autofill (the "known false positive" in
    #      reprompt_composer_dirty's comment). Verified on live panes: both
    #      render as ESC[2m dim runs (closed per word, per run, or not
    #      at all before end-of-line); text a human actually typed carries no
    #      SGR at all. So capture with -e and strip dim segments BEFORE the
    #      general ANSI strip — what survives is what a person typed.
    # The NBSP the TUI emits after ❯ is folded to a space so an empty prompt
    # trims to a genuinely empty string.
    # (2026-10-27) The footer drops "(shift+tab to cycle)" while background
    # shells or agents run ("⏵⏵ bypass permissions on · 2 shells · ← 3
    # agents"), so (1) alone let it back in as the last line: corpusminder's
    # idle coordinator skipped ~170 wakes in an hour on 10-26. Also drop it
    # by its leading mode glyph, and drop a count-only footer (default mode).
    printf '%s\n' "$clean" \
        | LC_ALL=C grep -vE "ctx: [0-9]+[kM]?/[0-9]+[kM]?[[:space:]]*\([0-9]+%\)|\(shift\+tab to cycle\)|^[[:space:]]*[─╭╮╰╯│]+[[:space:]]*\$|$REPROMPT_FOOTER_PATTERN" \
        | sed -e '/^[[:space:]]*$/d' -e 's/^[[:space:]]*[❯>│|╭╮╰╯─]*[[:space:]]*//' -e 's/[[:space:]]*[│|╭╮╰╯─]*[[:space:]]*$//' | tail -1 || true
}

# reprompt_confirm_submitted <tmux-target> <busy-pattern>
#
# Best-effort check that an injected paste + Enter actually submitted,
# mirroring coordinator-watch.sh's compact_confirm_submitted. True (rc 0,
# "confirmed submitted") if the pane already matches <busy-pattern> (a turn
# started) OR the composer's last rendered line is empty. Unlike the
# /compact case (a short, fixed literal), the pasted prompt here is
# arbitrary and often multi-line, and a TUI may collapse or re-render it —
# so this checks composer *emptiness* rather than a literal-prefix match
# against the pasted text. False (rc 1) only when the composer still
# visibly holds something — the caller resends Enter once in that case.
reprompt_confirm_submitted() {
    local target="$1" busy_pattern="$2" last
    tmux capture-pane -t "$target" -p >/dev/null 2>&1 || return 1
    coord_pane_busy_visible "$target" "$busy_pattern" && return 0
    last="$(reprompt_last_pane_line "$target")" || true
    [ -z "$last" ]
}

# REPROMPT_CHROME_PATTERN — known non-input chrome that can legitimately
# render as the composer's trimmed last line, per docs/tmux-as-channel.md
# §1d's chrome catalog: the "※ recap:" summary line, and a session-resume
# picker ("❯ 1. Resume from summary…" / "Resume this session with…"). Text
# matching this is excluded from consideration by reprompt_composer_dirty
# below rather than counted as a human draft. The persistent "ctx: N/M
# (P%)" statusline is already excluded upstream by reprompt_last_pane_line
# itself. NOT covered here (a known, accepted limitation — see
# reprompt_composer_dirty's own comment): Claude Code's dimmed suggested-
# next-prompt autofill renders identically to typed text in a plain-text
# capture-pane, so it cannot be distinguished from a real draft this way.
#
# No leading "❯" alternative in the "N. Resume from" branch (self-review
# finding on an earlier version that had `^❯?...`): under this function's
# own LC_ALL=C byte-mode grep, `?` on a multi-byte UTF-8 character like
# "❯" only makes its LAST byte optional, not the whole 3-byte character —
# so `^❯?[0-9]+\.` would require the literal first two bytes of "❯" to
# always be present, silently failing to match a picker line that has no
# leading marker at all. Not needed anyway: reprompt_last_pane_line's own
# leading-chrome strip already removes a leading "❯"/">"/etc marker (and
# surrounding whitespace) before this pattern ever sees the line, so by
# the time it's checked here any such marker is already gone.
REPROMPT_CHROME_PATTERN="${REPROMPT_CHROME_PATTERN:-^※ recap:|Resume this session with|^[0-9]+\.[[:space:]]*Resume from}"
# Claude Code's mode footer, under the composer. It carries "(shift+tab to
# cycle)" only while nothing runs in the background; with background shells
# or agents it reads "⏵⏵ bypass permissions on · 2 shells · ← 3 agents"
# (captured live on corpusminder-spring, 2026-10-27), and in default mode
# it is the counts alone. Matched by the leading mode glyph (⏵⏵ bypass /
# accept edits, ⏸ plan) or by a line made only of those counts. Literal
# alternation, not a bracket class, for the multi-byte glyphs (LC_ALL=C).
REPROMPT_FOOTER_PATTERN="${REPROMPT_FOOTER_PATTERN:-^[[:space:]]*(⏵⏵|⏸)[[:space:]]|^[[:space:]]*([0-9]+ shells?|[0-9]+ background tasks?|← ([0-9]+|for) agents?)([[:space:]]*·[[:space:]]*([0-9]+ shells?|[0-9]+ background tasks?|← ([0-9]+|for) agents?))*[[:space:]]*\$}"

# reprompt_composer_dirty <tmux-target> <busy-pattern>
#
# (issue #422, #366 part B) Pre-injection guard: true (rc 0, "dirty") if
# <target>'s composer visibly holds non-whitespace content that isn't
# recognized UI chrome — i.e. reprompt_last_pane_line's trimmed result is
# non-empty and doesn't match REPROMPT_CHROME_PATTERN. False (rc 1,
# "clear") when the composer is genuinely empty or holds only recognized
# chrome. Callers MUST check this before pasting anything — that's the gap
# #366 found: every wake path gated on the busy-indicator pattern
# (COORD_BUSY_PATTERN, checked post-paste by reprompt_confirm_submitted),
# and "a human typing at an idle prompt" is not busy, so a coordinator
# wake could paste straight into — and submit — an unsubmitted draft (the
# corpusminder-spring incident, 2026-09-14: WAKE_PROMPT pasted mid-sentence
# into an operator's in-progress message, then Enter'd).
#
# <busy-pattern> is checked FIRST (self-review finding on this function's
# first version): a coordinator mid-turn (spinner/"esc to interrupt"
# visible) is not what #366 is about — pasting a follow-up prompt while
# busy is the EXISTING, already-safe behavior this PR must not change
# (Claude Code queues it — "Press up to edit queued messages" — and
# reprompt_confirm_submitted already treats a busy match as confirmed-
# submitted for exactly this reason). Without this check, the busy-turn
# chrome itself (e.g. the spinner line, briefly the pane's only content
# right after a screen clear) would misread as "a draft" and defer a wake
# that used to land fine — a real regression, not the gap #366 describes.
# So: busy match -> always "clear" (proceed to paste/queue), full stop,
# before any composer-content inspection at all.
#
# (issue #430) That "busy match -> clear" rule is UNCHANGED by #430's
# busy-pane doorbell deferral — this function still queues a paste into a
# mid-turn coordinator exactly as it always has. #430's gate lives one
# layer up instead: coordinator-watch.sh's on_outcome/on_message check its
# own coordinator_pane_busy() BEFORE ever calling into this script at all,
# and simply don't invoke it while busy (retrying later via
# coord_wake_busy_retry_pass, with a 15-minute ceiling that forces the call
# through regardless of busy state). That split — rather than teaching
# reprompt_inject a new "defer on busy" mode — keeps this single injection
# site's contract exactly as simple as it already is (paste, or refuse over
# a real draft) while putting the multi-minute retry/ceiling bookkeeping
# where the only long-lived process that can host it already runs: the
# watcher's own timer loop. A manual `llm-start.sh "<prompt>"` rerun while
# the coordinator is mid-turn is therefore untouched by #430 — it still
# queues immediately, as before.
#
# Known, accepted limitation (docs/tmux-as-channel.md §1d "Pane content is
# not verified truth"): any TUI chrome reprompt_last_pane_line doesn't yet
# recognise reads as a draft. The dim autofill suggestion is no longer one
# (issue #440 strips dim runs); the background-task footer was, until
# REPROMPT_FOOTER_PATTERN (2026-10-27). Reading dirty is a deliberate
# fail-safe — never paste over what MIGHT be a draft — trading a deferred
# wake for a lost or garbled one. Callers must not defer silently forever
# on that risk; see coordinator-watch.sh's coord_wake_retry_pass for the
# bounded-warning backstop.
reprompt_composer_dirty() {
    local target="$1" busy_pattern="$2" last
    tmux capture-pane -t "$target" -p >/dev/null 2>&1 || return 1
    coord_pane_busy_visible "$target" "$busy_pattern" && return 1
    last="$(reprompt_last_pane_line "$target")" || true
    [ -n "$last" ] || return 1
    printf '%s\n' "$last" | LC_ALL=C grep -qE "$REPROMPT_CHROME_PATTERN" && return 1
    return 0
}

# reprompt_retry_safe <tmux-target> <prompt-last-line>
#
# (issue #422 constraint: "guard the blind retry-Enter too") Before
# reprompt_inject's retry-Enter, true (rc 0) only when the composer's
# trimmed last rendered line EQUALS <prompt-last-line> exactly — i.e.
# what's sitting there is plausibly OUR OWN just-pasted prompt, still
# unsubmitted, verbatim, and safe to re-Enter. False (rc 1) for anything
# else, including content that appeared in the ~settle-second window
# after our paste that isn't ours (an operator started typing something
# new, or the TUI re-rendered something unrelated) — never force-submit
# content this script didn't paste. reprompt_confirm_submitted already
# treats an EMPTY composer as confirmed-submitted and never calls this,
# so the "unrelated content" case is the only one this function has to
# rule on.
#
# Exact equality, not a suffix/prefix match (issue #422 self-review
# finding on an earlier version of this function that used `== *pattern`,
# a suffix check): "<a human's draft>OUR PASTE" still ENDS WITH our
# pasted text, so a suffix match would read that concatenation as safe
# and retry-Enter it — submitting the operator's draft glued to our wake
# prompt, exactly the corruption #422 exists to prevent, if the pre-paste
# dirty check ever raced with a keystroke landing in the gap between that
# check and the paste itself. Equality closes that: ANY extra content
# before or after our own text — not just unrelated content replacing it
# — reads as unsafe.
#
# Compares against the prompt's LAST line, not its first (issue #422
# self-review finding on this function's first version): a genuinely
# multi-line prompt (OUTBOX_WAKE_PROMPT/ACTIVITY_WAKE_PROMPT's defaults
# both embed real newlines) still submits as a multi-line composer entry,
# so the pane's LAST rendered line corresponds to the prompt's LAST line,
# never its first — a first-line comparison would misread every genuine
# multi-line prompt as foreign content and permanently suppress the
# retry-Enter for it.
reprompt_retry_safe() {
    local target="$1" prompt_last_line="$2" last
    [ -n "$prompt_last_line" ] || return 1
    last="$(reprompt_last_pane_line "$target")" || true
    [ "$last" = "$prompt_last_line" ]
}

# reprompt_inject <tmux-target> <prompt-file>
#
# Performs the load-buffer + paste-buffer + settle + Enter + confirm +
# retry-once sequence for the live-REPL reprompt path below — the wake path
# every caller (watcher on_outcome, outbox on_message, a manual
# `llm-start.sh "<prompt>"` re-run) funnels through once the coordinator
# pane is a live, busy REPL. Mirrors coordinator-watch.sh's
# maybe_auto_compact /compact injection (issue #290/#291): settle before
# AND after the submitting Enter, then CONFIRM it actually landed (busy
# indicator, or an emptied composer) instead of assuming so, retrying once
# before logging (never silently dropping) a failure. Pulled into its own
# function — rather than left inline at the call site — so it can be
# exercised directly against a fake-REPL fixture, the same technique
# test-coordinator-auto-compact.sh uses against maybe_auto_compact.
#
# (issue #422) Checks reprompt_composer_dirty FIRST, before touching tmux
# at all — a dirty composer means don't paste, full stop; nothing is
# loaded/pasted/entered in that case. Returns distinctly from a submit
# failure so callers can tell "there's a human draft in the way, retry
# later" (2 — never logged as an error, never fatal) apart from "the paste
# went in but Enter never landed" (1). Return values:
#   0  submitted and confirmed
#   1  submit failed after the resubmit retry (coord.wake.submit_failed
#      logged) — non-fatal; callers should treat this as `|| true` since
#      the rest of this script's launch/attach flow still needs to run
#   2  deferred: composer held unsubmitted content pre-paste, or the
#      content sitting there after paste+Enter didn't match what was
#      pasted (coord.wake.skip reason=composer_dirty[_after_paste] logged
#      either way) — callers must retry this same prompt later rather than
#      treating it as delivered or dropping it
reprompt_inject() {
    local target="$1" prompt_file="$2"

    # COORD_VIEWER (#785): never paste a doorbell into the read-only viewer.
    if coord_pane_is_viewer "$target"; then
        log_event coord.wake.skip "reason=target_is_viewer trigger=reprompt"
        return 2
    fi

    if reprompt_composer_dirty "$target" "$COORD_BUSY_PATTERN"; then
        log_event coord.wake.skip "reason=composer_dirty trigger=reprompt"
        return 2
    fi

    # Last (not first) non-blank line — see reprompt_retry_safe's header
    # comment for why: a genuinely multi-line prompt submits as a
    # multi-line composer entry, so the pane's last rendered line lines up
    # with the prompt's last line, never its first.
    local prompt_last_line
    prompt_last_line="$(grep -v '^[[:space:]]*$' "$prompt_file" 2>/dev/null | tail -1 || true)"

    tmux load-buffer -b llm-coord-reprompt "$prompt_file"
    tmux paste-buffer -b llm-coord-reprompt -t "$target" -d

    sleep "$COMPACT_SUBMIT_SETTLE_SECS"
    tmux send-keys -t "$target" Enter
    sleep "$COMPACT_SUBMIT_SETTLE_SECS"
    if ! reprompt_confirm_submitted "$target" "$COORD_BUSY_PATTERN"; then
        if ! reprompt_retry_safe "$target" "$prompt_last_line"; then
            echo "WARN: composer holds unrelated content after paste — not force-submitting; check pane $target" >&2
            log_event coord.wake.skip "reason=composer_dirty_after_paste trigger=reprompt"
            return 2
        fi
        log_event coord.wake.resubmit "trigger=reprompt"
        tmux send-keys -t "$target" Enter
        sleep "$COMPACT_SUBMIT_SETTLE_SECS"
        if ! reprompt_confirm_submitted "$target" "$COORD_BUSY_PATTERN"; then
            echo "WARN: reprompt Enter may not have submitted after retry — check pane $target" >&2
            log_event coord.wake.submit_failed "trigger=reprompt"
            return 1
        fi
    fi
    return 0
}

# issue #422: set by the live-REPL reprompt elif branch below when
# reprompt_inject defers (rc 2) rather than delivers — read at the very end
# of this script to give callers a distinct exit status for "retry this
# wake later" (see that branch's comment, and reprompt_inject's own header
# comment for the full return-code contract).
REPROMPT_DEFERRED=0

# Check if already inside tmux
IN_TMUX=false
if [ -n "${TMUX:-}" ]; then
    IN_TMUX=true
fi

# --- Server-scoped tmux hygiene: remain-on-exit + history-limit (#240) ------
# Scoped to $SWARM_SOCKET only (the `tmux()` shadow above), so this never
# touches the user's default tmux server or ~/.tmux.conf.
#
# Crashed coordinator/worker panes should stay around as inspectable [dead]
# panes with a deep scrollback instead of closing and losing the transcript
# — that's the whole post-mortem story docs/advanced-usage.md,
# docs/llm-swarm-runner-overview.md, docs/security.md, docs/tmux-as-channel.md
# and docs/tmux-cheatsheet.md all describe, and code already assumes it: the
# dead-pane detection a few lines below (PANE_DEAD=1) and
# check-stuck-workers.sh's DEAD-PANE state only ever fire when it's on.
# Nothing shipped actually set it before #240 — set-option here (rather than
# relying on examples/tmux.conf.example, which most users never install) is
# what makes the promise true unconditionally, every run, cheaply (a no-op
# re-set on repeat invocations).
#
# `remain-on-exit failed` (dead pane only on *non-zero* exit — a clean exit
# still closes the window normally) needs tmux >= 3.2; older tmux only has
# the boolean on/off, and passing it 'failed' errors out. Fall back to plain
# `on` (dead pane on every exit, including clean ones) with a visible warning
# rather than erroring. Version is resolved here (no tmux socket calls yet —
# `tmux -V` doesn't touch any server) but the actual `set-option` calls are
# deferred to REMAIN_ON_EXIT_VALUE's use below, once a session is guaranteed
# to exist: `set-option -g` on this project's swarm socket errors out with
# "no server running" if issued before anything has started that socket's
# tmux server, and has-session/list-windows above are the only tmux calls on
# a brand-new socket that tolerate a not-yet-running server.
TMUX_VERSION_RAW="$(tmux -V 2>/dev/null || true)"
TMUX_VERSION_NUM="$(printf '%s' "$TMUX_VERSION_RAW" | grep -oE '[0-9]+\.[0-9]+' | sed -n 1p)"
if [ -n "$TMUX_VERSION_NUM" ] && \
   [ "$(printf '%s\n%s\n' "$TMUX_VERSION_NUM" "3.2" | sort -V | sed -n 1p)" = "3.2" ]; then
    REMAIN_ON_EXIT_VALUE="failed"
else
    echo "WARN: tmux '${TMUX_VERSION_RAW:-unknown}' predates 3.2 — 'remain-on-exit failed' unsupported. Falling back to 'on' (panes stay [dead] even after a clean exit)." >&2
    REMAIN_ON_EXIT_VALUE="on"
fi

# --- Optional --restart: replace coordinator + watcher, keep workers/util ---
if [ "$RESTART" = "1" ] && tmux has-session -t "$SESSION_NAME" 2>/dev/null; then
    if [ -n "${TMUX_PANE:-}" ] && [[ "${TMUX:-}" == *"/$SWARM_SOCKET,"* ]]; then
        if tmux list-panes -t "$SESSION_NAME:coordinator" -F '#{pane_id}' 2>/dev/null \
            | grep -Fx -- "$TMUX_PANE" >/dev/null; then
            echo "ERROR: --restart cannot run from inside the coordinator window (it would kill this shell). Run it from the util window or an outside shell." >&2
            exit 2
        fi
    fi
    echo "Restarting coordinator and watcher in '$SESSION_NAME' (worker windows untouched)..."
    if tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null | grep -x 'coordinator' >/dev/null; then
        coord_layout_off "$SESSION_NAME" 2>/dev/null || true
        tmux kill-window -t "$SESSION_NAME:coordinator" 2>/dev/null || true
    fi
    if tmux has-session -t "$SESSION_NAME" 2>/dev/null \
        && tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null | grep -x 'util' >/dev/null; then
        while IFS=' ' read -r _wp_id _wp_cmd; do
            case "$_wp_cmd" in
                *coordinator-watch.sh*)
                    if [ -n "${TMUX_PANE:-}" ] && [ "$_wp_id" = "$TMUX_PANE" ] && [[ "${TMUX:-}" == *"/$SWARM_SOCKET,"* ]]; then
                        continue
                    fi
                    tmux kill-pane -t "$_wp_id" 2>/dev/null || true
                    ;;
            esac
        done < <(tmux list-panes -t "$SESSION_NAME:util" -F '#{pane_id} #{pane_start_command}' 2>/dev/null)
        unset _wp_id _wp_cmd
    fi
fi

# --- Session + coordinator-pane state detection -----------------------------
# Two boolean flags drive the launch decision below:
#   session_existed      — was a prior llm-X session already running?
#   coordinator_idle     — is the coordinator window's pane sitting at a shell
#                          prompt (i.e., previous agent exited / errored / Ctrl-C'd)?
# Logic:
#   • no session              → create new session + window, send prompt
#   • session, idle pane      → reuse existing window, send new prompt
#   • session, busy pane      → don't disturb; just attach so user can watch
session_existed=false
coordinator_idle=true
window_exists=true   # vacuously true when no session — gated by session_existed
PANE_CMD=""
PANE_DEAD=0
if tmux has-session -t "$SESSION_NAME" 2>/dev/null; then
    session_existed=true
    if tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null | grep -x 'coordinator' >/dev/null; then
        # COORD_VIEWER (#785): pane 0 is the session, never the viewer. If the
        # session pane was closed by hand the viewer renumbers to 0; close it
        # so the window is recreated and nothing is typed into the viewer.
        if coord_pane_is_viewer "$SESSION_NAME:coordinator.0"; then
            coord_layout_off "$SESSION_NAME"
        fi
    fi
    if tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null | grep -x 'coordinator' >/dev/null; then
        # eval-safe: format string is fixed, values are constrained by tmux
        # (pane_current_command is an executable name; pane_dead is 0 or 1).
        # Explicit pane .0, not "first listed" (#785).
        eval "$(tmux display-message -p -t "$SESSION_NAME:coordinator.0" \
                 -F 'PANE_CMD=#{pane_current_command} PANE_DEAD=#{pane_dead}' \
                 2>/dev/null | sed -n 1p)"
        if [ "${PANE_DEAD:-0}" = "1" ]; then
            # remain-on-exit=failed left a dead pane after a non-zero exit.
            # Kill it; the window auto-closes when its last pane is gone,
            # collapsing this into the window_exists=false case below.
            coord_layout_off "$SESSION_NAME"   # viewer would otherwise keep the window open (#785)
            tmux kill-pane -t "$SESSION_NAME:coordinator.0" 2>/dev/null || true
            window_exists=false
            coordinator_idle=true
            echo "Detected dead coordinator pane (previous crash); cleared. Will relaunch."
        else
            case "$PANE_CMD" in
                bash|zsh|sh|fish|"") coordinator_idle=true ;;
                *)                   coordinator_idle=false ;;
            esac
        fi
    else
        # Session survives but coordinator window is gone — clean exit
        # closed it under remain-on-exit=failed. Recreate the window.
        window_exists=false
        coordinator_idle=true
    fi
fi

if ! $session_existed; then
    if [ -n "${COORD_MODEL:-}" ]; then
        echo "Creating new multi-agent session: $SESSION_NAME (Coordinator: $COORD_CMD, Model: $COORD_MODEL)"
    else
        echo "Creating new multi-agent session: $SESSION_NAME (Coordinator: $COORD_CMD)"
    fi

    # Create a detached session, name the first window "coordinator".
    # Propagate GEMINI_API_KEY into the session env only when the swarm
    # actually uses API-key auth (legacy gemini CLI, or agy with AGY_USE_API_KEY=1
    # or no host OAuth token). Keeps stray host keys out of OAuth agy sessions.
    TMUX_ENV_OPTS=()
    if [ "$_NEEDS_GEMINI_API_KEY" = "1" ] && [ -n "${GEMINI_API_KEY:-}" ]; then
        TMUX_ENV_OPTS+=(-e "GEMINI_API_KEY=$GEMINI_API_KEY")
    fi
    # Propagate WORKER_HEADLESS into the session so any worker windows the
    # coordinator spawns inherit it (used by automation/tests where no human
    # is attached to answer claude's trust dialog or interactive REPL).
    if [ -n "${WORKER_HEADLESS:-}" ]; then
        TMUX_ENV_OPTS+=(-e "WORKER_HEADLESS=$WORKER_HEADLESS")
    fi
    # Propagate caller-supplied coordinator backend overrides so child
    # invocations of llm-start.sh inside the session (e.g. watcher-driven
    # wakes) and bare external `./llm-start.sh "prompt"` calls keep the same
    # backend/model/mode instead of falling back to claude. File-loaded values
    # from .swarm/.env are intentionally NOT frozen here so edits stay live.
    for _v in COORDINATOR_CMD COORDINATOR_MODEL COORDINATOR_HEADLESS COORDINATOR_VERBOSE; do
        if [[ "$_CALLER_COORD_KEYS" == *" $_v "* ]] && [ -n "${!_v:-}" ]; then
            TMUX_ENV_OPTS+=(-e "$_v=${!_v}")
        fi
    done
    unset _v
    # Propagate sandbox config into the session so the coordinator LLM and
    # any provision-worker.sh invocations within the session see the same
    # caps and filters loaded from .env.example / .swarm/.env above.
    # LLM_SWARM_DOCS = $LLM_SWARM_DIR/docs by convention; matches the
    # env var sandbox.sh sets inside worker containers, so coordinator and
    # workers reference the same path notation.
    : "${LLM_SWARM_DOCS:=$LLM_SWARM_DIR/docs}"
    export LLM_SWARM_DOCS
    for _v in MAX_WORKERS MAX_TMUX_WINDOWS HOST_MAX_WORKERS TARGET_AVAILABLE OWNER_LABELS \
              INCLUDE_ASSIGNED_TO_OTHERS DEBOUNCE_SECS POLL_SECS \
              WORKER_CMD WORKER_MODEL WORKER_HEADLESS WORKER_SELF_REVIEW \
              WORKER_SELF_REVIEW_MAX_ROUNDS \
              SELF_REVIEW_CMD SELF_REVIEW_MODEL \
              WORKER_PROMPT_FILE LLM_SWARM_DIR LLM_SWARM_DOCS; do
        _val="${!_v:-}"
        [ -n "$_val" ] && TMUX_ENV_OPTS+=(-e "$_v=$_val")
    done
    unset _v _val
    if [ -n "$GEMINI_ENV_SOURCED" ]; then
        echo "Loaded GEMINI_API_KEY from $GEMINI_ENV_SOURCED"
    fi
    # -f /dev/null (issue #550 self-review finding): this is the command
    # that actually spawns the swarm socket's tmux server, so it's the one
    # chance to keep the user's own ~/.tmux.conf from applying to it at
    # all — in particular `pane-base-index`. Without this, a user config
    # setting it to 1 would make the coordinator window's first (and only)
    # pane come up as pane 1, not 0, silently breaking every `.0`-suffixed
    # explicit pane target the watcher/worker scripts rely on (captures,
    # send-keys and pastes would address a pane that doesn't exist and
    # fail silently, since those calls swallow errors).
    #
    # Trade-off, not a free lunch: skipping the file at THIS exact moment
    # means pane 0 of the very first (coordinator) pane is guaranteed to
    # come up at index 0 regardless of the user's conf — but it would
    # also drop everything else that conf sets (mouse mode, prefix key,
    # status-bar styling, custom bindings, including the project's own
    # Ctrl-Z binding — see the source-file call right below, which gets
    # those back on this socket a moment later, after that one pane
    # already exists). Harmless on an already-running server (a later
    # `tmux` command on this socket ignores -f).
    # #660: a brand-new tmux server snapshots THIS process env as its global
    # env, and every later window inherits it with shell-env-wins precedence.
    # Strip keys _load-env.sh filled from .env.example/.env so they cannot mask
    # a project's own .swarm/.env. Who then gets those keys: the -e list above
    # (session-wide), provision-worker.sh PASS_VARS (worker windows), and any
    # script that sources _load-env.sh itself. Scripts that do none of those
    # silently fall back to their in-script default, so
    # tests/test-env-reload-coverage.sh fails on the next one. Keys the
    # operator exported themselves are not in the list and are kept.
    (
        for _k in ${SWARM_ENV_FILE_KEYS:-}; do unset "$_k"; done
        tmux -f /dev/null new-session -d -s "$SESSION_NAME" "${TMUX_ENV_OPTS[@]}" -n "coordinator"
    )

    # issue #555 self-review: -f /dev/null above means a BRAND-NEW swarm
    # socket never sources ~/.tmux.conf at all — including the Ctrl-Z
    # worker-escape-hatch / coordinator-scratch-pane binding
    # install-tmux-binding.sh installs there. That script already
    # reloads it on every ALREADY-RUNNING swarm-* socket after an
    # install/update; a cold socket just never got that reload once, so
    # giving it the same `source-file` treatment here — right after
    # creation, before anything else runs on it — is the one-time
    # equivalent for the socket's very first moment. The belt-and-
    # suspenders `pane-base-index 0` a few lines below still runs
    # unconditionally after this, so a user conf setting that option
    # differently can't undo the issue #550 fix this socket exists for.
    [ -f "$TMUX_CONF" ] && tmux source-file "$TMUX_CONF" 2>/dev/null || true

    # Pin resurrect state to this repo, disable continuum autosave/restore on
    # the swarm server. The swarm is recreated via llm-start.sh, so we don't
    # want continuum's timer competing with the repo-local save dir.
    mkdir -p "$SWARM_RESURRECT_DIR"
    tmux set-option -g @resurrect-dir "$SWARM_RESURRECT_DIR" >/dev/null
    tmux set-option -g @continuum-restore 'off' >/dev/null
    tmux set-option -g @continuum-save-interval '0' >/dev/null
elif ! $window_exists; then
    echo "Session $SESSION_NAME exists but coordinator window is gone. Recreating window."
    tmux new-window -d -t "$SESSION_NAME" -n coordinator -c "$PWD"
elif $coordinator_idle; then
    if [ "$COORD_MODE" = "split" ] && [ "$PROMPT_EXPLICIT" = "1" ]; then
        echo "Session $SESSION_NAME exists; split-mode conversation pane is idle. A wake never starts it; nothing is typed."
    else
    echo "Session $SESSION_NAME exists; coordinator pane is idle (previous agent exited). Sending new prompt to existing window."
    fi
elif [ "$COORD_MODE" = "split" ]; then
    echo "Session $SESSION_NAME exists; split-mode conversation session is live (pane: '$PANE_CMD'). Attaching; nothing is typed into it."
elif { [ "$COORD_CMD" = "claude" ] || [ "$COORD_CMD" = "agy" ]; } && [ "${COORDINATOR_HEADLESS:-0}" != "1" ]; then
    # Interactive claude REPL is the new default. When the pane is busy
    # running something (PANE_CMD != shell), assume it's the live coordinator
    # REPL and paste the new prompt into it as a follow-up message instead
    # of relaunching claude. This is what kills the "coordinator amnesia"
    # symptom — prior turns stay in-context across `llm "..."` invocations.
    #
    # issue #593: a bare re-run (no prompt argument, PROMPT_EXPLICIT=0) must
    # not look like the coordinator reprompting itself — attach only.
    if [ "$PROMPT_EXPLICIT" = "1" ]; then
        echo "Session $SESSION_NAME exists; coordinator REPL is live (pane: '$PANE_CMD'). Sending prompt into the running session."
    else
        echo "Session $SESSION_NAME exists; coordinator already running (pane: '$PANE_CMD'). Attached without sending a prompt (pass a prompt to send one)."
    fi
else
    echo "Session $SESSION_NAME exists; coordinator is busy (running '$PANE_CMD'). Not interrupting — attaching."
fi

# Apply the remain-on-exit/history-limit hygiene decided above (#240). Placed
# here rather than earlier: the swarm socket's tmux server is now guaranteed
# to be running — either it already was (session_existed branch) or the
# `tmux new-session` above just started it — so `set-option -g` can't hit the
# "no server running" error a cold socket gives it. Harmless to re-run on
# every invocation (idempotent), which also self-heals sessions started
# before this feature existed.
tmux set-option -g remain-on-exit "$REMAIN_ON_EXIT_VALUE"
tmux set-option -g history-limit 50000

# Belt-and-suspenders for the -f /dev/null fix above (issue #550): a user's
# ~/.tmux.conf setting pane-base-index is skipped at session-creation time,
# but a LATER conf reload on this same socket (e.g. the source-file call
# above, or the user attaching and sourcing their own conf by hand) could
# still set it globally afterward. Pin it back to 0 unconditionally, every
# invocation, so the coordinator's `.0`-suffixed pane targets never go
# stale regardless of what runs on this socket between invocations.
tmux set-option -g pane-base-index 0
# issue #555 self-review round 8: confirmed empirically that `set-option -g
# pane-base-index` DOES retroactively renumber an already-existing window's
# panes when queried (tmux recomputes pane-base-index per window at lookup
# time, not just at window-creation time) — so the global pin above is
# sufficient on its own. This window-level override is still set as a
# second line of defense: it takes precedence over any later global drift
# scoped to just this window, so even a conf reload that changes the global
# setting again can't un-pin the coordinator window specifically.
tmux set-window-option -t "$SESSION_NAME:coordinator" pane-base-index 0 2>/dev/null || true

# issue #594: render each window's @swarm_flag (📬/👀/✋/🔔 — see
# scripts/_window-flags.sh) in the status bar next to its tab, so an
# operator scanning the bar — never opening every pane — can tell who needs
# them. window-status-format/window-status-current-format are WINDOW
# options in tmux, not session options: `set-option -t <session>` (no -g,
# no -w) only rewrites the format for that session's current window, so a
# window created later (every iss-N worker) would silently keep the
# default and never show a flag. Setting them with `-g` (global WINDOW
# option) is still scoped to just this swarm, because llm-start.sh always
# runs each swarm on its own dedicated tmux server/socket (see
# docs/tmux-cheatsheet.md) — `-g` here can never reach another project's
# swarm or the operator's own default tmux server. Starts from whatever
# global window format this server already has (the operator's
# ~/.tmux.conf, read once when this server started, or tmux's compiled
# default) so existing styling is preserved, and only appends the flag
# placeholder. Idempotent: skipped once the placeholder is already
# present, so a repeat llm-start.sh invocation against a live session
# doesn't keep appending. Kill switch: WATCH_WINDOW_FLAGS=0 suppresses the
# flags themselves (see _window-flags.sh); this format string is harmless
# left in place either way since an unset @swarm_flag renders as nothing.
#
# Display mapping (tab bar only; @swarm_flag and events.log keep the full
# internal value so each owner still clears only its own flag): the tab
# shows exactly two families of "your turn" cues —
#   🟢/🟡/🔴  ready for your merge decision (internal ✅<risk>; an unrated
#             ✅ shows ⚪)
#   ✋        stuck, needs you (internal ✋ decision-needed, ❌ CI red and
#             nobody fixing, 💤 stalled, 📬 finished without a PR)
# 👀 (ready, but CI still running or the brief not declared done) shows
# nothing: the worker or CI is still moving. Coordinator 🔔/📥 pass through.
# A tab bar set up by an older llm-start.sh (raw flag) is upgraded in place.
_flag_old='#{?@swarm_flag, #{@swarm_flag},}'
_flag_map='#{s/^(✋|❌|💤|📬)$/✋/:#{s/^👀.*//:#{s/^✅//:#{s/^✅$/✅⚪/:@swarm_flag}}}}'
_flag_new="#{?${_flag_map}, ${_flag_map},}"
if [ "${WATCH_WINDOW_FLAGS:-1}" = "1" ]; then
    for _fmt_opt in window-status-format window-status-current-format; do
        _cur_fmt="$(tmux show-window-options -g -v "$_fmt_opt" 2>/dev/null)"
        case "$_cur_fmt" in
            *"$_flag_new"*) ;; # already wired up
            *"$_flag_old"*)
                tmux set-window-option -g "$_fmt_opt" \
                    "${_cur_fmt/"$_flag_old"/"$_flag_new"}" 2>/dev/null || true
                ;;
            *)
                tmux set-window-option -g "$_fmt_opt" \
                    "${_cur_fmt}${_flag_new}" 2>/dev/null || true
                ;;
        esac
    done
    unset _fmt_opt _cur_fmt
fi
unset _flag_old _flag_map _flag_new

# Codex deliberately exits after each turn. Keep its completed report visible
# until the next invocation replaces this dead pane via the detection above.
if [ "$COORD_CMD" = "codex" ] || { [ "$COORD_CMD" = "agy" ] && [ "${COORDINATOR_HEADLESS:-0}" = "1" ]; }; then
    tmux set-option -w -t "$SESSION_NAME:coordinator" remain-on-exit on
fi

# Ensure the 'util' window exists immediately after coordinator (slot 2).
# Bare bash in $PWD — no sandbox, no container — for ad-hoc inspection
# commands while the coordinator and workers run. When WATCH=1 (below),
# coordinator-watch.sh is added as a second pane in this window instead
# of taking its own window slot, which saves a window and puts the
# watcher next to a live shell you can use to react to its output.
if ! tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null | grep -x 'util' >/dev/null; then
    # -a -t coordinator inserts after the coordinator window. tmux shifts
    # any existing windows at that index up to make room, so util ends up
    # at slot 2 (right after coordinator at slot 1).
    tmux new-window -d -a -t "$SESSION_NAME:coordinator" -n util -c "$PWD"
    echo "Created util window (bare bash in $PWD)."
fi

# Only build + send a launch command when we have an idle/empty pane to
# send into. (Skipped when an agent is already running in the existing
# session — that case is handled by the live-REPL reprompt elif below.)
# split mode (#767): a wake (explicit prompt) never starts or types into the
# conversation session, even when its pane sits at a shell; only a plain
# llm-start.sh by the operator launches it.
SPLIT_WAKE_SKIP=0
if [ "$COORD_MODE" = "split" ] && [ "$PROMPT_EXPLICIT" = "1" ] && $session_existed; then
    SPLIT_WAKE_SKIP=1
fi
if [ "$SPLIT_WAKE_SKIP" = "0" ] && { ! $session_existed || ! $window_exists || $coordinator_idle; }; then
    # We pass the prompt via a temporary file to handle multiline strings safely
    TMP_PROMPT=$(mktemp)
    echo "$INITIAL_PROMPT" > "$TMP_PROMPT"

    # Render the system prompt with {{LLM_SWARM_DIR}} substituted, so the
    # coordinator's instructions reference the actual install path rather
    # than a hardcoded one. The rendered file is consumed below by
    # GEMINI_SYSTEM_MD / --append-system-prompt-file; we let it leak into /tmp
    # since it's tiny, deterministic, and the rendered prompt is harmless.
    RENDERED_PROMPT_FILE=$(mktemp -t coordinator-prompt-XXXXXX.md)
    if [ "$COORD_MODE" = "split" ]; then
        "$LLM_SWARM_DIR/scripts/render-coordinator-prompt.sh" chat > "$RENDERED_PROMPT_FILE"
    elif [ "$SYSTEM_PROMPT_FILE" = "$LLM_SWARM_DIR/prompts/coordinator.md" ]; then
        "$LLM_SWARM_DIR/scripts/render-coordinator-prompt.sh" resident > "$RENDERED_PROMPT_FILE"
    else
        sed "s|{{LLM_SWARM_DIR}}|$LLM_SWARM_DIR|g" "$SYSTEM_PROMPT_FILE" > "$RENDERED_PROMPT_FILE"
    fi

    # Per-backend launch. Each branch builds the tmux send-keys line tailored
    # to its CLI. The claude branch delegates to scripts/coordinator-claude.sh
    # so the visible pane line stays short and the long flag soup lives in
    # one maintainable place. The gemini path uses scripts/coordinator-gemini.sh the same way.
    if [ "$COORD_CMD" = "claude" ]; then
        # Host-side announce. The wrapper does the actual stripping/toggling,
        # but flagging the ANTHROPIC_API_KEY case here keeps the warning
        # visible to the user launching llm-start.sh (it would otherwise
        # only surface inside the tmux pane).
        if [ -n "${ANTHROPIC_API_KEY:-}" ] && [ "${COORDINATOR_USE_API_KEY:-0}" != "1" ]; then
            echo "WARN: ANTHROPIC_API_KEY is set; coordinator-claude.sh will strip it so Claude Max OAuth is used."
            echo "      (Set COORDINATOR_USE_API_KEY=1 to keep it and bill the API account instead.)"
        fi
        if [ "${COORDINATOR_HEADLESS:-0}" != "1" ]; then
            echo "Coordinator: claude interactive REPL (set COORDINATOR_HEADLESS=1 for -p / exit-after-prompt)."
            echo "  • First run per project triggers claude's 'Trust this folder?' dialog — answer Y."
            echo "  • Conversation grows per turn; restart the pane or /compact when it bloats."
        fi

        # Env-prefix for vars the wrapper reads. printf %q quotes safely so
        # shell glob chars in the model id (e.g. 'claude-opus-4-7[1m]') and
        # any spaces in tmp paths survive the tmux→bash re-parse.
        ENV_VARS=""
        [ -n "${COORD_MODEL:-}" ]                && ENV_VARS+="COORD_MODEL=$(printf '%q' "$COORD_MODEL") "
        [ "${COORDINATOR_HEADLESS:-0}" = "1" ]   && ENV_VARS+="COORDINATOR_HEADLESS=1 "
        [ "${COORDINATOR_USE_API_KEY:-0}" = "1" ] && ENV_VARS+="COORDINATOR_USE_API_KEY=1 "
        [ "${COORD_HOOK_STATE:-0}" = "1" ]       && ENV_VARS+="COORD_HOOK_STATE=1 "
        [ "${COORD_INBOX_WAITER:-0}" = "1" ]     && ENV_VARS+="COORD_INBOX_WAITER=1 "
        # Passed explicitly rather than left to coordinator-claude.sh's own
        # fallback (which re-derives the same path from its own $PWD): this
        # script already knows PWD/SESSION_NAME with certainty at the
        # moment it decides to launch, so computing it once here avoids two
        # independent derivations silently diverging if the wrapper is ever
        # invoked with a different cwd than this script had. Caller-set
        # STATUSLINE_PROBE still wins over this default.
        ENV_VARS+="STATUSLINE_PROBE=$(printf '%q' "${STATUSLINE_PROBE:-${XDG_RUNTIME_DIR:-/tmp}/claude-statusline-$(basename "$PWD")-coordinator.json}") "

        WRAPPER="$LLM_SWARM_DIR/scripts/coordinator-claude.sh"
        tmux send-keys -t "$SESSION_NAME:coordinator.0" \
            "${ENV_VARS}exec $(printf '%q' "$WRAPPER") $(printf '%q' "$RENDERED_PROMPT_FILE") $(printf '%q' "$TMP_PROMPT")" C-m
    elif [ "$COORD_CMD" = "codex" ]; then
        # Codex has no append-system-prompt flag, so the wrapper prepends the
        # rendered coordinator prompt to the user's request and runs a
        # one-shot `codex exec`. This preserves the coordinator's disk-state
        # re-derivation model without depending on TUI keystroke semantics.
        ENV_VARS=""
        [ -n "${COORD_MODEL:-}" ] && ENV_VARS+="COORD_MODEL=$(printf '%q' "$COORD_MODEL") "
        WRAPPER="$LLM_SWARM_DIR/scripts/coordinator-codex.sh"
        tmux send-keys -t "$SESSION_NAME:coordinator.0" \
            "${ENV_VARS}exec $(printf '%q' "$WRAPPER") $(printf '%q' "$RENDERED_PROMPT_FILE") $(printf '%q' "$TMP_PROMPT")" C-m
    elif [ "$COORD_CMD" = "agy" ]; then
        ENV_VARS="COORDINATOR_HEADLESS=$(printf '%q' "${COORDINATOR_HEADLESS:-0}") "
        [ -n "${COORD_MODEL:-}" ] && ENV_VARS+="COORD_MODEL=$(printf '%q' "$COORD_MODEL") "
        # EXPERIMENTAL: propagate project-scoped STATUSLINE_PROBE for agy AUTO_COMPACT.
        ENV_VARS+="STATUSLINE_PROBE=$(printf '%q' "${STATUSLINE_PROBE:-${XDG_RUNTIME_DIR:-/tmp}/claude-statusline-$(basename "$PWD")-coordinator.json}") "
        WRAPPER="$LLM_SWARM_DIR/scripts/coordinator-agy.sh"
        tmux send-keys -t "$SESSION_NAME:coordinator.0" \
            "${ENV_VARS}exec $(printf '%q' "$WRAPPER") $(printf '%q' "$RENDERED_PROMPT_FILE") $(printf '%q' "$TMP_PROMPT")" C-m
    else
        # Gemini CLI: scripts/coordinator-gemini.sh reloads the project's
        # .swarm/.env (#691), picks -i vs -p from COORDINATOR_VERBOSE (and prints the
        # stay-interactive notice from the reloaded value), removes
        # the request file and surfaces gemini's truncated API errors. No exec,
        # so the pane drops back to a shell afterwards, as before.
        ENV_VARS=""
        [ -n "${COORD_MODEL:-}" ] && ENV_VARS+="COORD_MODEL=$(printf '%q' "$COORD_MODEL") "
        WRAPPER="$LLM_SWARM_DIR/scripts/coordinator-gemini.sh"
        tmux send-keys -t "$SESSION_NAME:coordinator.0" \
            "${ENV_VARS}$(printf '%q' "$WRAPPER") $(printf '%q' "$RENDERED_PROMPT_FILE") $(printf '%q' "$TMP_PROMPT")" C-m
    fi
elif [ "$COORD_MODE" = "split" ]; then
    # COORD_MODE=split (issue #767): the conversation session is only ever typed
    # into by the operator, so a wake prompt is dropped, not pasted. The work
    # run (not this script) handles the inbox; urgent items show as the 📥 flag.
    [ "$PROMPT_EXPLICIT" = "1" ] && log_event coord.wake.skip "reason=split_mode"
elif { [ "$COORD_CMD" = "claude" ] || [ "$COORD_CMD" = "agy" ]; } && [ "${COORDINATOR_HEADLESS:-0}" != "1" ]; then
    # Live-REPL re-prompt path: claude is already running in the pane and
    # we want to send a follow-up message into the existing conversation.
    # tmux load-buffer + paste-buffer handles multi-line content correctly
    # (bracketed-paste support in modern terminals), then we press Enter
    # to submit it to claude's input prompt.
    #
    # issue #295: every wake path — watcher on_outcome, outbox on_message,
    # and a manual `llm-start.sh "<prompt>"` re-run — funnels through this
    # same elif once the coordinator pane is a live, busy REPL, so this is
    # the single injection site to fix. reprompt_inject (defined above)
    # applies issue #291's settle-then-verify-then-retry-once sequence
    # instead of the old bare paste+instant-Enter. A failed-after-retry
    # submit (rc 1) is logged, not fatal to the rest of this script's
    # launch/attach flow. A deferred submit (rc 2, issue #422 — the
    # composer held an unsubmitted human draft) is likewise non-fatal here,
    # but IS surfaced to the caller as this whole script's exit status
    # (REPROMPT_DEFERRED, checked at the very end) so a caller like
    # coordinator-watch.sh's wake dispatchers can tell "retry this prompt
    # later" apart from every other outcome — see that reprompt_inject's
    # own header comment for the full return-code contract.
    #
    # issue #593: PROMPT_EXPLICIT=0 means no positional prompt was passed —
    # INITIAL_PROMPT only holds the startup-checklist default here, and
    # every real wake path (coordinator-watch.sh's dispatchers, a manual
    # `llm-start.sh "<prompt>"` re-run) always passes one explicitly, so
    # this branch is reached only by a bare `llm-start.sh` re-run. Skip the
    # inject entirely rather than resend the default into a live session.
    if [ "$PROMPT_EXPLICIT" = "1" ]; then
        # issue #1087: with CMINDER_WAKE_GATE=1, corpusminder's WAKE brief rides
        # along in the doorbell; the gate script also logs a fallback ring and remembers
        # the inbox items (marked rung by commit, after delivery). Off (the default) it prints nothing and logs nothing.
        GATE_BRIEF=""
        GATE_RANG=""
        if [ "${CMINDER_WAKE_GATE:-0}" = "1" ] && [ -x "$LLM_SWARM_DIR/scripts/cminder-wake-gate.sh" ]; then
            GATE_BRIEF="$(EVENTS_LOG="$EVENTS_LOG" "$LLM_SWARM_DIR/scripts/cminder-wake-gate.sh" ring --project "$PWD" 2>/dev/null)" || GATE_BRIEF=""
            GATE_RANG=1
        fi
        TMP_PROMPT=$(mktemp)
        if [ -n "$GATE_BRIEF" ]; then
            printf '%s\n\n%s\n' "$INITIAL_PROMPT" "$GATE_BRIEF" > "$TMP_PROMPT"
        else
            printf '%s\n' "$INITIAL_PROMPT" > "$TMP_PROMPT"
        fi
        REPROMPT_RC=0
        # issue #421 (ADR 0005 Option 1): a claude coordinator is woken by a
        # harness-native SendMessage doorbell first — nothing is pasted, so an
        # operator's unsubmitted draft is untouched. Any failure (no coordinator
        # session of that name, e.g. one launched before this shipped; courier
        # error/timeout) logs coord.wake.doorbell_failed and falls through to the
        # guarded paste below, which stays the only path for agy/gemini/codex
        # (ADR S5) and COORD_DOORBELL=0.
        DOORBELL_DONE=0
        if [ "$COORD_CMD" = "claude" ] && [ "${COORD_DOORBELL:-1}" != "0" ]; then
            if EVENTS_LOG="$EVENTS_LOG" "$LLM_SWARM_DIR/scripts/coord-doorbell.sh" "$PWD" "$TMP_PROMPT"; then
                DOORBELL_DONE=1
            else
                log_event coord.wake.fallback "from=doorbell to=send-keys"
            fi
        fi
        [ "$DOORBELL_DONE" = "1" ] || reprompt_inject "$SESSION_NAME:coordinator.0" "$TMP_PROMPT" || REPROMPT_RC=$?
        # issue #1087: only a delivered doorbell (rc 0) marks the gate's items rung; a
        # failed (1) or deferred (2) one leaves them for the next ring.
        if [ -n "$GATE_RANG" ] && [ "$REPROMPT_RC" = "0" ]; then
            EVENTS_LOG="$EVENTS_LOG" "$LLM_SWARM_DIR/scripts/cminder-wake-gate.sh" commit --project "$PWD" >/dev/null 2>&1 || true
        fi
        rm -f "$TMP_PROMPT"
        [ "$REPROMPT_RC" = "2" ] && REPROMPT_DEFERRED=1
    else
        log_event coord.wake.skip "reason=bare_rerun_no_prompt"
    fi
fi

# COORD_VIEWER=1 (#785, docs/coordinator-viewer.md): put the read-only
# conversation viewer in the coordinator window, below the Claude session
# (which stays pane 0, so every `.0` target keeps hitting the session). Off by
# default; idempotent. A failure here never blocks the launch.
if [ "${COORD_VIEWER:-0}" = "1" ]; then
    coord_layout_on "$SESSION_NAME" "$PWD" "$LLM_SWARM_DIR" "${COORD_VIEWER_PCT:-75}" || echo "WARN: COORD_VIEWER=1 but the viewer pane could not be added" >&2
fi

# Optionally spawn coordinator-watch.sh as a second pane inside the util
# window (alongside the bare bash from the ensure-block above). The
# unattended supervisor pattern stays one command instead of two terminals.
# WATCH=1 enables; POST_OUTCOMES + OUTCOME_HOOK propagate from caller env
# (so `WATCH=1 POST_OUTCOMES=1 OUTCOME_HOOK=/path ./llm-start.sh` gives
# you coordinator + watcher + audit posting from a single invocation).
# Idempotent: detects an existing watcher pane via its pane_start_command
# and skips the split when one is already running.
#
# DEAD panes must not count as "already running" (#391). coordinator-watch
# self-kills when it detects its own script changed on disk (#296), and the
# swarm's remain-on-exit leaves the pane in place afterward — still reporting
# its original pane_start_command. Matching on that alone made this guard
# suppress exactly the respawn the self-kill exists to prompt: corpusminder-
# spring and SAMlytics ran ~23h unwatched while every llm-start.sh re-run
# reported "already running". The louder the self-kill, the more reliably
# recovery was blocked.
#
# Echoes "live" when a RUNNING watcher pane is present in window $1; otherwise
# echoes the pane index of each DEAD watcher corpse, one per line (nothing at
# all when the window has no watcher pane in any state).
watcher_pane_scan() {
    local target="$1" script="$2"
    local dead idx startcmd live=0
    local corpses=()
    while IFS=' ' read -r dead idx startcmd; do
        case "$startcmd" in
            *"$script"*)
                if [ "$dead" = "1" ]; then
                    corpses+=("$idx")
                else
                    live=1
                fi
                ;;
        esac
    done < <(tmux list-panes -t "$target" \
                  -F '#{pane_dead} #{pane_index} #{pane_start_command}' 2>/dev/null)

    if [ "$live" = "1" ]; then
        echo "live"
    elif [ ${#corpses[@]} -gt 0 ]; then
        printf '%s\n' "${corpses[@]}"
    fi
}

if [ "${WATCH:-1}" = "1" ]; then
    WATCH_SCRIPT="$LLM_SWARM_DIR/scripts/coordinator-watch.sh"
    WATCH_PANE_SCAN="$(watcher_pane_scan "$SESSION_NAME:util" "$WATCH_SCRIPT")"
    if [ "$WATCH_PANE_SCAN" = "live" ]; then
        echo "coordinator-watch pane already running in '$SESSION_NAME:util' — skipping spawn"
    else
        # Reap corpses first so the util window doesn't collect one dead pane
        # per restart cycle.
        for _corpse in $WATCH_PANE_SCAN; do
            tmux kill-pane -t "$SESSION_NAME:util.$_corpse" 2>/dev/null \
                && echo "Removed dead coordinator-watch pane $_corpse in '$SESSION_NAME:util' (#391)"
        done
        # printf %q makes every value safe for re-parsing in the new shell,
        # which matters for OUTCOME_HOOK paths and prompts that may contain
        # spaces or quotes.
        WATCH_CMD=""
        for _v in POST_OUTCOMES OUTCOME_HOOK DEBOUNCE_SECS WAKE_PROMPT POLL_SECS WORKSPACE SWEEP; do
            _val="${!_v:-}"
            [ -n "$_val" ] && WATCH_CMD+="$_v=$(printf '%q' "$_val") "
        done
        WATCH_CMD+="$WATCH_SCRIPT $(printf '%q' "$PWD")"
        # -v -b splits above (watcher on top, bash on bottom). -c $PWD makes
        # both panes share a cwd. tmux uses the util window's first pane
        # as the split source automatically when -t targets a window.
        tmux split-window -d -v -b -t "$SESSION_NAME:util" -c "$PWD" "$WATCH_CMD"
        echo "Spawned coordinator-watch as a pane in '$SESSION_NAME:util'"
        if [ "${POST_OUTCOMES:-0}" = "1" ] && [ -z "${OUTCOME_HOOK:-}" ]; then
            echo "  WARN: POST_OUTCOMES=1 but no OUTCOME_HOOK set — sweep will use dry-run stub (no real posts)"
        fi
    fi
else
    # issue #756: WATCH=0 spawns no watcher, so a watcher that died earlier
    # stays dead and silent. Warn (nothing printed when it is alive, was
    # stopped on purpose, or never ran here).
    "$LLM_SWARM_DIR/scripts/watcher-check.sh" "$PWD" || true
fi

# Optionally spawn gh-status-bar.sh in a 'status' window. Updates the tmux
# session's status-right with live open-issue / open-PR / closed-today
# counts so they're visible from every window. Independent of WATCH — the
# status bar polls gh on its own cadence (default 60s) regardless of
# whether worker outcomes are landing.
if [ "${STATUS:-0}" = "1" ]; then
    if tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null | grep -x 'status' >/dev/null; then
        echo "tmux window '$SESSION_NAME:status' already exists — skipping status spawn"
    else
        STATUS_SCRIPT="$LLM_SWARM_DIR/scripts/gh-status-bar.sh"
        STATUS_CMD=""
        for _v in STATUS_INTERVAL STATUS_LENGTH STATUS_FORMAT GH_TIMEOUT; do
            _val="${!_v:-}"
            [ -n "$_val" ] && STATUS_CMD+="$_v=$(printf '%q' "$_val") "
        done
        STATUS_CMD+="$STATUS_SCRIPT $(printf '%q' "$SESSION_NAME") $(printf '%q' "$PWD")"
        tmux new-window -d -t "$SESSION_NAME" -n status "$STATUS_CMD"
        echo "Spawned gh-status-bar in tmux window '$SESSION_NAME:status'"
    fi
fi

# Attach or switch to the session
if [ "${NON_INTERACTIVE:-0}" != "1" ]; then
    echo "Connecting to Coordinator (socket: $SWARM_SOCKET)..."
    echo "  Reattach later from this repo: $LLM_SWARM_DIR/llm-start.sh"
    echo "  Or directly: tmux -L $SWARM_SOCKET attach -t $SESSION_NAME"
    if $IN_TMUX; then
        # If we are already in tmux, switch the client to the new session
        tmux switch-client -t "$SESSION_NAME"
    else
        # Otherwise, attach normally
        tmux attach -t "$SESSION_NAME"
    fi
else
    echo "NON_INTERACTIVE is set. Session $SESSION_NAME created but not attaching."
    echo "Attach with: tmux -L $SWARM_SOCKET attach -t $SESSION_NAME"
fi

# issue #422: a deferred reprompt (composer held an unsubmitted human
# draft) is the one outcome this script has to report distinctly — see
# REPROMPT_DEFERRED's declaration above and reprompt_inject's return-code
# contract. Everything else in this run (session/window setup, the WATCH/
# STATUS panes, the attach above) already happened normally; this is only
# about the wake-prompt delivery itself, so it's checked last, as this
# script's final exit status rather than short-circuiting any of that.
if [ "$REPROMPT_DEFERRED" = "1" ]; then
    exit 3
fi
