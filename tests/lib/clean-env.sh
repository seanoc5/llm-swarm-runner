#!/usr/bin/env bash
# clean-env.sh — source near the top of any suite whose result depends on env
# loading (issue #1130). scripts/_load-env.sh lets a host/project file override any
# key listed in SWARM_ENV_DERIVED_KEYS (#1128). A suite run directly from a
# coordinator shell inherits that list, so the host .env could replace values the
# suite set for itself. scripts/run-all-tests.sh unsets it for the full run; this
# does the same for a single suite run by hand.
unset SWARM_ENV_DERIVED_KEYS
