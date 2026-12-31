#!/usr/bin/env bash
#
# carve-budget.sh — how many issues the coordinator may still self-carve today (#1156).
#
# Counts `swarm-carved` issues (open or closed) created since 00:00 UTC today
# and compares to CARVE_MAX_PER_DAY (default 6; 0 = carving off).
#
# Output (one line): "carve-budget: used=U cap=C remaining=R"
# Exit: 0 remaining > 0, 3 cap reached (put "carve more?" under Needs you),
#       4 carving disabled (CARVE_MAX_PER_DAY=0; carve nothing, say nothing),
#       other = gh failure (do not carve on an unknown count).
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/_load-env.sh
. "$SELF_DIR/_load-env.sh" "$PWD"

CAP="${CARVE_MAX_PER_DAY:-6}"
case "$CAP" in ''|*[!0-9]*) echo "carve-budget: CARVE_MAX_PER_DAY must be a number, got '$CAP'" >&2; exit 2;; esac

[ "$CAP" -eq 0 ] && { echo "carve-budget: carving disabled (CARVE_MAX_PER_DAY=0)"; exit 4; }

TODAY="$(date -u +%Y-%m-%d)"
# GitHub sometimes refuses --search/--label ("API rate limit already exceeded")
# while a plain list works (#1343): fall back to an unfiltered list and filter
# label and createdAt locally. If that fails too, exit non-zero (unknown count).
if ! USED="$(gh issue list --state all --label swarm-carved --search "created:>=$TODAY" \
    --limit 200 --json number --jq length 2>/dev/null)"; then
    echo "carve-budget: search call failed; falling back to a plain list (#1343)" >&2
    USED="$(gh issue list --state all --limit 1000 --json number,labels,createdAt |
        jq --arg today "$TODAY" \
            '[.[] | select(any(.labels[]; (.name | ascii_downcase) == "swarm-carved") and .createdAt >= $today)] | length')"
fi

REMAIN=$((CAP - USED)); [ "$REMAIN" -lt 0 ] && REMAIN=0
echo "carve-budget: used=$USED cap=$CAP remaining=$REMAIN"
[ "$REMAIN" -gt 0 ] || exit 3
