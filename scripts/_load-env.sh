#!/usr/bin/env bash
# _load-env.sh — sourceable env loader for llm-swarm-runner scripts.
#
# Applies <project>/.swarm/.env, then <sandbox>/.env (host-level, gitignored),
# then <sandbox>/.env.example to the current shell, leaving already-set
# variables untouched. Caller-supplied env wins.
#
# Usage:
#   . "$LLM_SWARM_DIR/scripts/_load-env.sh" [project-dir]
#
# Final precedence (highest wins):
#   1. shell env (anything already exported)
#   2. <project-dir>/.swarm/.env      per-project durable override
#   3. <sandbox>/.env                 this machine's defaults (gitignored)
#   4. <sandbox>/.env.example         shipped defaults (tracked)
#
# Tier 3 is where a host's physical reality goes -- HOST_MAX_WORKERS sized to
# this box's RAM, FAND_DATA_ROOT, and so on -- so those values don't have to be
# repeated in every project's .swarm/.env and never get committed upstream.
#
# Parsing rules:
#   - blanks and # comments skipped
#   - KEY=VALUE only (export prefix tolerated, stripped)
#   - surrounding single or double quotes on VALUE stripped
#   - inline comments NOT supported (kept literal — keep .env entries clean)
#
# Host-only keys: HOST_MAX_WORKERS, HOST_MAX_LOAD1, HOST_MIN_MEM_AVAIL_MB,
# HOST_SPAWN_STAGGER_SECS, HOST_STATE_DIR, TEST_SLOT_DIR and TEST_SLOT_COUNT
# (the machine-wide test-run cap, #1030) describe the box, not the
# project, so tier 2 (<project>/.swarm/.env) is NOT allowed to set them. A
# project file that does gets a one-line warning and the key is skipped.
# Reason (2026-09-29): fand-app's .swarm/.env said HOST_MAX_WORKERS=12 while
# the host .env said 14, and llm-start.sh exports the loaded value into the
# coordinator's tmux env, so each swarm ran with its own idea of the "host"
# cap and 15 workers were counted against a 14 cap.

# Don't enable -u / -e here; this is sourced into scripts that may not have
# them. Use guards on each var read instead.

# Keys that only the host tiers (3, 4) or the shell may set. See header.
_LOAD_ENV_HOST_ONLY_KEYS=" HOST_MAX_WORKERS HOST_MAX_LOAD1 HOST_MIN_MEM_AVAIL_MB HOST_SPAWN_STAGGER_SECS HOST_STATE_DIR TEST_SLOT_DIR TEST_SLOT_COUNT "

_apply_env_file() {
    local f="$1"
    local project_tier="${2:-0}"
    [ -f "$f" ] || return 0
    local line k v
    while IFS= read -r line || [ -n "$line" ]; do
        # blank / comment
        [[ -z "${line// }" ]] && continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        # KEY=VAL with optional `export ` prefix
        if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            k="${BASH_REMATCH[2]}"
            v="${BASH_REMATCH[3]}"
            # strip optional surrounding quotes
            if [[ "$v" =~ ^\".*\"$ ]] || [[ "$v" =~ ^\'.*\'$ ]]; then
                v="${v:1:${#v}-2}"
            fi
            # host-only keys are ignored in the project tier (see header)
            if [ "$project_tier" = "1" ] && [[ "$_LOAD_ENV_HOST_ONLY_KEYS" == *" $k "* ]]; then
                echo "warn: $f sets $k; host-only keys are ignored in <project>/.swarm/.env (set it in <sandbox>/.env)" >&2
                continue
            fi
            # Export if unset (empty-but-set values from the caller still win),
            # OR if the current value is one an earlier load filled from a file
            # tier (inherited via SWARM_ENV_DERIVED_KEYS, #1128) that no file has
            # re-set during THIS load. So a later-edited project .swarm/.env beats
            # a stale .env.example default the coordinator inherited at startup,
            # while a value the operator exported themselves still wins.
            if [ -z "${!k+x}" ] || { [[ "$_LOAD_ENV_INHERITED_DERIVED" == *" $k "* ]] && [[ "$_LOAD_ENV_SET_THIS_PASS" != *" $k "* ]]; }; then
                export "$k=$v"
                _LOAD_ENV_SET_THIS_PASS+=" $k "
                [[ "$SWARM_ENV_DERIVED_KEYS" == *" $k "* ]] || SWARM_ENV_DERIVED_KEYS+=" $k "
                # Remember keys filled from files (not the caller) so llm-start.sh
                # can keep them out of the tmux server's global env (#660).
                # Plain shell var on purpose: never exported.
                SWARM_ENV_FILE_KEYS+=" $k"
            fi
        fi
    done < "$f"
    # Force success — the last iteration's body may return non-zero when
    # the final `[ -z "${!k+x}" ] && export ...` short-circuits because the
    # var was already set in the caller's env. That non-zero would propagate
    # out of the function and trip `set -e` in the caller, killing the
    # script silently before it produces any output. The coordinator
    # diagnosed this in the wild after a watcher pane died on startup with
    # POLL_SECS pre-set in the tmux session env. (See events.log /
    # provision-worker.sh sourcing chain.)
    return 0
}

# Expand ${FAND_DATA_ROOT} references inside EXTRA_MOUNTS after both env
# files are applied, so the resolved FAND_DATA_ROOT (caller env > project
# .swarm/.env > sandbox .env.example) feeds the bind-mount spec consumed
# by sandbox.sh and provision-worker.sh. See fand-poc ADR-0008. The
# allow-list form expands ONLY ${FAND_DATA_ROOT}; any other `$` in
# EXTRA_MOUNTS is left literal, so we don't accidentally pull in
# unrelated shell vars.
_expand_extra_mounts() {
    [ -n "${EXTRA_MOUNTS:-}" ] || return 0
    [[ "$EXTRA_MOUNTS" == *'${FAND_DATA_ROOT}'* ]] || return 0
    if ! command -v envsubst >/dev/null 2>&1; then
        echo "warn: envsubst not found; EXTRA_MOUNTS contains \${FAND_DATA_ROOT} but cannot expand" >&2
        return 0
    fi
    EXTRA_MOUNTS="$(FAND_DATA_ROOT="${FAND_DATA_ROOT:-}" envsubst '${FAND_DATA_ROOT}' <<< "$EXTRA_MOUNTS")"
    export EXTRA_MOUNTS
}

_load_env_main() {
    SWARM_ENV_FILE_KEYS=""
    # #1128: keys a previous load filled from a file tier travel in the exported
    # SWARM_ENV_DERIVED_KEYS (space-padded), so a child that re-sources this
    # loader can tell "inherited default" from "operator's own export".
    _LOAD_ENV_INHERITED_DERIVED=" ${SWARM_ENV_DERIVED_KEYS:-} "
    _LOAD_ENV_SET_THIS_PASS=" "
    SWARM_ENV_DERIVED_KEYS="${SWARM_ENV_DERIVED_KEYS:-}"
    local proj sandbox
    proj="${1:-$PWD}"
    # Caller may pre-set LLM_SWARM_DIR; otherwise infer from this script's path.
    sandbox="${LLM_SWARM_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

    _apply_env_file "$proj/.swarm/.env" 1      # project override (host-only keys skipped)
    _apply_env_file "$sandbox/.env"            # this host's defaults (gitignored)
    _apply_env_file "$sandbox/.env.example"    # ship defaults
    _expand_extra_mounts                       # resolve ${FAND_DATA_ROOT} sentinel
    export SWARM_ENV_DERIVED_KEYS
    unset _LOAD_ENV_INHERITED_DERIVED _LOAD_ENV_SET_THIS_PASS
}

_load_env_main "$@"

# --- Worktree path derivation (public; survives the unset below) ------------
#
# Derive the worktree directory for issue N belonging to PROJECT_DIR.
# Honors SWARM_WORKTREE_GROUPING (default `flat` for backward compat).
#
#   flat     — <parent>/wt-issue-N            (original layout, since v0)
#   project  — <parent>/<project>-worktrees/wt-issue-N
#
# Project grouping avoids the cross-project namespace collision that hits
# when multiple sibling repos under the same parent dir all issue
# `wt-issue-N` paths and a deleted-then-recreated sibling worktree
# clobbers a live one. See fand-guide/.swarm-policy.md "Worktree namespace
# collisions" and the orphan-cleanup standing authorization in operator
# memory.
#
# Usage:
#   . _load-env.sh "$PROJECT_DIR"
#   WT=$(swarm_worktree_dir "$PROJECT_DIR" "$ISSUE")
swarm_worktree_dir() {
    local project_dir="$1"
    local issue="$2"
    local parent base
    parent="$(dirname "$project_dir")"
    base="$(basename "$project_dir")"
    case "${SWARM_WORKTREE_GROUPING:-flat}" in
        project)
            echo "$parent/${base}-worktrees/wt-issue-$issue"
            ;;
        flat|"")
            echo "$parent/wt-issue-$issue"
            ;;
        *)
            echo "warn: unknown SWARM_WORKTREE_GROUPING='${SWARM_WORKTREE_GROUPING}', falling back to 'flat'" >&2
            echo "$parent/wt-issue-$issue"
            ;;
    esac
}

# Derive the discovery directory (where to scan for *this project's* worktrees).
#
# issue #357: appending /wt-issue-* to this directly (the original,
# still-supported pattern for callers that need a raw scan root) is only
# safe under SWARM_WORKTREE_GROUPING=project, where the directory is
# exclusive to this project. Under flat (the historical default), it's the
# project's PARENT dir — shared with any sibling repo checked out
# alongside it — so a same-named wt-issue-N belonging to a different
# project's swarm silently matches too, and issue numbers carry no project
# identity to catch the mixup. Prefer swarm_own_worktree_dirs() below,
# which is immune to this regardless of grouping mode.
swarm_worktree_parent() {
    local project_dir="$1"
    local parent base
    parent="$(dirname "$project_dir")"
    base="$(basename "$project_dir")"
    case "${SWARM_WORKTREE_GROUPING:-flat}" in
        project)
            echo "$parent/${base}-worktrees"
            ;;
        flat|""|*)
            echo "$parent"
            ;;
    esac
}

# swarm_own_worktree_dirs <project_dir>
#
# issue #357: lists THIS project's own worker worktree directories, one per
# line — the fix for swarm_worktree_parent()'s cross-project glob exposure
# under flat grouping (see its header above). Source of truth is `git
# worktree list` run against $project_dir's own repo: the authoritative
# registry of every worktree git actually created for it, regardless of
# directory naming or SWARM_WORKTREE_GROUPING layout. A foreign directory
# that merely happens to be named wt-issue-N can never appear here, because
# it was never `git worktree add`-ed against this repo.
#
# Also picks up DANGLING-registration worktrees (issue #225: after a
# Docker daemon restart, a worktree dir can survive while the main repo's
# `.git/worktrees/<name>` administrative area backing it is gone — `git
# worktree list` no longer lists it at all, since that registry entry IS
# the thing that's missing). A self-review on this issue's own fix caught
# that routing sweep-swarm-outcomes.sh/swarm-scoreboard.sh through a
# healthy-only listing silently stopped them seeing outcomes/eval-log rows
# from a worktree in exactly this state — the same one
# reap-orphan-worktrees.sh still reaps by design. So both scan roots
# (flat and project grouping — the caller's SWARM_WORKTREE_GROUPING might
# differ from whatever a stale worktree was created under) are also
# globbed for wt-issue-N dirs `git worktree list` didn't already return,
# each verified by reading its own `.git` file's `gitdir:` target and
# requiring it resolve under $project_dir's own `<common-dir>/worktrees/`
# — the same ownership fact reap-orphan-worktrees.sh's reap_dangling()
# relies on before removing anything, so a foreign dangling worktree still
# can't be mistaken for this project's.
#
# Excludes the project's own main worktree. Restricted to the
# wt-issue-<N> naming convention this project's tooling creates
# (provision-worker.sh / swarm_worktree_dir) — pass a second arg of "all"
# to include non-numbered worktrees too (rare: a manual `git worktree add`
# outside the swarm tooling).
#
# Fail-quiet: if $project_dir isn't a git repo (or `git worktree list`
# otherwise errors), prints nothing rather than falling back to a glob —
# unlike is_our_worktree()'s fail-OPEN policy in coordinator-watch.sh
# (which exists to preserve pre-#357 behavior for an already-running
# watcher's event filter), a cold listing has no prior behavior to
# preserve, so failing quiet is the safer default for a script about to
# `rm -rf` or otherwise act on the result.
swarm_own_worktree_dirs() {
    local project_dir="$1" mode="${2:-}"
    local main_dir common_dir wt wt_real parent1 parent2 cand admin_dir
    main_dir="$(cd "$project_dir" 2>/dev/null && pwd -P)" || return 0
    common_dir="$(git -C "$project_dir" rev-parse --git-common-dir 2>/dev/null)" || return 0
    case "$common_dir" in
        /*) ;;
        *) common_dir="$project_dir/$common_dir" ;;
    esac

    local -A seen=()
    while IFS= read -r wt; do
        [ -n "$wt" ] || continue
        wt_real="$(cd "$wt" 2>/dev/null && pwd -P)" || wt_real="$wt"
        [ "$wt_real" = "$main_dir" ] && continue
        # Key by the canonical path (issue #1005): a symlinked parent made the
        # same worktree show up under two spellings (git registry vs glob).
        seen["$wt_real"]=1
    done < <(git -C "$project_dir" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print substr($0, 10)}')

    parent1="$(dirname "$project_dir")"                                # flat
    parent2="$parent1/$(basename "$project_dir")-worktrees"            # project
    for cand in "$parent1"/wt-issue-*/ "$parent2"/wt-issue-*/; do
        cand="${cand%/}"
        [ -d "$cand" ] || continue
        cand="$(cd "$cand" 2>/dev/null && pwd -P)" || continue
        [ -n "${seen[$cand]:-}" ] && continue
        [ -f "$cand/.git" ] || continue
        admin_dir="$(sed -n 's/^gitdir: //p' "$cand/.git" 2>/dev/null | sed -n 1p)"
        case "$admin_dir" in
            "$common_dir/worktrees/"*) seen["$cand"]=1 ;;
        esac
    done

    for wt in "${!seen[@]}"; do
        if [ "$mode" = "all" ]; then
            # issue #1168: swarm-mirror-* are sibling-repo mirrors made by
            # sibling-mirrors.sh in ANOTHER repo's tree, never a worker worktree.
            case "$(basename "$wt")" in swarm-mirror-*) continue ;; esac
            echo "$wt"
        else
            case "$(basename "$wt")" in
                wt-issue-[0-9]*) echo "$wt" ;;
            esac
        fi
    done
}

# swarm_close_chk_windows <session_name> <issue>
#
# issue #550: closes any top-level `chk-<issue>` check-on-done window(s) —
# the fallback coordinator-watch.sh's execute_check uses only when no
# `iss-<issue>` window exists to host the check as a pane instead. Matches
# the window's bare name or a `chk-<issue>:<state>` idle-marker rename, and
# kills by INDEX, not name — a crashed or duplicated check run can leave
# two windows sharing the same name, and `tmux kill-window -t
# session:name` silently no-ops against a duplicate (matches neither, or
# the wrong one — see issue #550's evidence: chk-999 x2, chk-1000 x3).
# Best-effort: no tmux, no session, or no match is a silent no-op. Shared
# by kill-worktree.sh and kill-finished-workers.sh's window-only reap path
# so both close a stale check window the same way.
swarm_close_chk_windows() {
    local session="$1" issue="$2"
    command -v tmux >/dev/null 2>&1 || return 0
    tmux has-session -t "$session" 2>/dev/null || return 0
    local idx wname
    while IFS=$'\t' read -r idx wname; do
        [ -n "$idx" ] || continue
        case "$wname" in
            "chk-$issue"|"chk-$issue:"*)
                tmux kill-window -t "${session}:${idx}" 2>/dev/null || true
                ;;
        esac
    done < <(tmux list-windows -t "$session" -F '#{window_index}'$'\t''#{window_name}' 2>/dev/null)
}

# Cleanup internal-only helpers from caller scope so they don't leak.
# `swarm_worktree_dir`, `swarm_worktree_parent`, `swarm_own_worktree_dirs`
# and `swarm_close_chk_windows` are public — left in scope.
unset -f _apply_env_file _expand_extra_mounts _load_env_main
