#!/usr/bin/env bash
# Behavioral test for issue #1185: run_post_merge_hook runs an executable
# <project>/.swarm/post-merge.sh with the PR number, and never fails the merge.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../scripts/swarm-merge.sh"
fail() { printf '\033[31m✗ %s\033[0m\n' "$*"; exit 1; }
ok()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
{ echo 'c_red()   { printf "%s" "$1"; }'; echo 'c_amber() { printf "%s" "$1"; }'
  sed -n '/^run_post_merge_hook() {/,/^}/p' "$SCRIPT"; } > "$TMP/fn.sh"
. "$TMP/fn.sh"

D="$TMP/proj"; mkdir -p "$D/.swarm"

out="$(run_post_merge_hook "$D" 7 2>&1)" || fail "no hook must return 0"
[ -z "$out" ] || fail "no hook must be silent, got: $out"
ok "no hook: silent no-op"

printf '#!/usr/bin/env bash\necho "args=$1 cwd=$(pwd)" > "%s/ran"\n' "$TMP" > "$D/.swarm/post-merge.sh"
out="$(run_post_merge_hook "$D" 7 2>&1)"; rc=$?
out_nx="$out"
[ ! -e "$TMP/ran" ] || fail "non-executable hook ran"
echo "$out_nx" | grep -q 'not executable' || fail "non-executable hook not reported"
ok "non-executable hook is skipped with a warning"

chmod +x "$D/.swarm/post-merge.sh"
out="$(run_post_merge_hook "$D" 7 2>&1)"
grep -q "args=7 cwd=$D" "$TMP/ran" || fail "hook not run with PR number from the checkout: $(cat "$TMP/ran" 2>&1)"
echo "$out" | grep -q 'exit 0' || fail "success not logged"
ok "executable hook runs from the checkout with PR number as \$1"

printf '#!/usr/bin/env bash\nexit 3\n' > "$D/.swarm/post-merge.sh"
rc=0; out="$(run_post_merge_hook "$D" 7 2>&1)" || rc=$?
[ "$rc" = 0 ] || fail "failing hook must not fail the merge (rc=$rc)"
echo "$out" | grep -q 'FAILED (exit 3' || fail "failure not reported loudly: $out"
ok "failing hook: reported, merge status unchanged"

printf '#!/usr/bin/env bash\nsleep 5\n' > "$D/.swarm/post-merge.sh"
rc=0; out="$(SWARM_POST_MERGE_TIMEOUT_SECS=1 run_post_merge_hook "$D" 7 2>&1)" || rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q 'timed out' || fail "timeout not reported: $out"
ok "hanging hook is killed at the timeout"

grep -q 'run_post_merge_hook "\$MAIN_WT" "\$PR_NUM"' "$SCRIPT" || fail "hook not wired after the [ff] success"
ff_ln=$(grep -n 'echo "\[ff\] \$FF_MSG"' "$SCRIPT" | head -1 | cut -d: -f1)
hk_ln=$(grep -n 'run_post_merge_hook "\$MAIN_WT"' "$SCRIPT" | head -1 | cut -d: -f1)
[ "$hk_ln" -gt "$ff_ln" ] || fail "hook must run after the ff message"
ok "hook is wired inside the ff-success branch"
