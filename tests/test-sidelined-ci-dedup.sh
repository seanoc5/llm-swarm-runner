#!/usr/bin/env bash
# Issue #1187: sidelined_ci_failing_note writes one note per head sha and does
# not re-alert when CI state flaps fail -> pending -> fail on the same head.
set -euo pipefail
D="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
W="$D/../scripts/coordinator-watch.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/wt/.swarm"; : > "$T/wt/.swarm/sidelined"
eval "$(sed -n '/^declare -gA SIDELINED_CI_NOTED/,/^}/p' "$W")"
declare -gA PR_CI_CACHE=() PR_HOLD_CACHE=() PR_MERGE_CACHE=()
DRY_RUN=0 CI_FAILING_RING_DIR="$T/ring"; NOTES=0
coord_inbox_write() { NOTES=$((NOTES+1)); }
pr_body_fill() { :; }
log_event() { :; }
H=1e6c8f89aaaa
step() { PR_CI_CACHE[7]="$1"; PR_MERGE_CACHE[7]=$'MERGEABLE\t'"$2"$'\tmaster'; sidelined_ci_failing_note 1 7 false "$T/wt"; }
chk() { [ "$NOTES" = "$1" ] || { echo "FAIL $2: notes=$NOTES want $1" >&2; exit 1; }; echo "ok $2"; }
step pending $H; chk 0 "pending -> no note"
step fail $H;    chk 1 "first red -> one note"
step pending $H; step fail $H; chk 1 "flap on same head -> no repeat"
step pass $H; step fail $H; chk 2 "pass then red again -> new note"
step fail 2222222bbbbb; chk 3 "new head red -> new note"
