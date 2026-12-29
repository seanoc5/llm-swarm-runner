#!/usr/bin/env bash
# test-needs-you-check.sh — issue #1240 (and #1236): `needs-you.sh check` must not call an
# untouched list hand-written just because its verified stamps aged, or because open labels
# of mixed case sort differently in shell and jq. A really hand-edited file still exits 3.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NY="$ROOT/scripts/needs-you.sh"
BG="Loads the county boundary shapefile into the development database so the map pages have data; it is open because last night's load job skipped it."
T="$(mktemp -d -t needs-you-check-XXXXXX)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/sandbox" "$T/bin" "$T/home"
: > "$T/sandbox/.env.example"
export LLM_SWARM_DIR="$T/sandbox" HOME="$T/home"
unset NEEDS_YOU_BACKEND CMINDER_URL CMINDER_API_KEY
printf '#!/bin/sh\nexit 1\n' > "$T/bin/gh"; chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH"
P="$T/p"; mkdir -p "$P/.swarm"
git -C "$P" init -q
git -C "$P" remote add origin https://github.com/seanoc5/llm-swarm-runner.git
add() { "$NY" add --check-source operator --background "$BG" --project "$P" --title "Ask $RANDOM" --do 'Say `merge PR 9`' "$@"; }
rc() { set +e; "$NY" check --project "$P" >/dev/null 2>&1; local e=$?; set -e; echo "$e"; }

export NEEDS_YOU_STALE_HOURS=1000
add --claim "still true" >/dev/null
add >/dev/null
check "fresh list passes" 0 "$(rc)"
sleep 2
check "untouched list whose stamps aged passes" 0 "$(NEEDS_YOU_STALE_HOURS=0 rc)"
grep -q 'unverified since' <(NEEDS_YOU_STALE_HOURS=0 "$NY" render --project "$P") || red "stamps did not age in the test"

# Mixed labels (N-counter + lowercase-suffixed) with aged stamps. The host has only the C
# locale, so a stub sort mimics a locale-aware one unless LC_ALL=C is set (the #1240 A2 cause);
# the old script then fails both the diff (A1) and the label fallback (A2).
add --url https://github.com/seanoc5/fand-app/pull/5 >/dev/null
printf '#!/bin/sh\n[ "${LC_ALL:-}" = C ] && exec /usr/bin/sort "$@"\nexec /usr/bin/sort -f "$@"\n' > "$T/bin/sort"; chmod +x "$T/bin/sort"
labels="$("$NY" render --json --project "$P" | jq -r 'map(.label) | join(",")')"
printf '%s' "$labels" | grep -q 'fa5a' || red "no lowercase-suffixed label minted ($labels)"
sleep 1
"$NY" render --write --project "$P" >/dev/null
check "aged stamps plus mixed N and lowercase labels pass" 0 "$(NEEDS_YOU_STALE_HOURS=0 rc)"

"$NY" render --write --project "$P" >/dev/null
echo "- **N99** hand-written ask" >> "$P/.swarm/needs-you.md"
check "a really hand-edited file exits 3" 3 "$(rc)"
echo "all needs-you check tests passed"
