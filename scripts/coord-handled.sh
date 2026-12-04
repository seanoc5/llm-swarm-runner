#!/usr/bin/env bash
# coord-handled.sh — record a doorbell the coordinator handled with nothing
# for the operator (issue #1046 D).
#
# Usage: coord-handled.sh [--project DIR] "<what you did, one line>"
#
# A wake that ended in a requeue, a held PR, a spawn refused on host load or an
# archived ok-outcome needs no chat reply: the operator has no decision to
# make, and 5-10 status replies in a row push the real asks off screen. Run this
# instead, archive the inbox items, and end the turn with NO text. The line
# goes to <project>/.swarm/events.log as `coord.handled` (the watcher window's
# log). Anything that needs the operator (a new or changed Needs-you item, a
# surprise, a status request, an operator-typed turn) still gets a reply.
# The Stop hook skips the reply lint on an empty reply.
# Exit 2 on bad usage or a dir with no .swarm/.
set -euo pipefail

proj="" text=""
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
        --project) proj="${2:?--project needs a directory}"; shift 2 ;;
        -*) echo "coord-handled.sh: unknown option $1" >&2; exit 2 ;;
        *) [ -z "$text" ] || { echo "coord-handled.sh: give the summary as one argument" >&2; exit 2; }
           text="$1"; shift ;;
    esac
done
[ -n "${text//[[:space:]]/}" ] || { echo "coord-handled.sh: empty summary" >&2; exit 2; }
proj="${proj:-${CLAUDE_PROJECT_DIR:-$PWD}}"
[ -d "$proj/.swarm" ] || { echo "coord-handled.sh: no .swarm/ in $proj" >&2; exit 2; }

text="$(printf '%s' "$text" | tr '\n' ' ')"
printf '%s  %-15s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "coord.handled" "$text" >> "$proj/.swarm/events.log"
echo "logged"
