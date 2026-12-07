#!/usr/bin/env bash
# Issue #1130: a suite run directly (not via run-all-tests.sh) from a shell that
# exports SWARM_ENV_DERIVED_KEYS must still see the value it set for itself, not
# the host .env's. Runs test-load-env-derived-override.sh with the leak exported.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail=0; ok() { echo "PASS: $1"; }; bad() { echo "FAIL: $1"; fail=1; }

# 1. the shared setup clears an inherited list
v="$(SWARM_ENV_DERIVED_KEYS=' NEEDS_YOU_BACKEND ' bash -c '. "$0/tests/lib/clean-env.sh"; echo "[${SWARM_ENV_DERIVED_KEYS-unset}]"' "$ROOT")"
[ "$v" = "[unset]" ] && ok "clean-env.sh unsets the inherited list" || bad "clean-env.sh left $v"

# 2. a suite that sets its own NEEDS_YOU_BACKEND passes with the leak exported
if SWARM_ENV_DERIVED_KEYS=' NEEDS_YOU_BACKEND ' bash "$ROOT/tests/test-load-env-derived-override.sh" >/dev/null 2>&1; then
    ok "suite run directly with the list exported still passes"
else
    bad "suite failed with SWARM_ENV_DERIVED_KEYS exported"
fi

# 3. every env-sensitive suite sources the shared setup
miss=""
for f in $(grep -lE "NEEDS_YOU_BACKEND|CMINDER_|_load-env" "$ROOT"/tests/test-*.sh); do
    grep -q 'lib/clean-env.sh' "$f" || miss+=" $(basename "$f")"
done
[ -z "$miss" ] && ok "all env-sensitive suites source clean-env.sh" || bad "missing clean-env.sh:$miss"
exit $fail
