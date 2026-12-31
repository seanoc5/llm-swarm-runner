#!/usr/bin/env bash
# scrub-coord-env.sh — source near the top of a suite whose result must not
# depend on the caller's coordinator settings (issue #1282). A suite run by hand
# from a coordinator's shell inherits SWARM_*, COORD_* and COORDINATOR_* knobs
# (COORDINATOR_HEADLESS=1, COORDINATOR_CMD=codex, SWARM_REAP_GRACE_SECS, ...)
# that change what llm-start.sh and kill-worktree.sh do. Unset them all; each
# suite then sets what it needs itself. Complements clean-env.sh (#1130), which
# only unsets SWARM_ENV_DERIVED_KEYS.
_scrub_v=""
for _scrub_v in $(compgen -e | grep -E '^(SWARM_|COORD_|COORDINATOR_)' || true); do
    unset "$_scrub_v"
done
unset _scrub_v
