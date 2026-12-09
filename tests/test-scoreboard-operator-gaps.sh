#!/usr/bin/env bash
#
# test-scoreboard-operator-gaps.sh — fixture test for
# `swarm-scoreboard.sh --operator-gaps` (issue #1157, epic #1051 P3):
# automated assistant turns/lines between consecutive operator turns, read
# from a coordinator transcript. Doorbells, peer messages, hook feedback,
# tool results and compaction summaries must NOT end a gap. No network.
set -euo pipefail

green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCOREBOARD="$SCRIPT_DIR/../scripts/swarm-scoreboard.sh"
[ -x "$SCOREBOARD" ] || red "not executable: $SCOREBOARD"

TEST_DIR=$(mktemp -d -t scoreboard-gaps-XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT

# Transcript for a project dir /…/proj: root/<slug>/s.jsonl
PROJ="$TEST_DIR/proj"; mkdir -p "$PROJ"
SLUG=$(cd "$PROJ" && pwd -P | sed 's|[/.]|-|g')
ROOT="$TEST_DIR/root"; mkdir -p "$ROOT/$SLUG"

u() { jq -nc --arg ts "$1" --arg t "$2" --argjson extra "${3:-{\}}" '{type:"user",isSidechain:false,timestamp:$ts,message:{role:"user",content:$t}} + $extra'; }
a() { jq -nc --arg ts "$1" --arg t "$2" '{type:"assistant",isSidechain:false,timestamp:$ts,message:{role:"assistant",content:[{type:"text",text:$t}]}}'; }
tool_use() { jq -nc --arg ts "$1" '{type:"assistant",isSidechain:false,timestamp:$ts,message:{role:"assistant",content:[{type:"tool_use",name:"Bash",input:{}}]}}'; }
tool_res() { jq -nc --arg ts "$1" '{type:"user",isSidechain:false,timestamp:$ts,message:{role:"user",content:[{type:"tool_result",content:"x"}]}}'; }
lines() { seq 1 "$1" | sed 's/^/line /'; }

{
  # Day 2026-11-10: operator turn #1, then automated noise, then operator turn #2.
  u 2026-11-10T08:00:00Z "merge 1120"
  a 2026-11-10T08:00:05Z "$(lines 3)"                     # turn 1, 3 lines
  tool_use 2026-11-10T08:00:06Z                           # no text: not a turn
  tool_res 2026-11-10T08:00:07Z                           # tool result: not operator
  u 2026-11-10T08:30:00Z "# Skill — Adversarial Self-Review of a PR"   # self-review prompt: not operator
  u 2026-11-10T09:00:00Z "Inbox: 1 item(s) in .swarm/coord-inbox/ — read and act" '{"origin":{"kind":"human"}}'
  a 2026-11-10T09:00:03Z "Woke for: x"                    # turn 2, 1 line
  u 2026-11-10T10:00:00Z $'Another Claude session sent a message:\n<cross-session-message from="uds:/x">hi</cross-session-message>' '{"isMeta":true}'
  a 2026-11-10T10:00:04Z "$(lines 60)"                    # turn 3, 60 lines
  u 2026-11-10T11:00:00Z $'Stop hook feedback:\nReply lint failed' '{"isMeta":true}'
  a 2026-11-10T11:00:02Z "$(lines 2)"                     # turn 4, 2 lines
  u 2026-11-10T11:30:00Z "This session is being continued from a previous conversation" '{"isCompactSummary":true}'
  a 2026-11-10T11:30:02Z "ok"                             # turn 5, 1 line
  jq -nc '{type:"assistant",isSidechain:true,timestamp:"2026-11-10T11:40:00Z",message:{content:[{type:"text",text:"sub\nagent"}]}}'  # sidechain: ignored
  u 2026-11-10T12:00:00Z "yes to all"                     # real operator turn: closes gap 1 (5 turns, 67 lines)
  a 2026-11-10T12:00:03Z "$(lines 4)"                     # gap 2 opens: 1 turn, 4 lines
  u 2026-11-10T13:00:00Z "go"                             # closes gap 2; opens trailing gap (0 turns)
  # Day 2026-11-12 is deliberately absent (empty day).
  u 2026-11-13T07:00:00Z "morning"
  a 2026-11-13T07:00:01Z "$(lines 51)"                    # trailing gap: 1 turn, 51 lines (> screen)
  echo 'not json at all'                                  # tolerated
} > "$ROOT/$SLUG/s.jsonl"

JSON=$(SWARM_TRANSCRIPT_ROOT="$ROOT" "$SCOREBOARD" --operator-gaps --json --since 2026-11-10 --until 2026-11-13 "$PROJ")
D() { printf '%s' "$JSON" | jq -c --arg d "$1" '.swarms[0].days[] | select(.day == $d)'; }

printf '%s' "$JSON" | jq -e '.swarms[0].days | length == 4' >/dev/null || red "expected 4 day rows"

# 11-10: gaps = [5 turns/67 lines], [1/4], [0/0 opened by "go" at 13:00 -> same day]
D 2026-11-10 | jq -e '.gaps == 3 and .operator_gap_turns_max == 5 and .operator_gap_lines_max == 67
    and .operator_gaps_over_screen == 1 and .median_turns == 1 and .median_lines == 4' >/dev/null \
    || red "2026-11-10 wrong: $(D 2026-11-10)"
green "doorbell, peer, hook feedback, compaction, tool result and sidechain rows do not end a gap"

D 2026-11-11 | jq -e '.gaps == 0 and (has("operator_gap_turns_max") | not)' >/dev/null || red "2026-11-11 should be empty"
D 2026-11-12 | jq -e '.gaps == 0' >/dev/null || red "2026-11-12 should be empty"
green "empty days have no gaps"

D 2026-11-13 | jq -e '.gaps == 1 and .operator_gap_turns_max == 1 and .operator_gap_lines_max == 51 and .operator_gaps_over_screen == 1' >/dev/null \
    || red "2026-11-13 trailing gap wrong: $(D 2026-11-13)"
green "open trailing gap counts and 51 lines is over a screen"

# Table: empty day prints n/a; row names appear in the header.
OUT=$(SWARM_TRANSCRIPT_ROOT="$ROOT" "$SCOREBOARD" --operator-gaps --since 2026-11-10 --until 2026-11-13 "$PROJ")
for h in operator_gap_turns_max operator_gap_lines_max operator_gaps_over_screen; do
    grep -q "$h" <<<"$OUT" || red "header $h missing"
done
grep -E '2026-11-12' <<<"$OUT" | grep -q 'n/a' || red "empty day should print n/a"
green "table has the three row names and n/a for the empty day"

# Missing transcript dir: n/a, exit 0.
MISSING="$TEST_DIR/other"; mkdir -p "$MISSING"
OUT=$(SWARM_TRANSCRIPT_ROOT="$ROOT" "$SCOREBOARD" --operator-gaps --since 2026-11-10 --until 2026-11-11 "$MISSING") || red "missing transcript must not fail"
[ "$(grep -c 'n/a' <<<"$OUT")" -ge 2 ] || red "missing transcript should print n/a rows"
green "missing transcript prints n/a"

# File arg is read directly as a transcript.
SWARM_TRANSCRIPT_ROOT="$ROOT" "$SCOREBOARD" --operator-gaps --json --since 2026-11-10 --until 2026-11-10 "$ROOT/$SLUG/s.jsonl" \
    | jq -e '.swarms[0].days[0].operator_gap_lines_max == 67' >/dev/null || red "file arg failed"
green "file arg works"
