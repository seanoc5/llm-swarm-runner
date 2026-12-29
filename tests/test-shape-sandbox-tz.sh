#!/usr/bin/env bash
# test-shape-sandbox-tz.sh — worker containers get the host timezone (#1178).
#
# CI-safe: docker and gh are PATH-stubbed, HOME is a temp dir.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$REPO_ROOT/sandbox.sh"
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
mkdir -p "$FAKE_HOME/"
printf '{}\n' > "$FAKE_HOME/.claude.json"
printf '[user]\n\tname = Host Human\n' > "$FAKE_HOME/.gitconfig"

run_sandbox() {
    ARGV_FILE="$TMP/argv.txt"
    rm -f "$ARGV_FILE"
    env -i PATH="$STUB:/usr/bin:/bin" HOME="$FAKE_HOME" TERM=dumb \
        ARGV_FILE="$ARGV_FILE" "$@" \
        bash "$SANDBOX" "$PROJECT" bash true >/dev/null 2>&1
    cat "$ARGV_FILE" 2>/dev/null
}
# Here-strings, not `printf | grep -q`: grep -q exits on first match and a
argv_has() { grep -qxF -- "$2" <<<"$1"; }

echo ""
echo "=== sandbox timezone shape (#1178) ==="
echo ""

ARGV="$(run_sandbox SANDBOX_TZ=Europe/Paris)"
if argv_has "$ARGV" "TZ=Europe/Paris"; then ok "1. SANDBOX_TZ is passed as TZ"; else bad "1. SANDBOX_TZ is passed as TZ" "$(grep '^TZ=' <<<"$ARGV")"; fi

ARGV="$(run_sandbox TZ=Asia/Tokyo)"
if argv_has "$ARGV" "TZ=Asia/Tokyo"; then ok "2. caller TZ is used when SANDBOX_TZ is unset"; else bad "2. caller TZ is used" "$(grep '^TZ=' <<<"$ARGV")"; fi

ARGV="$(run_sandbox SANDBOX_TZ=Europe/Paris TZ=Asia/Tokyo)"
if argv_has "$ARGV" "TZ=Europe/Paris"; then ok "3. SANDBOX_TZ wins over TZ"; else bad "3. SANDBOX_TZ wins over TZ" "$(grep '^TZ=' <<<"$ARGV")"; fi

HOST_TZ=""
[ -r /etc/timezone ] && HOST_TZ="$(head -n1 /etc/timezone)"
[ -z "$HOST_TZ" ] && [ -L /etc/localtime ] && HOST_TZ="$(readlink /etc/localtime | sed -n 's#^.*/zoneinfo/##p')"
ARGV="$(run_sandbox)"
if [ -z "$HOST_TZ" ]; then
    if grep -q '^TZ=' <<<"$ARGV"; then bad "4. no host zone: no TZ passed" "$(grep '^TZ=' <<<"$ARGV")"; else ok "4. no host zone found: no TZ passed"; fi
elif argv_has "$ARGV" "TZ=$HOST_TZ"; then
    ok "4. default: host zone ($HOST_TZ) is passed"
else
    bad "4. default: host zone ($HOST_TZ) is passed" "$(grep '^TZ=' <<<"$ARGV")"
fi

echo ""
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
