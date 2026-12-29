#!/usr/bin/env bash
# test-entrypoint-gradle-home.sh — entrypoint.sh's ~/.gradle writability
# self-check (#1219): passes on a writable home, creates a missing one, and
# fails loudly with gradle-home-not-writable when it cannot be repaired.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTRY="$REPO_ROOT/entrypoint.sh"
T="$(mktemp -d)"; trap 'chmod -R u+w "$T"; rm -rf "$T"' EXIT
FAIL=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (got '$2', want '$3')"; FAIL=1; fi; }

# Stub sudo so the repair path cannot succeed (and never really escalates).
mkdir -p "$T/bin"; printf '#!/bin/sh\nexit 1\n' > "$T/bin/sudo"; chmod +x "$T/bin/sudo"
export PATH="$T/bin:$PATH"

mkdir -p "$T/h1/.gradle"
HOME="$T/h1" bash "$ENTRY" true; check "writable home passes" "$?" 0

mkdir -p "$T/h2"
HOME="$T/h2" bash "$ENTRY" true; check "missing .gradle is created" "$?" 0
[ -d "$T/h2/.gradle" ]; check "  .gradle exists" "$?" 0

if [ "$(id -u)" != 0 ]; then
    mkdir -p "$T/h3/.gradle"; chmod 555 "$T/h3/.gradle"
    out="$(HOME="$T/h3" bash "$ENTRY" true 2>&1)"; ec=$?
    check "unwritable home exits 1" "$ec" 1
    case "$out" in *gradle-home-not-writable*) r=0;; *) r=1;; esac
    check "  message names gradle-home-not-writable" "$r" 0
    HOME="$T/h3" SKIP_GRADLE_HOME_CHECK=1 bash "$ENTRY" true; check "SKIP_GRADLE_HOME_CHECK bypasses" "$?" 0
fi
exit $FAIL
