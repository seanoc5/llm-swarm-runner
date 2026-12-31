#!/usr/bin/env bash
# _swarm-dir.sh — resolve LLM_SWARM_DIR for a script that lives in a runner
# checkout (issue #1201). Sourced; defines one function, prints nothing.
#
# Why: a coordinator launched from checkout A (e.g. llm-swarm-runner-agy) can
# still have LLM_SWARM_DIR=B (llm-swarm-runner) in a subshell's environment.
# `LLM_SWARM_DIR="${LLM_SWARM_DIR:-...}"` then kept B, so A's provision-worker.sh
# ran B's sandbox.sh. A script already runs from a specific checkout, so that
# checkout wins when it is a real one (has sandbox.sh beside scripts/).
#
# Escape hatch: LLM_SWARM_DIR_FORCE=1 keeps the inherited value (test fixtures,
# deliberate "run this script against another install").
#
# Usage: swarm_resolve_dir "$SCRIPT_DIR"   # sets and exports LLM_SWARM_DIR
swarm_resolve_dir() {
    local own
    own="$(cd "$1/.." && pwd)"
    if [ "${LLM_SWARM_DIR_FORCE:-0}" = "1" ] && [ -n "${LLM_SWARM_DIR:-}" ]; then
        :
    elif [ -f "$own/sandbox.sh" ]; then
        if [ -n "${LLM_SWARM_DIR:-}" ] && [ "$LLM_SWARM_DIR" != "$own" ]; then
            echo "WARN: ignoring inherited LLM_SWARM_DIR=$LLM_SWARM_DIR; using this script's checkout $own (issue #1201; LLM_SWARM_DIR_FORCE=1 keeps the inherited value)" >&2
        fi
        LLM_SWARM_DIR="$own"
    else
        LLM_SWARM_DIR="${LLM_SWARM_DIR:-$own}"
    fi
    export LLM_SWARM_DIR
}
