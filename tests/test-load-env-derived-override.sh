#!/usr/bin/env bash
# Issue #1128: a project .swarm/.env edited AFTER the coordinator started must beat
# the .env.example default the coordinator inherited, without overriding a value the
# operator exported themselves. Also: needs-you.sh add takes the corpusminder path.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"  # #1130
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0; ok() { echo "PASS: $1"; }; bad() { echo "FAIL: $1"; fail=1; }
mkdir -p "$T/sb" "$T/proj/.swarm" "$T/bin" "$T/home"
echo 'NEEDS_YOU_BACKEND=file' > "$T/sb/.env.example"
export LLM_SWARM_DIR="$T/sb" HOME="$T/home"
unset NEEDS_YOU_BACKEND SWARM_ENV_DERIVED_KEYS CMINDER_URL CMINDER_API_KEY CMINDER_FORUM_ID

load() { bash -c '. "$0/scripts/_load-env.sh" "$1"; echo "${NEEDS_YOU_BACKEND-unset}"' "$ROOT" "$T/proj"; }

# 1. first load fills the default and records it as derived
v="$(bash -c '. "$0/scripts/_load-env.sh" "$1"; echo "$NEEDS_YOU_BACKEND|$SWARM_ENV_DERIVED_KEYS"' "$ROOT" "$T/proj")"
case "$v" in "file| NEEDS_YOU_BACKEND "*|"file| NEEDS_YOU_BACKEND") ok "default recorded as derived";; *) bad "derived list: [$v]";; esac

# 2. child inheriting the derived default sees the later project override
echo 'NEEDS_YOU_BACKEND=corpusminder' > "$T/proj/.swarm/.env"
v="$(NEEDS_YOU_BACKEND=file SWARM_ENV_DERIVED_KEYS=' NEEDS_YOU_BACKEND ' load)"
[ "$v" = corpusminder ] && ok "project override beats inherited derived default" || bad "got $v"

# 3. an operator export (not in the derived list) still wins
v="$(NEEDS_YOU_BACKEND=file load)"
[ "$v" = file ] && ok "operator export still wins" || bad "operator export got $v"

# 4. needs-you.sh add files in corpusminder despite the inherited default
cat > "$T/bin/curl" <<'C'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"; echo '{"id":7}'
C
chmod +x "$T/bin/curl"; export CALLS="$T/calls"; : > "$CALLS"
printf 'NEEDS_YOU_BACKEND=corpusminder\nCMINDER_URL=http://x.invalid\nCMINDER_API_KEY=k\nCMINDER_FORUM_ID=1049\n' > "$T/proj/.swarm/.env"
BG="Loads the county boundary shapefile into the development database so the map pages have data; it is open because last night's load job skipped it."
PATH="$T/bin:$PATH" NEEDS_YOU_BACKEND=file SWARM_ENV_DERIVED_KEYS=' NEEDS_YOU_BACKEND ' \
  "$ROOT/scripts/needs-you.sh" add --project "$T/proj" --title "Load shapefile" --background "$BG" \
  --do 'run `./load-shapes.sh`' --check-source operator >/dev/null 2>&1 || true
grep -q '/api/items' "$CALLS" && ok "needs-you add took the corpusminder path" || bad "no corpusminder call"

# 5. warn when an operator export disagrees with the file
w="$(PATH="$T/bin:$PATH" NEEDS_YOU_BACKEND=file "$ROOT/scripts/needs-you.sh" add --project "$T/proj" --title "Load shapefile two" --background "$BG" --do 'run `./x.sh`' --check-source operator 2>&1 >/dev/null || true)"
case "$w" in *"sets NEEDS_YOU_BACKEND=corpusminder"*) ok "mismatch warning";; *) bad "no warning: $w";; esac
exit $fail
