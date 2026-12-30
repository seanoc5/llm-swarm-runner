#!/usr/bin/env bash
# tmux-isolate.sh — source from any test that starts a tmux server (issue #1088).
#
# Points tmux at a private socket directory so a failed or killed test can
# never leave socket files in the operator's real /tmp/tmux-$UID, where
# `sa` would list them next to live swarms. Idempotent: a test run under
# scripts/run-all-tests.sh inherits the runner's directory and leaves
# cleanup to it.
#
# Usage, in the test:
#   . "$(dirname "${BASH_SOURCE[0]}")/lib/tmux-isolate.sh"
#   ... and call `tmux_isolate_cleanup` from the test's own EXIT cleanup
#   (a later `trap ... EXIT` replaces the one installed here).

if [ -z "${TMUX_ISOLATE_DIR:-}" ]; then
    TMUX_ISOLATE_DIR="$(mktemp -d -t tmux-iso-XXXXXX)"
    TMUX_ISOLATE_OWNER=$$
    export TMUX_ISOLATE_DIR TMUX_ISOLATE_OWNER
fi
export TMUX_TMPDIR="$TMUX_ISOLATE_DIR"
# Ignore the operator's ~/.tmux.conf (issue #1296): a host that sets
# `base-index 1` / `pane-base-index 1` makes tests that target `:0.0` fail.
# tmux has no env var for this, and scripts under test call bare `tmux`, so
# put a shim first on PATH that adds `-f /dev/null` (a later -f from the
# caller still wins; -f is ignored once a server is already running).
if [ ! -x "$TMUX_ISOLATE_DIR/bin/tmux" ]; then
    _tmux_iso_real="$(PATH="${PATH//"$TMUX_ISOLATE_DIR/bin:"/}" command -v tmux || true)"
    if [ -n "$_tmux_iso_real" ]; then
        mkdir -p "$TMUX_ISOLATE_DIR/bin"
        printf '#!/bin/sh\nexec %s -f /dev/null "$@"\n' "'$_tmux_iso_real'" \
            >"$TMUX_ISOLATE_DIR/bin/tmux"
        chmod +x "$TMUX_ISOLATE_DIR/bin/tmux"
    fi
    unset _tmux_iso_real
fi
case ":$PATH:" in
    *":$TMUX_ISOLATE_DIR/bin:"*) ;;
    *) [ -x "$TMUX_ISOLATE_DIR/bin/tmux" ] && export PATH="$TMUX_ISOLATE_DIR/bin:$PATH" ;;
esac
# A test launched from inside a swarm pane inherits $TMUX, which makes bare
# `tmux` talk to the live server regardless of TMUX_TMPDIR.
unset TMUX

# Stop every server in the private dir, then remove it. Only the shell that
# created the dir removes it (a runner-owned dir is cleaned by the runner).
tmux_isolate_cleanup() {
    [ -n "${TMUX_ISOLATE_DIR:-}" ] || return 0
    [ "${TMUX_ISOLATE_OWNER:-}" = "$$" ] || return 0
    local sock
    for sock in "$TMUX_ISOLATE_DIR"/tmux-*/*; do
        [ -S "$sock" ] || continue
        command tmux -S "$sock" kill-server 2>/dev/null || true
    done
    rm -rf "$TMUX_ISOLATE_DIR"
}
trap tmux_isolate_cleanup EXIT
