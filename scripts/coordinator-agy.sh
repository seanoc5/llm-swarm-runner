#!/usr/bin/env bash
# Launch an Antigravity coordinator with the rendered swarm instructions.
set -euo pipefail

# #660: llm-start.sh no longer leaves .env.example/.env defaults in the tmux
# server env (they masked <project>/.swarm/.env), so reload them here, for the
# project this pane is in. Caller-set variables still win.
# shellcheck source=_load-env.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_load-env.sh" "$PWD"

# Issue #491: opt-in low-weight slice (matches coordinator-claude.sh). The
# guard var stops a second wrap after the re-exec; batch-run.sh falls back to
# a plain exec where systemd --user is unavailable.
if [ "${SWARM_BATCH_SLICE:-0}" = "1" ] && [ -z "${_SWARM_BATCH_WRAPPED:-}" ]; then
    export _SWARM_BATCH_WRAPPED=1
    exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/batch-run.sh" "${BASH_SOURCE[0]}" "$@"
fi

SYSTEM_PROMPT_FILE="${1:?missing coordinator prompt file}"
INITIAL_PROMPT_FILE="${2:?missing request file}"
# EXPERIMENTAL: project-scoped statusLine probe path (mirrors coordinator-claude.sh).
# scripts/statusline-with-context.sh dumps agy's statusLine JSON here so
# coordinator-watch.sh's AUTO_COMPACT can read context_window.{total_input_tokens,context_window_size}.
export STATUSLINE_PROBE="${STATUSLINE_PROBE:-${XDG_RUNTIME_DIR:-/tmp}/claude-statusline-$(basename "$PWD")-coordinator.json}"
ARGS=(--dangerously-skip-permissions)
[ -n "${COORD_MODEL:-}" ] && ARGS+=(--model "$COORD_MODEL")
if [ "${COORDINATOR_HEADLESS:-0}" = "1" ]; then
    ARGS+=(--print)
else
    ARGS+=(--prompt-interactive)
fi

PROMPT="$(cat "$SYSTEM_PROMPT_FILE")"$'\n\n---\n\n# User Request\n\n'"$(cat "$INITIAL_PROMPT_FILE")"
rm -f "$INITIAL_PROMPT_FILE"
exec agy "${ARGS[@]}" "$PROMPT"
