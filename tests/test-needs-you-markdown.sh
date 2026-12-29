#!/usr/bin/env bash
# test-needs-you-markdown.sh — issue #1243: multi-line Markdown --background / --background-file
# survives into the store, the corpusminder POST description, and an indented needs-you.md that
# `check` accepts. curl is a stub that logs the POST body.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NY="$ROOT/scripts/needs-you.sh"
T="$(mktemp -d -t needs-you-md-XXXXXX)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/sandbox" "$T/bin" "$T/home"
: > "$T/sandbox/.env.example"
export LLM_SWARM_DIR="$T/sandbox" HOME="$T/home" CALLS="$T/calls.log"
unset CMINDER_FORUM_ID
export NEEDS_YOU_BACKEND=corpusminder CMINDER_URL=http://cm.invalid CMINDER_API_KEY=k
printf '#!/bin/sh\nexit 1\n' > "$T/bin/gh"; chmod +x "$T/bin/gh"
cat > "$T/bin/curl" <<'EOS'
#!/usr/bin/env bash
body=""; prev=""
for a in "$@"; do [ "$prev" = "--data-binary" ] && body="$a"; prev="$a"; done
printf '%s\n' "$body" >> "$CALLS"
echo '{"id":7}'
EOS
chmod +x "$T/bin/curl"
export PATH="$T/bin:$PATH"
P="$T/p"; mkdir -p "$P/.swarm"; git -C "$P" init -q
MD=$'Loads the county boundary shapefile into the dev database so map pages have data.\n\n- Run it: `make load-shapes` fills the table.\n- Skip it: map pages stay empty until the next nightly job.'
add() { "$NY" add --check-source operator --project "$P" --do 'Say `go`' "$@"; }

add --title "Inline md" --background "$MD" >/dev/null
printf '%s\n' "$MD" > "$T/bg.md"
add --title "From file" --background-file "$T/bg.md" >/dev/null
printf '%s\n' "$MD" | add --title "From stdin" --background-file - >/dev/null

n="$(jq -r 'select(.background == "'"$(printf '%s' "$MD" | sed ':a;N;$!ba;s/\n/\\n/g')"'") | .title' "$P/.swarm/needs-you.jsonl" | wc -l)"
check "all three paths store the exact newlines" 3 "$n"
check "POST description keeps the newlines (3 posts)" 3 "$(jq -r 'select(.description == $d) | 1' --arg d "$MD" "$T/calls.log" | wc -l)"

out="$("$NY" render --project "$P")"
grep -qF $'  What this is: Loads the county' <<<"$out" || red "first line not under What this is:"
grep -qF $'\n    - Run it: `make load-shapes`' <<<"$out" || red "bullet not indented under What this is:"
check "no trailing-space lines in render" 0 "$(grep -c ' $' <<<"$out" || true)"
"$NY" render --write --project "$P" >/dev/null
set +e; "$NY" check --project "$P" >/dev/null 2>&1; ec=$?; set -e
check "check passes on multi-line background" 0 "$ec"

set +e; add --title both --background x --background-file "$T/bg.md" >/dev/null 2>&1; ec=$?; set -e
check "both flags refused" 1 "$([ "$ec" != 0 ] && echo 1 || echo 0)"
set +e; add --title nofile --background-file "$T/missing" >/dev/null 2>&1; ec=$?; set -e
check "missing file refused" 1 "$([ "$ec" != 0 ] && echo 1 || echo 0)"
help_out="$("$NY" --help)"
check "--help includes echo-status docs" 1 "$(printf '%s\n' "$help_out" | grep -q 'echo-status (local only)' && echo 1 || echo 0)"
check "--help stops before the code" 0 "$(printf '%s\n' "$help_out" | grep -c 'set -euo pipefail')"
echo "all needs-you markdown tests passed"
