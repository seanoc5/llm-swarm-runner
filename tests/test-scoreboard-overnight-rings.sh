#!/usr/bin/env bash
#
# test-scoreboard-overnight-rings.sh — fixture test for
# `swarm-scoreboard.sh --overnight-rings` (issue #1164, epic #1051 P2/P3):
# doorbell rings per night (22:00-08:00 host-local), failures, daily total and
# the over-target flag. Synthetic events.log spans two nights; night 1 is over
# target. TZ pinned to UTC so local == log hours. No network.
set -euo pipefail

green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCOREBOARD="$SCRIPT_DIR/../scripts/swarm-scoreboard.sh"
[ -x "$SCOREBOARD" ] || red "not executable: $SCOREBOARD"
export TZ=UTC

TEST_DIR=$(mktemp -d -t scoreboard-rings-XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT
LOG="$TEST_DIR/events.log"

{
    # Night 2026-12-01 (12-01 22:00 .. 12-02 08:00): 21 rings = over target 20.
    echo "2026-12-01T21:59:59Z  coord.wake.doorbell target=x via=sendmessage"   # before the night: day total only
    for i in $(seq 1 11); do printf '2026-12-01T22:%02d:00Z  coord.wake.doorbell target=x via=sendmessage\n' "$i"; done
    for i in $(seq 1 10); do printf '2026-12-02T0%d:30:00Z  coord.wake.doorbell target=x via=sendmessage\n' "$((i % 8))"; done
    echo "2026-12-02T03:00:00Z  coord.wake.doorbell_failed target=x reason=timeout"
    echo "2026-12-02T03:01:00Z  coord.wake.fallback target=x"
    echo "2026-12-02T08:00:00Z  coord.wake.doorbell target=x via=sendmessage"   # 08:00 is outside the night
    echo "2026-12-02T12:00:00Z  coord.wake.skip reason=debounce"               # unrelated event
    # Night 2026-12-02 (12-02 22:00 .. 12-03 08:00): 3 rings, 1 failure.
    for h in 22 23; do echo "2026-12-02T${h}:00:00Z  coord.wake.doorbell target=x via=sendmessage"; done
    echo "2026-12-03T01:00:00Z  coord.wake.doorbell target=x via=sendmessage"
    echo "2026-12-03T02:00:00Z  coord.wake.doorbell_failed target=x reason=gone"
} > "$LOG"

JSON=$("$SCOREBOARD" --overnight-rings --json --since 2026-12-01 --until 2026-12-02 "$LOG")
printf '%s' "$JSON" | jq -e '
    .ring_target == 20 and (.swarms | length) == 1 and (.swarms[0].days | length) == 2
    and .swarms[0].days[0].day == "2026-12-01"
    and .swarms[0].days[0].overnight_rings == 21
    and .swarms[0].days[0].overnight_ring_failures == 2
    and .swarms[0].days[0].rings_total == 12
    and .swarms[0].days[0].over_target == true
    and .swarms[0].days[1].day == "2026-12-02"
    and .swarms[0].days[1].overnight_rings == 3
    and .swarms[0].days[1].overnight_ring_failures == 1
    and .swarms[0].days[1].rings_total == 13
    and .swarms[0].days[1].over_target == false' >/dev/null \
    || { printf '%s\n' "$JSON"; red "--overnight-rings --json counts wrong"; }
green "--json: night 1 = 21 rings (over target), 2 failures, 12 on the day; night 2 = 3 rings, 1 failure"

OUT=$(SCOREBOARD_RING_TARGET=2 "$SCOREBOARD" --overnight-rings --since 2026-12-01 --until 2026-12-02 "$LOG")
printf '%s\n' "$OUT" | grep -Eq '2026-12-02 +3 +1 +13 +OVER' || { printf '%s\n' "$OUT"; red "text row for night 2 should be OVER at target 2"; }
printf '%s\n' "$OUT" | grep -q 'SCOREBOARD_RING_TARGET' || red "text footer missing target note"
green "text output honours SCOREBOARD_RING_TARGET"

# Dir arg with no events.log: n/a, not a crash.
mkdir -p "$TEST_DIR/empty"
OUT=$("$SCOREBOARD" --overnight-rings --since 2026-12-01 --until 2026-12-01 "$TEST_DIR/empty")
printf '%s\n' "$OUT" | grep -q 'n/a' || { printf '%s\n' "$OUT"; red "missing events.log should print n/a"; }
green "no events.log prints n/a"
