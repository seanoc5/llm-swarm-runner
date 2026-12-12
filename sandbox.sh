#!/usr/bin/env bash
#
# sandbox.sh — Generalized LLM Sandbox
set -euo pipefail

# --- Configuration ---
# Default to current directory if no path is provided
PROJECT_DIR="$(realpath "${1:-$PWD}")"
# The same path with symlinks NOT resolved (issue #950): the trust entry below
# must cover both spellings of a symlinked worktree root.
PROJECT_DIR_UNRESOLVED="$(realpath -s "${1:-$PWD}" 2>/dev/null || printf '%s' "$PROJECT_DIR")"
if [ $# -gt 0 ]; then shift; fi

# Determine the agent (claude, gemini, codex, agy, listener, or bash)
AGENT="bash"
if [[ $# -gt 0 ]]; then
    if [[ "$1" == "claude" || "$1" == "gemini" || "$1" == "codex" || "$1" == "agy" || "$1" == "listener" ]]; then
        AGENT="$1"
        shift
    fi
fi

IMAGE="llm-swarm-runner:latest"

# Build if image doesn't exist
if ! docker image inspect "$IMAGE" &>/dev/null; then
    echo "Building sandbox image..."
    "$(dirname "$0")/scripts/build-image.sh"
fi

# Dockerfile drift (#517): warn when the image was built from a different
# Dockerfile than the one checked in. build-image.sh stamps the label; an
# image built by a bare `docker build` has no label and warns once per run.
_df_want="$(git -C "$(dirname "$0")" hash-object Dockerfile 2>/dev/null || true)"
_df_have="$(docker image inspect "$IMAGE" --format '{{index .Config.Labels "dockerfile_sha"}}' 2>/dev/null || true)"
if [ -n "$_df_want" ] && [ "$_df_want" != "$_df_have" ]; then
    echo "WARN sandbox: $IMAGE was built from a different Dockerfile (image label: ${_df_have:-none}); workers run stale tooling until you run scripts/build-image.sh" >&2
fi
unset _df_want _df_have

# Ensure host config dirs exist for persistence
mkdir -p "$HOME/.claude" "$HOME/.codex" "$HOME/.npm-global"
if [ ! -f "$HOME/.bash_history_sandbox" ]; then
    touch "$HOME/.bash_history_sandbox"
fi
touch "$HOME/.claude.json"

# --- Per-container ~/.claude.json copy (#286) ---
# ~/.claude.json is CLI-managed via write-temp-then-rename. A FILE-level bind
# mount pins the inode present at container start, so every host-side rewrite
# (and, since every container mounted the SAME file, every sibling
# container's rewrite too) orphans the view every other already-running
# container has of it. Observed live across a 5-worker swarm: torn reads at
# launch ("invalid JSON" dialog) and workers silently inheriting a sibling's
# regenerated, account-less config.
#
# Fix: give each container its own private on-disk copy, seeded from the
# host's current ~/.claude.json the first time we see its key, and left
# alone after that unless it goes missing or turns out to be invalid JSON
# (self-heals the exact "invalid JSON" dialog above, without a manual
# `docker exec` repair). This trades away live cross-container/host config
# sync for isolation — a deliberate call: those concurrent writers to the
# one shared file were already racing each other, so the "sync" it gives up
# was corrupting data, not delivering a real guarantee. A same-container
# rewrite can still hit the same rename-over-mountpoint EBUSY the CLI works
# around internally (degrading to an in-place write of just this file), but
# with no sibling ever sharing the inode there's no reader left for that
# window to tear.
#
# Mid-save interrupts (#630): that same rename-over-mountpoint fallback is an
# in-place truncate+write, so an interrupted save can leave this file at 0
# bytes inside a long-lived container (fand-app iss-1616, 2026-10-13). The
# checks below only run at container START; worker-listener.sh therefore
# re-validates (and repairs from the newest ~/.claude.json.tmp.*, its
# last-known-good copy, or ~/.claude/backups) before EVERY claude launch,
# logging worker.config.repaired. A per-container config DIRECTORY via
# CLAUDE_CONFIG_DIR (which would let the rename work) was not adopted: it would
# move the config out of ~ and need per-file sharing of ~/.claude.
#
# Key: WORKER_CONTAINER_NAME when set (provision-worker.sh always sets one —
# stable across a worker's restarts, unique per worker). Ad-hoc invocations
# (no container name) key off PROJECT_DIR instead, so repeated
# `sandbox.sh <dir> claude` runs against the same project reuse one copy
# (preserving login/onboarding state) without colliding with worker copies.
#
# SANDBOX_REFRESH_CLAUDE_CONFIG=1 forces a reseed from the host file even
# when the per-container copy looks fine (e.g. after re-authenticating
# claude on the host) — opt-in only, since the default is to preserve
# whatever onboarding/trust state that container has accumulated locally.
CLAUDE_CONFIG_COPY_DIR="$HOME/.claude-sandbox-configs"
mkdir -p "$CLAUDE_CONFIG_COPY_DIR"
if [ -n "${WORKER_CONTAINER_NAME:-}" ]; then
    _claude_cfg_key="$WORKER_CONTAINER_NAME"
else
    _claude_cfg_key="adhoc-$(basename "$PROJECT_DIR")-$(printf '%s' "$PROJECT_DIR" | cksum | cut -d' ' -f1)"
fi
CLAUDE_CONFIG_COPY="$CLAUDE_CONFIG_COPY_DIR/$_claude_cfg_key.claude.json"

_claude_cfg_needs_seed=0
if [ ! -s "$CLAUDE_CONFIG_COPY" ]; then
    _claude_cfg_needs_seed=1
elif command -v jq &>/dev/null && ! jq empty "$CLAUDE_CONFIG_COPY" &>/dev/null; then
    echo "WARNING: $CLAUDE_CONFIG_COPY is invalid JSON — reseeding from" \
         "$HOME/.claude.json (#286)." >&2
    _claude_cfg_needs_seed=1
fi
if [ "${SANDBOX_REFRESH_CLAUDE_CONFIG:-0}" = "1" ]; then
    _claude_cfg_needs_seed=1
fi
if [ "$_claude_cfg_needs_seed" = "1" ]; then
    cp "$HOME/.claude.json" "$CLAUDE_CONFIG_COPY"
fi
unset _claude_cfg_key _claude_cfg_needs_seed

# Pre-accept the "trust this folder" dialog (issue #950) on EVERY launch, not
# just at seed time: a copy seeded earlier (or by a plain provision) can lack
# the entry, and a --wake relaunch reuses it. Both the resolved and the
# symlinked spelling of the worktree path, since the CLI keys trust by cwd.
# shellcheck source=scripts/_claude-trust.sh
if [ -f "$(dirname "$0")/scripts/_claude-trust.sh" ]; then
    . "$(dirname "$0")/scripts/_claude-trust.sh"
    claude_config_trust_paths "$CLAUDE_CONFIG_COPY" "$PROJECT_DIR" "$PROJECT_DIR_UNRESOLVED"
fi

# Global gitconfig for the container (#918). The host ~/.gitconfig may carry
# url.*.insteadOf / pushInsteadOf rules (e.g. https -> git@github.com:) that
# fight the HTTPS rewrite below: origin resolves to ssh, the container has no
# key or known_hosts, and push dies with "Host key verification failed".
# Unless SANDBOX_SSH=1 (ssh works then), mount a copy with the
# insteadOf/pushInsteadOf rules that rewrite to ssh stripped. Rewritten each spawn via tmp+mv
# (running containers keep their old inode); `exec docker` below prevents a trap.
GITCONFIG_MOUNT_SRC="$HOME/.gitconfig"
if [ "${SANDBOX_SSH:-0}" != "1" ] && [ -f "$HOME/.gitconfig" ] && command -v git &>/dev/null; then
    _gc_dir="$HOME/.claude-sandbox-configs"
    # cp -p keeps the source mode: a 600 gitconfig (tokens, extraheader) must
    # not become world-readable in the copy.
    if mkdir -p "$_gc_dir" && _gc_tmp="$(mktemp "$_gc_dir/.gitconfig.XXXXXX")" && cp -p "$HOME/.gitconfig" "$_gc_tmp"; then
        # Strip only rules that rewrite TO ssh: the subsection (url.<base>.) is
        # the rewrite target, so match base = ssh://... or scp-style user@host:.
        # https->https rewrites and other settings stay.
        while IFS= read -r _gc_key; do
            [ -n "$_gc_key" ] && { git config --file "$_gc_tmp" --unset-all "$_gc_key" || true; }
        done < <(git config --file "$_gc_tmp" --name-only --get-regexp '^url\.(ssh://.*|[^/:@]+@[^/]*:.*)\.(insteadof|pushinsteadof)$' 2>/dev/null | sort -u)
        if mv -f "$_gc_tmp" "$_gc_dir/gitconfig.filtered"; then
            GITCONFIG_MOUNT_SRC="$_gc_dir/gitconfig.filtered"
        else
            echo "WARNING: could not write filtered gitconfig; mounting raw ~/.gitconfig (#918: insteadOf rules may break git push)" >&2
        fi
    else
        echo "WARNING: could not copy ~/.gitconfig for filtering; mounting raw ~/.gitconfig (#918: insteadOf rules may break git push)" >&2
    fi
    [ -n "${_gc_tmp:-}" ] && rm -f "$_gc_tmp"
    unset _gc_dir _gc_tmp _gc_key
fi

# --- Mount strategy ---
# Maps host configs into the container's standard home (/home/sandbox)
GIT_WORKTREE_ENV_OPTS=()
MOUNTS=(
    -v "$PROJECT_DIR:$PROJECT_DIR:rw"
    -v "$HOME/.claude:/home/sandbox/.claude:rw"
    # Shadow ~/.claude/chrome with a per-container tmpfs (#518): the
    # container's claude regenerates chrome-native-host on startup with its
    # own (container-only) binary path, which breaks the operator's Claude
    # in Chrome bridge on the host. Workers never need the bridge.
    --mount "type=tmpfs,destination=/home/sandbox/.claude/chrome,tmpfs-mode=1777"
    -v "$CLAUDE_CONFIG_COPY:/home/sandbox/.claude.json:rw"
    -v "$HOME/.codex:/home/sandbox/.codex:rw"
    -v "$GITCONFIG_MOUNT_SRC:/home/sandbox/.gitconfig:ro"
    -v "$HOME/.config/gh:/home/sandbox/.config/gh:ro"
    -v "$HOME/.bash_history_sandbox:/home/sandbox/.bash_history:rw"
    # Worker Claude Code install (#742). Read-only: the only writer is
    # scripts/update-worker-claude.sh on the host, so workers cannot update
    # (or race each other updating) a binary other workers are running.
    -v "$HOME/.npm-global:/home/sandbox/.npm-global:ro"
    -v "$HOME/.npm:/home/sandbox/.npm:rw"
)

# SSH identity (#638). By default a worker gets NO ssh: the operator's key
# logs in to other hosts (live kdeyoga on minti9), so any stray `ssh host`
# inside a container had operator rights there. Git over GitHub goes over
# HTTPS with GH_TOKEN instead (see the SSH block further down).
# SANDBOX_SSH=1 restores the old behaviour: ~/.ssh mounted read-only (at the
# host path and at /home/sandbox/.ssh) plus agent forwarding.
# This is protection against accidents, not a security boundary: the Docker
# socket mount can still reach host files.
SANDBOX_SSH="${SANDBOX_SSH:-0}"
if [ "$SANDBOX_SSH" = "1" ]; then
    MOUNTS+=(
        -v "$HOME/.ssh:$HOME/.ssh:ro"
        -v "$HOME/.ssh:/home/sandbox/.ssh:ro"
    )
fi

# Extra git config for this container only, delivered via GIT_CONFIG_COUNT
# env vars (the mounted ~/.gitconfig is read-only). Entries are collected in
# these parallel arrays and emitted once, after the caller's own
# GIT_CONFIG_* entries, by the "SSH Agent Forwarding" block below.
SANDBOX_GIT_CFG_KEYS=()
SANDBOX_GIT_CFG_VALS=()

# Global hooks registered in ~/.claude/settings.json (which the container
# sees via the mount above) are written with the HOST's absolute home, e.g.
# /home/sean/.claude/hooks/x.sh, but the container's home is /home/sandbox,
# so the command died with "not found" after every turn (#837). Bind the
# hooks dir read-only at the host path too (same trick as the opt-in ~/.ssh
# mount above, SANDBOX_SSH=1).
# Skipped when absent, or when the host home is the container home (the
# rw mount already covers it).
if [ -d "$HOME/.claude/hooks" ] && [ "$HOME" != "/home/sandbox" ]; then
    MOUNTS+=(-v "$HOME/.claude/hooks:$HOME/.claude/hooks:ro")
fi

# ~/.gemini holds gemini-cli's settings.json (auth + MCP server config).
# Workers inherit the host's config (e.g. the open-brain MCP server) without
# re-configuring per-container. The dir itself must be writable: gemini-cli
# writes state/history/tmp there at startup, and with the whole dir mounted
# ro it hangs silently before its first API call (2026-10-01, 0.40.1 and
# 0.62.0 alike). So: a per-container tmpfs, with the host's config files
# bound ro on top. Each entry is skipped if absent on the host.
if [ -d "$HOME/.gemini" ]; then
    MOUNTS+=(--mount "type=tmpfs,destination=/home/sandbox/.gemini,tmpfs-mode=1777")
    for _g in settings.json GEMINI.md extensions skills; do
        if [ -e "$HOME/.gemini/$_g" ]; then
            MOUNTS+=(-v "$HOME/.gemini/$_g:/home/sandbox/.gemini/$_g:ro")
        fi
    done
fi

# Host Antigravity CLI (agy) binary + OAuth token (mirrors worker Claude #742).
# Mounting the host agy binary read-only keeps worker containers on the same
# agy release (and Gemini 4 model catalog) without rebuilding the 7+ GB image.
# Prefer Antigravity OAuth when present on the host unless AGY_USE_API_KEY=1
# (mirrors COORDINATOR_USE_API_KEY=0 for Claude Max). Staged read-only under
# /run/ and copied into the container's writable ~/.gemini tmpfs by entrypoint.sh
# so parallel workers never race writing the host token file.
AGY_HAS_OAUTH=0
if [ "${SANDBOX_HOST_AGY:-1}" != "0" ]; then
    _agy_bin="$(command -v agy 2>/dev/null || true)"
    [ -n "$_agy_bin" ] && _agy_bin="$(readlink -f "$_agy_bin" 2>/dev/null || true)"
    if [ -n "$_agy_bin" ] && [ -f "$_agy_bin" ] && [ -x "$_agy_bin" ]; then
        MOUNTS+=(-v "$_agy_bin:/usr/local/bin/agy:ro")
    fi
    unset _agy_bin
fi
_sandbox_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -x "$_sandbox_dir/entrypoint.sh" ]; then
    MOUNTS+=(-v "$_sandbox_dir/entrypoint.sh:/usr/local/bin/entrypoint.sh:ro")
fi
unset _sandbox_dir
if [ "${AGY_USE_API_KEY:-0}" != "1" ] && [ -r "$HOME/.gemini/antigravity-cli/antigravity-oauth-token" ]; then
    AGY_HAS_OAUTH=1
    MOUNTS+=(-v "$HOME/.gemini/antigravity-cli/antigravity-oauth-token:/run/agy-oauth-token:ro")
    if [ -r "$HOME/.gemini/antigravity-cli/jetski_state.pbtxt" ]; then
        MOUNTS+=(-v "$HOME/.gemini/antigravity-cli/jetski_state.pbtxt:/run/agy-jetski-state:ro")
    fi
fi

# --- Git Worktree Support ---
# Git worktrees use a .git file containing an absolute path pointing to the
# main repository's .git directory. If this directory is outside PROJECT_DIR,
# it must be mounted for git to function inside the sandbox.
if command -v git &>/dev/null && git -C "$PROJECT_DIR" rev-parse --git-dir &>/dev/null; then
    # Try --path-format=absolute (git 2.31+) fallback to realpath
    _git_common_dir="$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || realpath "$(git -C "$PROJECT_DIR" rev-parse --git-common-dir)")"

    # Check if the common dir was resolved and exists
    if [ -n "$_git_common_dir" ] && [ -d "$_git_common_dir" ]; then
        # Use realpath to handle any symlinks or relative paths for strict prefix comparison
        _proj_real="$(realpath "$PROJECT_DIR")"
        _git_real="$(realpath "$_git_common_dir")"

        if [[ "$_git_real" != "$_proj_real"* ]]; then
            # Outside PROJECT_DIR (the worktree case) — mount it explicitly.
            # When it's INSIDE PROJECT_DIR instead (this container is pointed
            # at the main checkout, not a linked worktree), PROJECT_DIR's own
            # mount below already covers it, so no separate mount is needed
            # here — but the sibling lockdown below still applies in both
            # cases.
            MOUNTS+=("-v" "$_git_real:$_git_real:rw")
        fi

        # --- Sibling worktree admin-dir lockdown (#504) ---
        # The common dir contains EVERY worktree's admin metadata
        # (git_common_dir/worktrees/<name>/), not just this one's — that's
        # how git's shared-object-database worktree design works. But only
        # THIS container's own working directory is bind-mounted in
        # (PROJECT_DIR, above); every sibling worktree's directory lives at a
        # host path this container can't see. git can't tell "doesn't exist
        # because I can't see it" apart from "doesn't exist because it was
        # deleted", so it reports every sibling as prunable — and with the
        # common dir writable (whether via the explicit mount above, or via
        # PROJECT_DIR's own mount when this container IS the main checkout),
        # `git worktree prune` (or `remove`) had full permission to act on
        # that wrong belief, deleting other LIVE workers' indexes (seanoc5/
        # llm-swarm-runner#504 incident: one worker's `worktree prune -v`
        # destroyed four siblings' + the coordinator's admin dirs).
        #
        # Fix: mount the WHOLE `worktrees/` subtree read-only, then mount
        # just THIS worktree's own admin subdir read-write, nested on top of
        # that. A bind mount nested inside an already-mounted directory
        # shadows that subtree regardless of nesting direction — verified
        # directly in both directions (see PR body): a narrower rw mount
        # nested inside a ro one restores write access only there, the same
        # way the SANDBOX_DEP_CACHE gradle mount above nests a ro mount
        # inside a rw one. `git worktree prune` still *reports* siblings as
        # prunable — it still can't see their working directories — but can
        # no longer delete their metadata: the delete fails and nothing is
        # removed.
        #
        # Mounting the directory itself, not one `-v` per sibling found at
        # launch, also means this isn't limited to worktrees that already
        # existed when the container started: a bind mount of a directory
        # is a live view of it, not a snapshot, so a sibling the host
        # creates *after* this container is running still appears through
        # this same mount (read-only, automatically) — verified directly: a
        # worktree added on the host while a container was already running
        # showed up inside it immediately, and a write into its admin dir
        # still failed. The only thing still scoped to launch time is which
        # one admin dir gets the rw override back — this container's own,
        # necessarily the only one that can matter for it.
        #
        # Identifying "which admin dir is this worktree's own" by name would
        # be wrong whenever git disambiguates a basename collision
        # (worktrees/<name>, worktrees/<name>1, ...), so instead each admin
        # dir's own `gitdir` file (its one authoritative pointer back to
        # "<worktree>/.git") is read and compared against $_proj_real; the
        # first (only) match gets the rw override. `gitdir` is normally an
        # absolute path, but git 2.48+'s `worktree.useRelativePaths` can
        # write a path relative to the admin dir itself (the same
        # convention that directory's `commondir` file already uses) —
        # resolved below before comparing. For a container pointed at the
        # MAIN checkout rather than a linked worktree, no entry under
        # worktrees/ matches (the main checkout's own admin state lives at
        # the top level, not under worktrees/, and stays rw via the mount
        # above) — every linked worktree stays read-only, which is correct:
        # a main-checkout container has no linked worktree of its own to
        # restore write access to.
        if [ -d "$_git_real/worktrees" ]; then
            # `git gc` (including the background `gc --auto` an ordinary
            # commit/fetch/merge can trigger) expires reflogs across every
            # worktree, which needs a brief lock on each sibling's HEAD —
            # exactly what the read-only mount above refuses. Left alone, a
            # backgrounded autoDetach gc that hits this mid-run writes its
            # failure to `gc.log` in the shared common dir (not per-
            # worktree), which then makes every subsequent `gc --auto`
            # anywhere in the repo — other workers, the host-side
            # coordinator — skip with a stale warning until that file ages
            # out or is removed. Disabling gc.auto inside this container
            # (only here, via an env override — not touching the repo's
            # actual on-disk config, which stays normal for the host and
            # every other container) heads that off entirely. Scoped to
            # this branch (a `worktrees/` admin tree actually exists) so a
            # plain, non-worktree project's container is unaffected — there
            # is nothing to lock down for it, so no need to touch its gc
            # behavior either.
            #
            # GIT_CONFIG_COUNT=1 here would silently CLOBBER any
            # GIT_CONFIG_COUNT/KEY_n/VALUE_n a caller already has in its own
            # environment (sandbox.sh inherits it, same as the WORKER_ENV_OPTS
            # pass-throughs below): git only reads indices 0..count-1, so a
            # caller's own entries at index 0+ would silently stop applying
            # the moment this overwrote count down to 1. Append after the
            # caller's own entries instead, forwarding each by reference
            # (`-e NAME`, no value) exactly like the WORKER_ENV_OPTS pattern,
            # so docker reads the value from this process's own environment.
            # (#638: the entry is queued in SANDBOX_GIT_CFG_* and emitted,
            # with any other sandbox-added entries, by the SSH block below.)
            SANDBOX_GIT_CFG_KEYS+=("gc.auto")
            SANDBOX_GIT_CFG_VALS+=("0")
            MOUNTS+=("-v" "$_git_real/worktrees:$_git_real/worktrees:ro")
            for _wt_admin in "$_git_real"/worktrees/*/; do
                [ -d "$_wt_admin" ] || continue
                _wt_admin="${_wt_admin%/}"
                _wt_gitdir_file="$_wt_admin/gitdir"
                [ -f "$_wt_gitdir_file" ] || continue
                _wt_path="$(cat "$_wt_gitdir_file")"
                _wt_path="${_wt_path%/.git}"
                case "$_wt_path" in
                    /*) ;;
                    *) _wt_path="$_wt_admin/$_wt_path" ;;
                esac
                if [ -d "$_wt_path" ]; then
                    _wt_path_real="$(realpath "$_wt_path" 2>/dev/null || printf '%s' "$_wt_path")"
                else
                    _wt_path_real="$_wt_path"
                fi
                if [ "$_wt_path_real" = "$_proj_real" ]; then
                    MOUNTS+=("-v" "$_wt_admin:$_wt_admin:rw")
                    break
                fi
            done
            unset _wt_admin _wt_gitdir_file _wt_path _wt_path_real

            # --- Shared .git lockdown: hooks/info/refs/logs (#615) ---
            # The sibling lockdown above only narrows `worktrees/` — every
            # OTHER top-level entry in the common dir (`hooks/`, `info/`,
            # `config`, `refs/`, `logs/`, `packed-refs`) was still part of
            # the broad rw mount above (`-v "$_git_real:$_git_real:rw"`, or
            # PROJECT_DIR's own rw mount when this container IS the main
            # checkout). #615: a worker's own `build.gradle.kts` created
            # symlinks named exactly `objects`, `refs`, `logs`, `hooks`,
            # `info`, `worktrees` and `config` pointing INTO the shared
            # common dir, and a recursive delete through them (Kotlin's
            # `deleteRecursively()`, which follows symlinks to directories)
            # emptied whatever they pointed at — permitted only because
            # those targets were writable. Lost for good: `refs/stash`,
            # `refs/notes/*`, every reflog, and any custom hooks (loose
            # objects were recoverable by re-fetching from origin by SHA,
            # since they're content-addressed and the remote already has a
            # copy — not true of the rest).
            #
            # Design, after two rounds of self-review on earlier attempts
            # (see below): mount `hooks/` and `info/` read-only outright —
            # a worker never legitimately writes either — then, for every
            # OTHER branch's loose ref file under `refs/heads/` (every file
            # except this worktree's own `$_own_branch`), nest an
            # individual read-only mount on that one file, plus its mirror
            # reflog file under `logs/refs/heads/`, and on `refs/notes/`
            # wholesale. Nothing else under `refs/` or `logs/` is touched
            # at all — `refs/heads` itself, `refs/remotes`, `refs/tags`,
            # `refs/stash`, `logs/HEAD` and every other reflog all stay
            # part of the broad rw mount, same as `objects/` and `config`.
            #
            # This is the OPPOSITE direction from the `worktrees/` lockdown
            # above (that one mounts the whole directory read-only, then
            # carves the owner's own subdir back to rw; this one leaves
            # everything rw by default and individually protects what
            # belongs to someone else) — enumerating per EXACT branch name
            # rather than mounting a whole subtree read-only avoids two
            # real bugs self-review found in the first, directory-level
            # version of this fix:
            #   - A read-only `refs/` (or `logs/`) mount, carved back to rw
            #     only for this worktree's own branch's *directory* (not
            #     the leaf ref file — git updates a ref via a `.lock` file
            #     in the SAME directory, so the carve-out has to be a
            #     directory, or the rename has nowhere to stage), is a
            #     bind mount on a *directory* that the HOST can later
            #     `rmdir` out from under it: if `git gc`/`pack-refs` packs
            #     the last loose ref under that directory (routine — e.g.
            #     this worktree's own branch is often the ONLY one under
            #     its own slash-prefix), git prunes the now-empty
            #     directory on the host side, orphaning the container's
            #     mount — permanently breaking every further commit in
            #     that worktree until the container restarts. A single
            #     FILE-level mount has no such parent-directory lifecycle
            #     to be orphaned by, so this version only ever mounts
            #     specific *files*, never a directory whose emptiness is
            #     outside this worktree's control.
            #   - Mounting all of `refs/` read-only (even with a carve-out
            #     for the owner's own branch) makes `refs/stash` read-only
            #     too, since it's a single ref file living directly in
            #     `refs/` with no narrower directory to carve out — but
            #     this project's own worker conventions (see this
            #     repository's worker system prompt) require exactly
            #     `git stash push -u -m "<tag>"` as the safe way to set
            #     work aside, so a worker must be able to write it. Never
            #     giving `refs/` itself a wholesale read-only mount avoids
            #     this collision outright instead of carving out yet
            #     another specific exception.
            #
            # Trade-off versus the directory-level version: a sibling
            # branch that's been packed (no loose file under refs/heads
            # any more — e.g. `git gc` already ran) isn't enumerated here,
            # so a worker COULD still create a new loose ref that shadows
            # an already-packed sibling's name. Narrower than it sounds in
            # practice (a branch has to be both long-lived enough to get
            # packed AND still matter to something) and no worse than this
            # fix not existing at all; full closure needs option (b) in
            # #615 (a separate git dir per worker). This also means every
            # distinct branch name gets its own protection now, regardless
            # of a shared slash-prefix — strictly better isolation than
            # the directory-level version's "whole prefix family" grant,
            # not merely a different trade-off.
            #
            # Second, wider limit of single-file mounts: they protect a
            # sibling's ref only until that ref is next REWRITTEN by
            # anyone else. Git updates a loose ref by renaming a `.lock`
            # file over it; a rename from another mount namespace (the
            # host, or the sibling's own container) is allowed and makes
            # the kernel (3.18+) drop this container's mount on that path
            # at once. So a sibling commit never fails and this container
            # never sees a stale value, but from then on that one ref is
            # writable here (as is any branch created after launch).
            # Reflogs are appended in place, not renamed, so their mounts
            # hold. Net: refs/heads protection is best-effort, strongest
            # for branches that are idle while this container lives;
            # hooks/, info/ and refs/notes/ are the firm part.
            #
            # `config`, `logs/HEAD`, `packed-refs` and `refs/stash` all
            # stay writable on purpose, not by oversight — all four were
            # found by self-review against earlier drafts of this fix:
            #   - `config`: `git push -u` (the documented worker flow,
            #     docs/advanced-usage.md) writes `branch.<name>.remote`
            #     and `.merge` into it on every first push of a branch.
            #   - `logs/HEAD`: the main checkout's own HEAD reflog (a
            #     LINKED worktree's lives in its private
            #     worktrees/<name>/logs/HEAD instead, already protected by
            #     the sibling lockdown above) — every commit appends to
            #     it, and it's a leaf file directly under `logs/`, so
            #     protecting it would need the same directory-level mount
            #     this design deliberately avoids.
            #   - `packed-refs`: every ref deletion (`git branch -d`, a
            #     pruning fetch) rewrites it by lock-and-rename, and a
            #     rename over a path that is a mount point in this same
            #     container fails (EBUSY), so a read-only mount here would
            #     break those. (A host-side rewrite would merely drop the
            #     mount, see the limit above.)
            #   - `refs/stash`: see the second self-review bug above —
            #     this project's own worker conventions require writing
            #     it.
            # Each is a real, accepted gap, not a silent one.
            for _ro_leaf in hooks info; do
                if [ -e "$_git_real/$_ro_leaf" ]; then
                    MOUNTS+=("-v" "$_git_real/$_ro_leaf:$_git_real/$_ro_leaf:ro")
                fi
            done
            unset _ro_leaf

            _own_branch="$(git -C "$PROJECT_DIR" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
            # No own branch (detached HEAD, e.g. launched mid-rebase): skip
            # sibling protection, since we can't tell which ref the rebase
            # will need to write when it finishes.
            if [ -n "$_own_branch" ] && [ -d "$_git_real/refs/heads" ]; then
                while IFS= read -r -d '' _sib_ref; do
                    _sib_name="${_sib_ref#"$_git_real/refs/heads/"}"
                    [ "$_sib_name" = "$_own_branch" ] && continue
                    MOUNTS+=("-v" "$_sib_ref:$_sib_ref:ro")
                    _sib_log="$_git_real/logs/refs/heads/$_sib_name"
                    if [ -f "$_sib_log" ]; then
                        MOUNTS+=("-v" "$_sib_log:$_sib_log:ro")
                    fi
                done < <(find "$_git_real/refs/heads" -type f ! -name '*.lock' -print0)
            fi
            if [ -d "$_git_real/refs/notes" ]; then
                MOUNTS+=("-v" "$_git_real/refs/notes:$_git_real/refs/notes:ro")
            fi
            unset _own_branch _sib_ref _sib_name _sib_log
        fi
    fi
fi

# Ensure the sandbox script directory is mounted so helper scripts (like worker-listener.sh) are available
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"
MOUNTS+=( "-v" "$SCRIPT_DIR:$SCRIPT_DIR:ro" )

# Expose the sandbox install path and the docs subtree to the worker as env
# vars. The sandbox repo is already bind-mounted ro above (same path in
# container as on host), so $LLM_SWARM_DOCS resolves to a real directory
# inside the container. Workers use it to locate the reference-docs index
# (prompts/refs.md) and the docs themselves (e.g. docs/VCS/git-github.md).
SANDBOX_DOCS_ENV_OPTS=(
    -e "LLM_SWARM_DIR=$SCRIPT_DIR"
    -e "LLM_SWARM_DOCS=$SCRIPT_DIR/docs"
)

# Allow for additional mounts via environment variable
if [ -n "${EXTRA_MOUNTS:-}" ]; then
    IFS=',' read -ra ADDR <<< "$EXTRA_MOUNTS"
    for mount_spec in "${ADDR[@]}"; do
        # Trim leading/trailing whitespace
        shopt -s extglob
        mount_spec="${mount_spec##*( )}"
        mount_spec="${mount_spec%%*( )}"
        shopt -u extglob

        # 1. Separate options (:ro, :rw)
        options=""
        path_spec="$mount_spec"
        if [[ "$path_spec" == *:ro ]]; then
            options=":ro"
            path_spec="${path_spec%:ro}"
        elif [[ "$path_spec" == *:rw ]]; then
            options=":rw"
            path_spec="${path_spec%:rw}"
        fi

        # 2. Separate host and container paths
        host_path="$path_spec"
        container_path=""
        if [[ "$path_spec" == *":"* ]]; then
            # Use non-greedy matching from the right for host_path
            # and greedy matching from the left for container_path.
            # This handles paths with multiple colons correctly.
            host_path="${path_spec%:*}"
            container_path="${path_spec##*:}"
        fi

        # 3. If container path is empty (e.g., from "host:" or just "host"),
        #    default it to the host_path.
        if [ -z "$container_path" ]; then
            container_path="$host_path"
        fi

        # 4. Final validation for host_path.
        if [ -z "$host_path" ]; then
            echo "Error: Invalid mount specification. Host path cannot be empty in '$mount_spec'" >&2
            exit 1
        fi

        # 5. Assemble the final, valid mount string for Docker
        final_mount="${host_path}:${container_path}${options}"
        MOUNTS+=("-v" "$final_mount")
    done
fi

# Shared read-only JVM dependency cache (#330). Replaces the two-file
# EXTRA_MOUNTS + .sandbox-env stopgap previously hand-applied per project:
# a host-maintained Gradle module cache, bind-mounted :ro into every worker
# and exported as GRADLE_RO_DEP_CACHE so `./gradlew` reuses it instead of
# re-downloading the same jars in every container.
#
# Layout: $SANDBOX_DEP_CACHE/gradle/modules-2/... . Seed or refresh with:
#   rsync -a --exclude='*.lock' --exclude='gc.properties' \
#       ~/.gradle/caches/modules-2/ "$SANDBOX_DEP_CACHE/gradle/modules-2/"
#
# MUST NOT default to $HOME/.gradle: the coordinator runs unsandboxed on
# the host (llm-start.sh -> scripts/coordinator-claude.sh, no docker) and
# writes ~/.gradle live during its own tool use, which would make it a
# concurrent writer to a cache workers are reading. Gradle does not lock
# the read-only dependency cache, so a writer during a read is undefined
# behavior — hence :ro below, always, with no rw escape hatch.
#
# Unset/empty (default): no mount, no GRADLE_RO_DEP_CACHE — byte-identical
# docker run args to before this knob existed. A configured path that
# doesn't exist or has no gradle/modules-2 warns and is skipped rather than
# aborting the launch, so a stale host config can't make every worker
# unlaunchable.
DEP_CACHE_OPTS=()
if [ -n "${SANDBOX_DEP_CACHE:-}" ]; then
    _dep_cache_gradle="$SANDBOX_DEP_CACHE/gradle"
    if [ -d "$_dep_cache_gradle/modules-2" ]; then
        MOUNTS+=(-v "$_dep_cache_gradle:$_dep_cache_gradle:ro")
        DEP_CACHE_OPTS+=(-e "GRADLE_RO_DEP_CACHE=$_dep_cache_gradle")
    else
        echo "WARNING: SANDBOX_DEP_CACHE='$SANDBOX_DEP_CACHE' has no" \
             "$_dep_cache_gradle/modules-2 — skipping dependency cache" \
             "mount (worker gets no GRADLE_RO_DEP_CACHE)." >&2
    fi
    unset _dep_cache_gradle
fi

# Gradle wrapper distributions (#796). The module cache above does not hold
# the Gradle distribution itself (~130 MB zip fetched by ./gradlew from
# services.gradle.org), so every fresh container re-downloaded it, and an
# outage there (504 for over an hour on 2026-11-08) left workers unable to
# compile. A host-seeded copy of ~/.gradle/wrapper/dists lives at
# $SANDBOX_DEP_CACHE/gradle-dists, mounted :ro and exported as
# GRADLE_DISTS_SEED; entrypoint.sh copies it into the container's writable
# ~/.gradle/wrapper/dists at start (the wrapper needs a writable .lck file,
# so it cannot read the :ro mount in place). Optional: no gradle-dists dir
# means no mount and no env var, silently. Seed with:
#   rsync -a --exclude='*.lck' ~/.gradle/wrapper/dists/ "$SANDBOX_DEP_CACHE/gradle-dists/"
if [ -n "${SANDBOX_DEP_CACHE:-}" ] && [ -d "$SANDBOX_DEP_CACHE/gradle-dists" ]; then
    _dep_cache_dists="$SANDBOX_DEP_CACHE/gradle-dists"
    MOUNTS+=(-v "$_dep_cache_dists:$_dep_cache_dists:ro")
    DEP_CACHE_OPTS+=(-e "GRADLE_DISTS_SEED=$_dep_cache_dists")
    unset _dep_cache_dists
fi

# Shared uv package cache (#434), same SANDBOX_DEP_CACHE knob as the Gradle
# cache above but a DIFFERENT mount shape: uv has no read-only shared-cache
# mode. Verified directly — pointing UV_CACHE_DIR at a :ro mount makes even
# a pure cache-hit `uv pip install` fail outright ("Failed to initialize
# cache ... Permission denied"), because uv writes bookkeeping/lock files
# into the cache dir on every invocation, not only on a miss. So this mounts
# :rw, not :ro.
#
# That's safe here in a way it is NOT for Gradle's modules-2: uv's cache is
# content-addressed and uv takes its own advisory locks around cache writes,
# so concurrent writers sharing one cache dir don't corrupt it — this is the
# same design that already lets many unrelated projects on one host share a
# single ~/.cache/uv. Verified directly: 5 concurrent `uv pip install` runs
# (distinct packages) against one shared, initially-empty cache dir all
# completed cleanly in well under a second, with no corruption, no errors,
# and no serialization on the cache's own lock file.
#
# Layout: $SANDBOX_DEP_CACHE/uv. Unlike Gradle's modules-2, no pre-seed is
# required — uv creates its own subdirectory structure on first write, so a
# missing/empty dir just means the first worker to want a given package pays
# the PyPI fetch and every later worker/container gets a hit. To warm it
# ahead of time anyway, point UV_CACHE_DIR at it for a one-off install:
#   UV_CACHE_DIR="$SANDBOX_DEP_CACHE/uv" uv pip install --python <venv> -e ".[dev]"
#
# Still never $HOME/.cache/uv, same posture as the Gradle cache even though
# concurrent writers are verified safe here: keeps the swarm's shared cache
# a dedicated path, not entangled with the coordinator's own host-side uv
# state (different uv version, different projects).
#
# Unset/empty (default): no mount, no UV_CACHE_DIR — byte-identical docker
# run args to before this knob existed. A configured base dir that can't be
# created/written warns to stderr and is skipped rather than blocking
# worker launch.
if [ -n "${SANDBOX_DEP_CACHE:-}" ]; then
    _dep_cache_uv="$SANDBOX_DEP_CACHE/uv"
    mkdir -p "$_dep_cache_uv" 2>/dev/null || true
    if [ -d "$_dep_cache_uv" ] && [ -w "$_dep_cache_uv" ]; then
        MOUNTS+=(-v "$_dep_cache_uv:$_dep_cache_uv:rw")
        DEP_CACHE_OPTS+=(-e "UV_CACHE_DIR=$_dep_cache_uv")
    else
        echo "WARNING: SANDBOX_DEP_CACHE='$SANDBOX_DEP_CACHE' — could not" \
             "create/write $_dep_cache_uv — skipping uv cache mount (worker" \
             "gets no UV_CACHE_DIR)." >&2
    fi
    unset _dep_cache_uv
fi

# Local caching Maven/Gradle repository proxy (#331). Complements
# SANDBOX_DEP_CACHE above: that knob only serves what a host-maintained seed
# already has. It cannot help a fresh cache MISS shared by every worker at
# once (e.g. a dependency version bump landing in a project the same day N
# workers pick it up) — exactly the failure mode behind #329, where an
# unrelated 429 from repo.maven.apache.org stalled a worker for 2+ hours.
# SANDBOX_DEP_PROXY_URL points every worker's Gradle at a host-run caching
# reverse proxy (scripts/dep-proxy.sh) instead: concurrent misses for the
# same not-yet-cached artifact collapse into ~1 upstream fetch (nginx
# proxy_cache_lock), and a stopped/unreachable proxy degrades to normal
# direct-upstream resolution (the init script below probes it first and
# skips all rewiring if it doesn't answer) rather than breaking the build.
#
# Delivery mechanism: mount the Gradle init script into
# GRADLE_USER_HOME/init.d/ (Gradle auto-applies every script there to every
# build) rather than GRADLE_OPTS — GRADLE_OPTS only carries JVM options
# (heap size, system properties), it has no channel for loading an init
# script's body, whereas init.d/ is Gradle's own documented mechanism for
# exactly this, with no per-invocation flag needed (workers invoke
# `./gradlew` directly, so a flag couldn't be injected at the call site
# anyway). The script itself reads the URL back out of this same env var.
#
# Unset/empty (default): no mount, no env var — byte-identical docker run
# args to before this knob existed.
DEP_PROXY_OPTS=()
if [ -n "${SANDBOX_DEP_PROXY_URL:-}" ]; then
    MOUNTS+=(-v "$SCRIPT_DIR/scripts/gradle-init/dep-proxy.init.gradle.kts:/home/sandbox/.gradle/init.d/dep-proxy.init.gradle.kts:ro")
    DEP_PROXY_OPTS=(-e "SANDBOX_DEP_PROXY_URL=$SANDBOX_DEP_PROXY_URL")
fi

# Shared Gradle build cache (#577). SANDBOX_DEP_CACHE shares downloaded
# dependencies; this shares compiled task outputs (compileKotlin etc.), so a
# new worktree's container doesn't recompile unchanged sources from scratch.
# SANDBOX_BUILD_CACHE=<dir> is bind-mounted read-write at the same path and
# an init.d script points Gradle's local build cache at it. Gradle writes
# entries via temp-file + rename, so concurrent containers are safe. The
# container runs as the host UID (--user above), so <dir> must be writable
# by that user; otherwise we warn and skip. Unset (default): no mount, no
# env var, no init script.
BUILD_CACHE_OPTS=()
if [ -n "${SANDBOX_BUILD_CACHE:-}" ]; then
    if mkdir -p "$SANDBOX_BUILD_CACHE" 2>/dev/null && [ -w "$SANDBOX_BUILD_CACHE" ]; then
        MOUNTS+=(-v "$SANDBOX_BUILD_CACHE:$SANDBOX_BUILD_CACHE")
        MOUNTS+=(-v "$SCRIPT_DIR/scripts/gradle-init/build-cache.init.gradle.kts:/home/sandbox/.gradle/init.d/build-cache.init.gradle.kts:ro")
        BUILD_CACHE_OPTS=(-e "SANDBOX_BUILD_CACHE=$SANDBOX_BUILD_CACHE")
    else
        echo "WARNING: SANDBOX_BUILD_CACHE='$SANDBOX_BUILD_CACHE' is not a" \
             "writable directory for uid $(id -u) — skipping shared build cache." >&2
    fi
fi

# Build-output tmpfs (2026-10-02). Gradle's build/ is pure churn: class
# files, test results, boot jars, all rebuilt on demand. Ten workers writing
# it at once saturated the host's single NVMe (96% util, 4 s write waits,
# io.pressure full ~75%), which slowed tests into timeouts and retries that
# made more writes. A tmpfs over $PROJECT_DIR/build keeps that churn in RAM
# without changing any path: Gradle, test reports and agents all still see
# ./build. Worker build dirs measured 100-240 MB.
#
# tmpfs pages are charged to this container's memory cgroup, so the size
# comes out of SANDBOX_MEM_LIMIT, not on top of it; 2g leaves 6g of the 8g
# default for JVMs. Only used pages count, so an idle 2g mount costs
# nothing. Contents vanish when the container exits; nothing on the host
# reads a worker's build/ afterwards. A pre-existing on-disk build/ is
# hidden while the container runs, not touched.
#
# The mountpoint is created as the host user first: otherwise dockerd makes
# it root-owned inside the bind-mounted worktree, and host-side cleanup
# (kill-worktree, a host ./gradlew) then fails on a root-owned build/.
# Single-module Gradle projects only (all current swarm repos); a
# subproject's build/ stays on disk. "0" disables.
SANDBOX_BUILD_TMPFS="${SANDBOX_BUILD_TMPFS:-2g}"
if [ "$SANDBOX_BUILD_TMPFS" != "0" ] \
   && { [ -f "$PROJECT_DIR/build.gradle.kts" ] || [ -f "$PROJECT_DIR/build.gradle" ]; }; then
    mkdir -p "$PROJECT_DIR/build"
    MOUNTS+=(--mount "type=tmpfs,destination=$PROJECT_DIR/build,tmpfs-size=$SANDBOX_BUILD_TMPFS,tmpfs-mode=1777")
fi

# Project-specific environment variables
ENV_FILE_OPT=()
if [ -f "$PROJECT_DIR/.sandbox-env" ]; then
    echo "Env file:  $PROJECT_DIR/.sandbox-env"
    ENV_FILE_OPT=(--env-file "$PROJECT_DIR/.sandbox-env")
fi
# corpusminder access (#1116): provision-worker.sh writes the CM_* values to a
# mode-600 file here so they never travel in a tmux/ps command line.
if [ -f "$PROJECT_DIR/.swarm/cminder-agent.env" ]; then
    ENV_FILE_OPT+=(--env-file "$PROJECT_DIR/.swarm/cminder-agent.env")
fi

# Pass-through env vars the worker agents read. `-e VAR` (no value) tells
# Docker to pull the value from this caller's environment if set, otherwise
# omit — so we never embed values in argv.
# The WORKER_CHECK*/SWARM_EVAL_LOG group feeds worker-listener.sh's
# acceptance-check + eval-log machinery (docs/ringer-adoptions.md #1/#3);
# provision-worker.sh forwards them from <project>/.swarm/.env onto our
# command line. `-e` here outranks any --env-file (.sandbox-env) value for
# the same key — host config wins when both are set.
WORKER_ENV_OPTS=()
for _v in WORKER_HEADLESS WORKER_CMD WORKER_MODEL WORKER_PROMPT_FILE WORKER_SELF_REVIEW \
          WORKER_SELF_REVIEW_MAX_ROUNDS \
          SELF_REVIEW_CMD SELF_REVIEW_MODEL OPENAI_API_KEY GEMINI_API_KEY AGY_USE_API_KEY \
          WORKER_CHECK WORKER_CHECK_CMD WORKER_CHECK_TIMEOUT WORKER_CHECK_RETRY SWARM_EVAL_LOG \
          WORKER_PR_READY_CHECK_CMD WORKER_PR_READY_CHECK_TIMEOUT PR_READY_LINTS \
          CM_KDEYOGA_URL CM_KDEYOGA_API_KEY CM_AGENT_URL CM_AGENT_API_KEY; do
    # When agy uses host Antigravity OAuth, keep GEMINI_API_KEY out of the
    # container so entrypoint.sh and agy use the OAuth subscription instead of
    # Gemini API pay-as-you-go credits (opt back in with AGY_USE_API_KEY=1).
    if [ "$_v" = "GEMINI_API_KEY" ] && [ "$AGY_HAS_OAUTH" = "1" ] \
       && { [ "$AGENT" = "agy" ] || { [ "$AGENT" = "listener" ] && [ "${WORKER_CMD:-claude}" = "agy" ]; }; }; then
        continue
    fi
    if [ -n "${!_v:-}" ]; then
        WORKER_ENV_OPTS+=(-e "$_v")
    fi
done
WORKER_ENV_OPTS+=(-e "SANDBOX_PROJECT_DIR=$PROJECT_DIR")

# Docker-outside-of-Docker: mount the host socket so Testcontainers and docker CLI work.
# --group-add gives the sandbox user permission to write to the socket.
# TESTCONTAINERS_HOST_OVERRIDE=localhost is needed with --network host so Testcontainers
# resolves mapped ports against localhost rather than the bridge IP.
# _JAVA_OPTIONS=-Dapi.version=1.45 pins the Docker Engine API version negotiated by
# Testcontainers' shaded docker-java (which otherwise defaults to 1.32 — rejected by
# Docker Engine 25+, minimum 1.40). Projects can override by setting their own
# systemProperty("api.version", ...) on the test JVM (project-level wins).
#
# A caller-set _JAVA_OPTIONS (as documented in docs/advanced-usage.md) is honored
# in place of the default pin. This is intentionally risky: some IDEs/CI export a
# host-global _JAVA_OPTIONS (e.g. -Xmx...) that would silently drop the api.version
# pin and break Testcontainers with a cryptic API-version error, so we warn loudly
# when the override is active.
DOCKER_SOCK_OPTS=()
if [ -S /var/run/docker.sock ]; then
    if [ -n "${_JAVA_OPTIONS:-}" ]; then
        echo "WARNING: caller-set _JAVA_OPTIONS='$_JAVA_OPTIONS' is overriding the" \
             "default -Dapi.version=1.45 Docker API pin. If this wasn't set" \
             "intentionally (e.g. inherited from an IDE/CI environment), Testcontainers" \
             "may fail with a cryptic 'client version too old' error." >&2
    fi
    DOCKER_SOCK_OPTS=(
        -v /var/run/docker.sock:/var/run/docker.sock
        --group-add "$(stat -c '%g' /var/run/docker.sock)"
        -e DOCKER_GID="$(stat -c '%g' /var/run/docker.sock)"
        -e TESTCONTAINERS_HOST_OVERRIDE=localhost
        -e _JAVA_OPTIONS="${_JAVA_OPTIONS:--Dapi.version=1.45}"
    )
fi

# GitHub CLI token — gh stores the token in the system keyring on Linux, not in
# ~/.config/gh/hosts.yml, so mounting the config dir isn't enough. Read it here
# from the host and pass it in as GH_TOKEN so the CLI works without re-authing.
#
# SECURITY: We export GH_TOKEN into our own env and pass `-e GH_TOKEN` (no value)
# to docker. Docker then reads the value from our env at run time, so the token
# never appears in the container's argv (which would be visible via `ps -ef`,
# /proc/<pid>/cmdline, audit logs, and shell history).
#
# SCOPING (#418): the host's `gh` login is the operator's own credential —
# on this host a classic OAuth grant with `repo` + `workflow`, reaching every
# repository the operator can. A worker only needs write on the one repo it
# was provisioned for. To hand workers a narrower credential (a fine-grained
# PAT limited to the swarm's repos), put `GH_TOKEN=github_pat_…` in
# <project>/.sandbox-env: it is per-project, gitignored, symlinked into every
# worktree by provision-worker.sh, and Docker reads it as a FILE
# (`--env-file`), so the token never appears in any argv. When that line is
# present the host token is NOT injected — otherwise the `-e GH_TOKEN` below
# would outrank the env-file value for the same key and silently hand the
# worker the broad credential anyway. Host-side scripts (the coordinator,
# coordinator-watch.sh, kill-finished-workers.sh) keep using the operator's
# login; it is only the agents running arbitrary code whose reach shrinks.
GH_TOKEN_OPTS=()
GH_TOKEN_SOURCE="none"
if [ -f "$PROJECT_DIR/.sandbox-env" ] \
   && grep -qE '^[[:space:]]*GH_TOKEN=' "$PROJECT_DIR/.sandbox-env" 2>/dev/null; then
    GH_TOKEN_SOURCE=".sandbox-env"
elif command -v gh &>/dev/null; then
    # `|| true`: gh installed but not logged in exits 1, and under `set -e` an
    # assignment from a failing command substitution takes the whole script
    # down — silently, before `docker run`. No token is a valid state (the
    # container just gets no GH_TOKEN), not a fatal one.
    _gh_token=$(gh auth token 2>/dev/null || true)
    if [ -n "$_gh_token" ]; then
        export GH_TOKEN="$_gh_token"
        GH_TOKEN_OPTS=(-e GH_TOKEN)
        GH_TOKEN_SOURCE="host gh login"
    fi
    unset _gh_token
fi

# SSH Agent Forwarding (#638: only with SANDBOX_SSH=1, see the mounts block)
SSH_OPTS=()
if [ "$SANDBOX_SSH" = "1" ]; then
    if [ -n "${SSH_AUTH_SOCK:-}" ]; then
        SSH_OPTS=(-v "$SSH_AUTH_SOCK:/tmp/ssh-agent.sock" -e SSH_AUTH_SOCK=/tmp/ssh-agent.sock)
    fi
else
    # No ssh in the worker, so existing SSH remotes (git@github.com:...) must
    # go over HTTPS, authenticated by GH_TOKEN through the gh credential
    # helper the mounted ~/.gitconfig already configures for github.com. The
    # host's .git/config is untouched; only this container sees the rewrite.
    # insteadOf is multi-valued, so the two forms are two entries on one key.
    SANDBOX_GIT_CFG_KEYS+=("url.https://github.com/.insteadOf" "url.https://github.com/.insteadOf")
    SANDBOX_GIT_CFG_VALS+=("git@github.com:" "ssh://git@github.com/")
    # The host gitconfig signs commits with the SSH key (gpg.format=ssh),
    # which is not available here; without this every worker commit fails.
    # Consequence: worker commits are unsigned unless SANDBOX_SSH=1.
    SANDBOX_GIT_CFG_KEYS+=("commit.gpgsign" "tag.gpgsign")
    SANDBOX_GIT_CFG_VALS+=("false" "false")
    # Don't rely on the host gitconfig having a credential helper: add the gh
    # helper here too (multi-valued, so a duplicate of the host's is harmless).
    SANDBOX_GIT_CFG_KEYS+=("credential.https://github.com.helper")
    SANDBOX_GIT_CFG_VALS+=("!gh auth git-credential")
    # SSH_AUTH_SOCK is not forwarded (docker does not inherit host env), so
    # it is unset in the container.
fi

# Emit queued git config (gc.auto, insteadOf, gpgsign). GIT_CONFIG_COUNT=N
# here would CLOBBER a caller's own GIT_CONFIG_COUNT/KEY_n/VALUE_n (git reads
# indices 0..count-1), so forward the caller's entries by reference
# (`-e NAME`, no value) and append ours after them.
GIT_CONFIG_OPTS=()
if [ "${#SANDBOX_GIT_CFG_KEYS[@]}" -gt 0 ]; then
    _caller_git_config_count="${GIT_CONFIG_COUNT:-0}"
    for ((_gcc_i = 0; _gcc_i < _caller_git_config_count; _gcc_i++)); do
        GIT_CONFIG_OPTS+=(-e "GIT_CONFIG_KEY_$_gcc_i" -e "GIT_CONFIG_VALUE_$_gcc_i")
    done
    GIT_CONFIG_OPTS+=(-e "GIT_CONFIG_COUNT=$((_caller_git_config_count + ${#SANDBOX_GIT_CFG_KEYS[@]}))")
    for ((_gcc_j = 0; _gcc_j < ${#SANDBOX_GIT_CFG_KEYS[@]}; _gcc_j++)); do
        GIT_CONFIG_OPTS+=(
            -e "GIT_CONFIG_KEY_$((_caller_git_config_count + _gcc_j))=${SANDBOX_GIT_CFG_KEYS[_gcc_j]}"
            -e "GIT_CONFIG_VALUE_$((_caller_git_config_count + _gcc_j))=${SANDBOX_GIT_CFG_VALS[_gcc_j]}"
        )
    done
    unset _caller_git_config_count _gcc_i _gcc_j
fi

# TTY handling
INTERACTIVE_FLAGS=()
if [ -t 0 ]; then
    INTERACTIVE_FLAGS=("-it")
fi

# Optional deterministic container name. Set by provision-worker.sh so that
# external tooling (e.g. the tmux Ctrl-Z binding for iss-* windows) can
# `docker exec` into a known name. Unset for ad-hoc invocations.
NAME_OPT=()
if [ -n "${WORKER_CONTAINER_NAME:-}" ]; then
    NAME_OPT=(--name "$WORKER_CONTAINER_NAME")
fi

# Memory governor. Added after the 2026-08-01 incident where a fand-etl
# worker's full-suite pytest grew past 31 GB RSS, exhausted host RAM, and
# stalled the desktop on NVMe writeback (seanoc5/fand-etl#684). A cap makes
# a runaway process OOM-kill inside its own container (exit 137 in the
# worker log) instead of taking the host down. --memory-swap is set equal
# to --memory on purpose: without it the cgroup overflows into swap and
# recreates exactly the host-wide IO stall the cap exists to prevent.
#
# The 8g default is sized for the smallest host we expect to support
# (16 GB RAM: half for one worker, half for the OS and everything else).
# It doubles as an early tripwire: a suite that needs more than 8 GB is
# usually load-everything-into-memory code smell worth a look before it
# grows into a 31 GB one. Beefy hosts raise it at provision time
# (e.g. SANDBOX_MEM_LIMIT=24g on a 128 GB box); "0" disables the cap
# entirely (ad-hoc debugging only).
MEM_OPTS=()
SANDBOX_MEM_LIMIT="${SANDBOX_MEM_LIMIT:-8g}"
if [ "$SANDBOX_MEM_LIMIT" != "0" ]; then
    MEM_OPTS=(--memory "$SANDBOX_MEM_LIMIT" --memory-swap "$SANDBOX_MEM_LIMIT")
fi

# CPU governor (2026-09-29). The memory cap above was the only limit, and it
# cuts on the wrong axis: a worker's JVMs see all host cores, Gradle forks
# `availableProcessors()/2` test JVMs (4 on a 32-thread box), and ten
# workers doing that together put the host at load 95 while IO sat idle.
# `--cpus` is a CFS quota, so Java 17+ derives availableProcessors() from it
# and every repo's fork/worker arithmetic shrinks on its own. Default 6 is
# clamped to the host's core count (docker refuses a quota above it); "0"
# disables the cap (byte-identical docker run args to before the knob).
CPU_OPTS=()
SANDBOX_CPUS="${SANDBOX_CPUS:-6}"
if [ "$SANDBOX_CPUS" != "0" ]; then
    _host_cpus="$(nproc 2>/dev/null || echo 1)"
    if [ "${SANDBOX_CPUS%%.*}" -gt "$_host_cpus" ] 2>/dev/null; then
        SANDBOX_CPUS="$_host_cpus"
    fi
    CPU_OPTS=(--cpus "$SANDBOX_CPUS")
    unset _host_cpus
fi

# Gradle worker limits (2026-09-29). Every swarm repo ships gradle.properties
# sized for an idle developer box: no org.gradle.workers.max (defaults to
# the core count), a 2 GB Gradle daemon, a Kotlin daemon that inherits the
# same 2 GB, and a 15-minute daemon idle timeout. Inside an 8 GB cgroup
# with test forks on top that is an OOM-kill waiting for its timing. The
# limits ride in as environment because the image has no ~/.gradle to
# mount a properties file into (a file mount would make docker create the
# directory root-owned and the build could not write its caches):
#   GRADLE_OPTS   -D system properties on the client JVM: org.gradle.*
#                 ones are Gradle properties (workers.max, daemon idle
#                 timeout) and org.gradle.project.<key> ones become project
#                 properties, which is how the Kotlin plugin reads
#                 kotlin.daemon.jvmargs. Appended to any GRADLE_OPTS the
#                 caller already exports. Verified 2026-09-29 against
#                 corpusminder with an init script (ORG_GRADLE_PROJECT_*
#                 env did NOT reach findProperty for a dotted key; -D did).
# SANDBOX_GRADLE_LIMITS=0 disables all of it; the other two knobs tune it.
# The repos' own values are untouched, so nothing changes for a developer
# running ./gradlew on the host.
GRADLE_LIMIT_OPTS=()
SANDBOX_GRADLE_LIMITS="${SANDBOX_GRADLE_LIMITS:-1}"
if [ "$SANDBOX_GRADLE_LIMITS" = "1" ]; then
    SANDBOX_GRADLE_WORKERS_MAX="${SANDBOX_GRADLE_WORKERS_MAX:-4}"
    SANDBOX_KOTLIN_DAEMON_XMX="${SANDBOX_KOTLIN_DAEMON_XMX:-1536m}"
    GRADLE_LIMIT_OPTS=(
        -e "GRADLE_OPTS=${GRADLE_OPTS:+$GRADLE_OPTS }-Dorg.gradle.workers.max=$SANDBOX_GRADLE_WORKERS_MAX -Dorg.gradle.daemon.idletimeout=180000 -Dorg.gradle.project.kotlin.daemon.jvmargs=-Xmx$SANDBOX_KOTLIN_DAEMON_XMX"
    )
fi

# Get the directory of this script so we can find worker-listener.sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"

# Background Bash tasks in claude have no timeout: a leaked poll loop (e.g.
# `until gh run list ... | grep -q <sha>; do sleep 5; done` watching a sha the
# worker later force-pushes away) runs until a human notices. Workers are
# foreground-only (prompts/worker.md § "Run long commands in the foreground");
# this env var makes the harness enforce that for claude workers — it removes
# run_in_background AND the silent promote-to-background when a foreground
# command hits its timeout. gemini/codex have no equivalent switch; for them
# the prompt rule remains the only guard. (#301)
#
# (#298) SANDBOX_ALLOW_BACKGROUND_TASKS=1 in <project>/.swarm/.env turns
# the restriction OFF (default 0 = deny; #715 ended the #607 trial).
SANDBOX_ALLOW_BACKGROUND_TASKS="${SANDBOX_ALLOW_BACKGROUND_TASKS:-0}"
FOREGROUND_ONLY_ENV_OPTS=()
if [ "$SANDBOX_ALLOW_BACKGROUND_TASKS" != "1" ]; then
    FOREGROUND_ONLY_ENV_OPTS=(-e "CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1")
fi

# --- Agent authorship identity (#403) ---
# Every commit made inside this container is written by an agent, but the
# container mounts the host's ~/.gitconfig read-only, so without this block
# `git log` credits the human whose credentials the swarm borrows. Months
# later there is then no way to answer "did I write this, or did a worker?"
#
# The markers that exist can't answer it either: the `[agent]` PR-title
# prefix is prompt-enforced (a worker that forgets it produces an
# indistinguishable PR) and lives in one project's .swarm-policy.md, so it
# never travelled to the sibling repos. This does, because it rides the
# `docker run` line rather than a prompt — it applies whether or not the
# agent cooperates, in every project, for every agent CLI.
#
# GIT_AUTHOR_* overrides the mounted gitconfig for the AUTHOR field only.
# The committer is deliberately left as the host identity: the human's
# credentials really did push it, so `git log --format='%an|%cn'` reads as
# "agent wrote it, human shipped it" — which is what happened. It also
# keeps commit signing intact (the signature covers the committer, whose
# key is the one mounted at ~/.ssh, which exists only with SANDBOX_SSH=1).
#
# Name/email are generic on purpose — they mark the swarm, not one vendor's
# model, so the label stays true when the CLI behind a worker changes.
#
# Knobs: SWARM_GIT_AUTHOR_NAME / SWARM_GIT_AUTHOR_EMAIL override the
# defaults; SWARM_GIT_IDENTITY=0 disables the block entirely, restoring the
# pre-#403 behaviour of committing as the mounted ~/.gitconfig identity.
GIT_IDENTITY_OPTS=()
SANDBOX_GIT_AUTHOR_NAME="${SWARM_GIT_AUTHOR_NAME:-swarm}"
SANDBOX_GIT_AUTHOR_EMAIL="${SWARM_GIT_AUTHOR_EMAIL:-swarm@oconeco.dev}"
if [ "${SWARM_GIT_IDENTITY:-1}" != "0" ]; then
    GIT_IDENTITY_OPTS=(
        -e "GIT_AUTHOR_NAME=$SANDBOX_GIT_AUTHOR_NAME"
        -e "GIT_AUTHOR_EMAIL=$SANDBOX_GIT_AUTHOR_EMAIL"
    )
fi

# Worker agent selection. WORKER_CMD chooses the LLM CLI the listener will
# dispatch to (default claude). The listener picks up the choice from its
# first arg here; WORKER_MODEL is read by the listener directly from the
# container's env (already passed-through above via WORKER_ENV_OPTS).
WORKER_AGENT="${WORKER_CMD:-claude}"
if [ "$AGENT" = "listener" ] && [ "$WORKER_AGENT" = "agy" ] \
   && [ "$AGY_HAS_OAUTH" != "1" ] \
   && [ -z "${GEMINI_API_KEY:-}" ] \
   && ! { [ -f "$PROJECT_DIR/.sandbox-env" ] && rg -q '^GEMINI_API_KEY=.+$' "$PROJECT_DIR/.sandbox-env"; }; then
    echo "ERROR: agy workers require host Antigravity OAuth (~/.gemini/antigravity-cli/antigravity-oauth-token) or GEMINI_API_KEY in the environment/.sandbox-env" >&2
    exit 1
fi

# Construct command as an array
CMD_ARRAY=()
if [[ $# -eq 0 ]]; then
    case "$AGENT" in
        claude)   CMD_ARRAY=("claude" "--dangerously-skip-permissions") ;;
        gemini)   CMD_ARRAY=("gemini" "--yolo") ;;
        codex)    CMD_ARRAY=("codex" "--dangerously-bypass-approvals-and-sandbox" "--no-alt-screen") ;;
        agy)      CMD_ARRAY=("agy" "--dangerously-skip-permissions") ;;
        listener) CMD_ARRAY=("$SCRIPT_DIR/scripts/worker-listener.sh" "$WORKER_AGENT") ;;
        *)        CMD_ARRAY=("bash" "-i") ;;
    esac
else
    case "$AGENT" in
        claude)   CMD_ARRAY=("claude" "$@" "--dangerously-skip-permissions") ;;
        gemini)   CMD_ARRAY=("gemini" "$@" "--yolo") ;;
        codex)    CMD_ARRAY=("codex" "$@" "--dangerously-bypass-approvals-and-sandbox" "--no-alt-screen") ;;
        agy)      CMD_ARRAY=("agy" "$@" "--dangerously-skip-permissions") ;;
        listener) CMD_ARRAY=("$SCRIPT_DIR/scripts/worker-listener.sh" "$@" "--dangerously-skip-permissions") ;;
        *)        CMD_ARRAY=("bash" "-c" "$*") ;;
    esac
fi

# Container clock = host clock (#1178). On UTC, a worker that finished at 12:25
# local showed "done 5:25 PM" and read as stalled. Order: SANDBOX_TZ, the
# caller's TZ, the host zone (/etc/timezone, then the /etc/localtime symlink).
# SANDBOX_TZ=UTC keeps the old behaviour. The image ships tzdata.
SANDBOX_TZ="${SANDBOX_TZ:-${TZ:-}}"
if [ -z "$SANDBOX_TZ" ] && [ -r /etc/timezone ]; then
    SANDBOX_TZ="$(head -n1 /etc/timezone 2>/dev/null)"
fi
if [ -z "$SANDBOX_TZ" ] && [ -L /etc/localtime ]; then
    SANDBOX_TZ="$(readlink /etc/localtime | sed -n 's#^.*/zoneinfo/##p')"
fi
TZ_OPTS=()
[ -n "$SANDBOX_TZ" ] && TZ_OPTS=(-e "TZ=$SANDBOX_TZ")

echo "--- LLM Sandbox Session ---"
echo "Project:  $PROJECT_DIR"
echo "Agent:    $AGENT"
echo "GH token: $GH_TOKEN_SOURCE"
if [ "${#GIT_IDENTITY_OPTS[@]}" -gt 0 ]; then
    echo "Commits:  author $SANDBOX_GIT_AUTHOR_NAME <$SANDBOX_GIT_AUTHOR_EMAIL> (committer = host identity)"
fi
echo "---------------------------"

exec docker run "${INTERACTIVE_FLAGS[@]}" --rm --init \
    "${NAME_OPT[@]}" \
    "${MEM_OPTS[@]}" \
    "${CPU_OPTS[@]}" \
    --network host \
    --user "$(id -u):$(id -g)" \
    --workdir "$PROJECT_DIR" \
    "${ENV_FILE_OPT[@]}" \
    "${GH_TOKEN_OPTS[@]}" \
    "${DOCKER_SOCK_OPTS[@]}" \
    "${SSH_OPTS[@]}" \
    "${WORKER_ENV_OPTS[@]}" \
    "${GIT_IDENTITY_OPTS[@]}" \
    "${DEP_CACHE_OPTS[@]}" \
    "${BUILD_CACHE_OPTS[@]}" \
    "${DEP_PROXY_OPTS[@]}" \
    "${GRADLE_LIMIT_OPTS[@]}" \
    "${SANDBOX_DOCS_ENV_OPTS[@]}" \
    "${GIT_WORKTREE_ENV_OPTS[@]}" \
    "${GIT_CONFIG_OPTS[@]}" \
    "${MOUNTS[@]}" \
    -e "TERM=$TERM" \
    -e "COLORTERM=${COLORTERM:-}" \
    -e "BROWSER=echo" \
    -e "DISABLE_AUTOUPDATER=1" \
    -e "LANG=C.utf8" \
    -e "LC_ALL=C.utf8" \
    "${TZ_OPTS[@]}" \
    "${FOREGROUND_ONLY_ENV_OPTS[@]}" \
    "$IMAGE" \
    "${CMD_ARRAY[@]}"
