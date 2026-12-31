#!/usr/bin/env bash
#
# test-carve-budget.sh — scripts/carve-budget.sh daily carve cap (#1156).
# CI-safe: gh is PATH-stubbed; GH_COUNT is the number of carved issues "today".
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/carve-budget.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31m✗\033[0m %s\n' "$1"; [ $# -gt 1 ] && printf '      %s\n' "$2"; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/stub"
cat > "$TMP/stub/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALLS_FILE"
[ -n "${GH_FAIL:-}" ] && exit 1
echo "$GH_COUNT"
STUB
chmod +x "$TMP/stub/gh"

run() { # run <count> [env...]
    local count="$1"; shift
    OUT="$(env PATH="$TMP/stub:$PATH" CALLS_FILE="$TMP/calls" GH_COUNT="$count" "$@" bash "$SCRIPT" 2>&1)"; RC=$?
}

run 2 CARVE_MAX_PER_DAY=6
{ [ "$RC" = 0 ] && [[ "$OUT" == *"used=2 cap=6 remaining=4"* ]]; } && ok "under cap: exit 0, remaining=4" || bad "under cap" "rc=$RC out=$OUT"

run 6 CARVE_MAX_PER_DAY=6
[ "$RC" = 3 ] && [[ "$OUT" == *"remaining=0"* ]] && ok "at cap: exit 3, remaining=0" || bad "at cap" "rc=$RC out=$OUT"

run 9 CARVE_MAX_PER_DAY=6
[[ "$OUT" == *"remaining=0"* ]] && ok "over cap clamps remaining to 0" || bad "over cap" "$OUT"

run 5
[[ "$OUT" == *"cap=6 remaining=1"* ]] && ok "default cap is 6" || bad "default cap" "$OUT"

rm -f "$TMP/calls"; run 0 CARVE_MAX_PER_DAY=0
{ [ "$RC" = 4 ] && [ ! -e "$TMP/calls" ]; } && ok "cap 0: exit 4 (disabled), gh never queried" || bad "cap 0" "rc=$RC out=$OUT"

run 0 CARVE_MAX_PER_DAY=abc
[ "$RC" = 2 ] && ok "non-numeric cap rejected (exit 2)" || bad "bad cap" "rc=$RC out=$OUT"

run 0 CARVE_MAX_PER_DAY=6 GH_FAIL=1
[ "$RC" != 0 ] && [[ "$OUT" != *"remaining"* ]] && ok "gh failure does not report a budget" || bad "gh failure" "rc=$RC out=$OUT"

grep -q -- "--label swarm-carved" "$TMP/calls" && grep -q "created:>=$(date -u +%Y-%m-%d)" "$TMP/calls" \
    && ok "queries swarm-carved issues created today" || bad "query shape" "$(cat "$TMP/calls")"

# ── #1343: --search/--label refused → plain-list fallback ──
mkdir -p "$TMP/fb"
cat > "$TMP/fb/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in *--search*|*--label*) echo "API rate limit already exceeded" >&2; exit 1;; esac
[ -n "${GH_FAIL:-}" ] && exit 1
T="$(date -u +%Y-%m-%d)"
echo "[{\"number\":1,\"labels\":[{\"name\":\"swarm-carved\"}],\"createdAt\":\"${T}T01:00:00Z\"},
 {\"number\":2,\"labels\":[{\"name\":\"swarm-carved\"}],\"createdAt\":\"2020-01-01T00:00:00Z\"},
 {\"number\":3,\"labels\":[{\"name\":\"bug\"}],\"createdAt\":\"${T}T02:00:00Z\"},
 {\"number\":4,\"labels\":[{\"name\":\"swarm-carved\"}],\"createdAt\":\"${T}T03:00:00Z\"}]"
STUB
chmod +x "$TMP/fb/gh"
OUT="$(env PATH="$TMP/fb:$PATH" CARVE_MAX_PER_DAY=6 bash "$SCRIPT" 2>/dev/null)"; RC=$?
{ [ "$RC" = 0 ] && [[ "$OUT" == *"used=2 cap=6 remaining=4"* ]]; } && ok "search refused: fallback counts used=2" || bad "fallback count" "rc=$RC out=$OUT"
OUT="$(env PATH="$TMP/fb:$PATH" CARVE_MAX_PER_DAY=6 GH_FAIL=1 bash "$SCRIPT" 2>/dev/null)"; RC=$?
[ "$RC" != 0 ] && [[ "$OUT" != *remaining* ]] && ok "fallback also fails: non-zero, no budget" || bad "fallback failure" "rc=$RC out=$OUT"

echo "carve-budget: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
