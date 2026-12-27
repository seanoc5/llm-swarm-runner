#!/usr/bin/env bash
# test-shape-sandbox-test-slot.sh — regression tests for issue #1217:
#   1. provision-worker.sh PASS_VARS forwards SANDBOX_DEP_PROXY_URL and TEST_SLOT_*.
#   2. sandbox.sh bind-mounts $TEST_SLOT_DIR and forwards TEST_SLOT_* when set
#      and writable, skips with a warning when unwritable, and adds nothing
#      when unset.
#   3. sandbox.sh mounts dep-proxy.init.gradle.kts and forwards
#      SANDBOX_DEP_PROXY_URL when set.
#
# CI-safe: docker and gh are PATH-stubbed, HOME is a temp dir.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$REPO_ROOT/sandbox.sh"
PROVISION="$REPO_ROOT/scripts/provision-worker.sh"
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31m✗\033[0m %s\n' "$1"; [ $# -gt 1 ] && printf '      %s\n' "$2"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
STUB="$TMP/stub"
mkdir -p "$STUB"
cat > "$STUB/docker" <<'STUB_EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "run" ]; then
    printf '%s\n' "$@" > "$ARGV_FILE"
fi
exit 0
STUB_EOF
printf '#!/usr/bin/env bash\nexit 1\n' > "$STUB/gh"
chmod +x "$STUB/docker" "$STUB/gh"

PROJECT="$TMP/project"
mkdir -p "$PROJECT"
git -C "$PROJECT" init -q 2>/dev/null
FAKE_HOME="$TMP/home"
mkdir -p "$FAKE_HOME"
printf '{}\n' > "$FAKE_HOME/.claude.json"
printf '[user]\n\tname = Host Human\n' > "$FAKE_HOME/.gitconfig"

run_sandbox() {
    ARGV_FILE="$TMP/argv.txt"
    STDERR_FILE="$TMP/stderr.txt"
    rm -f "$ARGV_FILE" "$STDERR_FILE"
    env -i PATH="$STUB:/usr/bin:/bin" HOME="$FAKE_HOME" TERM=dumb \
        ARGV_FILE="$ARGV_FILE" "$@" \
        bash "$SANDBOX" "$PROJECT" bash true >/dev/null 2>"$STDERR_FILE"
    cat "$ARGV_FILE" 2>/dev/null
}
argv_has() { grep -qxF -- "$2" <<<"$1"; }

echo ""
echo "=== sandbox dep-proxy + test-slot wiring (#1217) ==="
echo ""

PASS_BLOCK="$(sed -n '/^    PASS_VARS=(/,/^    )/p' "$PROVISION")"
for var in SANDBOX_DEP_PROXY_URL TEST_SLOT_DIR TEST_SLOT_COUNT TEST_SLOT_WAIT; do
    if grep -qw "$var" <<<"$PASS_BLOCK"; then
        ok "PASS_VARS includes $var"
    else
        bad "PASS_VARS includes $var" "$PASS_BLOCK"
    fi
done

ARGV="$(run_sandbox)"
if ! grep -q '^TEST_SLOT_' <<<"$ARGV"; then
    ok "TEST_SLOT_DIR unset: no TEST_SLOT_* env passed to docker"
else
    bad "TEST_SLOT_DIR unset: unexpected TEST_SLOT_* env" "$(grep '^TEST_SLOT_' <<<"$ARGV")"
fi

SLOT_DIR="$TMP/slots"
mkdir -p "$SLOT_DIR"
ARGV="$(run_sandbox TEST_SLOT_DIR="$SLOT_DIR" TEST_SLOT_COUNT=4 TEST_SLOT_WAIT=300)"
if argv_has "$ARGV" "$SLOT_DIR:$SLOT_DIR" \
   && argv_has "$ARGV" "TEST_SLOT_DIR=$SLOT_DIR" \
   && argv_has "$ARGV" "TEST_SLOT_COUNT=4" \
   && argv_has "$ARGV" "TEST_SLOT_WAIT=300"; then
    ok "TEST_SLOT_DIR set + writable: bind-mounts dir and passes TEST_SLOT_*"
else
    bad "TEST_SLOT_DIR set + writable: missing mount or env" "$(grep -E 'TEST_SLOT|slots' <<<"$ARGV")"
fi

BLOCKED_PATH="$TMP/not-a-dir"
printf 'x' > "$BLOCKED_PATH"
ARGV="$(run_sandbox TEST_SLOT_DIR="$BLOCKED_PATH/sub" TEST_SLOT_COUNT=4)"
STDERR_OUT="$(cat "$TMP/stderr.txt")"
if ! grep -q '^TEST_SLOT_' <<<"$ARGV" && grep -q 'WARNING: TEST_SLOT_DIR=' <<<"$STDERR_OUT"; then
    ok "TEST_SLOT_DIR unwritable: warns and skips mount/env"
else
    bad "TEST_SLOT_DIR unwritable: expected warning and no mount" "stderr=$STDERR_OUT"
fi

ARGV="$(run_sandbox SANDBOX_DEP_PROXY_URL="http://127.0.0.1:8091")"
if argv_has "$ARGV" "SANDBOX_DEP_PROXY_URL=http://127.0.0.1:8091" \
   && grep -q 'dep-proxy.init.gradle.kts:/home/sandbox/.gradle/init.d/dep-proxy.init.gradle.kts:ro' <<<"$ARGV"; then
    ok "SANDBOX_DEP_PROXY_URL set: mounts init script and passes env var"
else
    bad "SANDBOX_DEP_PROXY_URL set: missing mount or env" "$(grep -E 'DEP_PROXY|dep-proxy' <<<"$ARGV")"
fi

echo ""
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
