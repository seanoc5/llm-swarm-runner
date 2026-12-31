#!/usr/bin/env bash
# test-provision-gh-unavailable.sh — issue #1323: the real provision-worker.sh,
# with a gh stub that fails with a rate-limit message on stderr, exits 2 and
# prints `gh.unavailable reason=rate_limit`, and a caller that captures output
# the way coordinator-watch.sh's dispatch_retry_pass does (out="$(... 2>&1)")
# sees both. Also: the gh error temp file does not outlive the script.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"

green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_DIR=$(mktemp -d -t provision-gh-unavail-XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT
mkdir -p "$TEST_DIR/bin" "$TEST_DIR/tmp"

PROJECT_DIR="$TEST_DIR/proj"
mkdir -p "$PROJECT_DIR/.swarm"
git -C "$PROJECT_DIR" init -q -b master
git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git clone -q --bare "$PROJECT_DIR" "$TEST_DIR/origin.git"
git -C "$PROJECT_DIR" remote add origin "$TEST_DIR/origin.git"
git -C "$PROJECT_DIR" fetch -q origin

cat > "$TEST_DIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "GraphQL: API rate limit already exceeded for user ID 1." >&2
exit 1
STUB
cat > "$TEST_DIR/bin/tmux" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in has-session) exit 0 ;; list-windows) echo coordinator ;; esac
exit 0
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_DIR/bin/docker"
chmod +x "$TEST_DIR"/bin/*
export PATH="$TEST_DIR/bin:$PATH"
export HOST_STATE_DIR="$TEST_DIR/host-state"
export TMPDIR="$TEST_DIR/tmp"   # mktemp -t lands here, so leftovers are visible
export LLM_SWARM_DIR="$TEST_DIR/sandbox"
mkdir -p "$LLM_SWARM_DIR/scripts" "$HOST_STATE_DIR"
cp "$SCRIPT_DIR/../sandbox.sh" "$LLM_SWARM_DIR/sandbox.sh"
cp "$SCRIPT_DIR"/../scripts/_load-env.sh "$SCRIPT_DIR"/../scripts/_swarm-dir.sh "$SCRIPT_DIR"/../scripts/_window-flags.sh \
   "$SCRIPT_DIR"/../scripts/provision-worker.sh "$LLM_SWARM_DIR/scripts/"
PROVISION="$LLM_SWARM_DIR/scripts/provision-worker.sh"
cp "$SCRIPT_DIR"/../scripts/lint-brief.sh "$LLM_SWARM_DIR/scripts/" 2>/dev/null || true

# Same capture shape as dispatch_retry_pass: out="$(timeout N script ... 2>&1)" || rc=$?
rc=0
out="$( cd "$PROJECT_DIR" && env HOST_MAX_LOAD1=0 HOST_MIN_MEM_AVAIL_MB=0 HOST_SPAWN_STAGGER_SECS=0 \
    PROVISION_SPAWN_CHECK_SECS=0 BRIEF_LINT=0 timeout 120 "$PROVISION" 1323 "$PROJECT_DIR" 2>&1 )" || rc=$?

[ "$rc" = 2 ] || red "expected exit 2, got $rc: $out"
green "rate-limited gh: provision-worker.sh exits 2"
case "$out" in *"gh.unavailable reason=rate_limit"*) green "gh.unavailable reason=rate_limit reaches a 2>&1 capture" ;;
    *) red "gh.unavailable line missing from captured output: $out" ;; esac
case "$out" in *"Could not resolve to an Issue"*) red "must not look like issue-not-found" ;; esac
left="$(find "$TMPDIR" -maxdepth 1 -name 'provision-gh-err-*' | wc -l | tr -d ' ')"
[ "$left" = 0 ] || red "gh error temp file left behind ($left)"
green "no provision-gh-err temp file left behind"

# #1323: the temp file is created on the line right before the trap that removes it.
n_mk="$(grep -n '^GH_ERR_FILE="\$(mktemp' "$PROVISION" | cut -d: -f1)"
n_tr="$(grep -n '^trap on_exit EXIT$' "$PROVISION" | cut -d: -f1)"
[ "$((n_tr - n_mk))" = 1 ] || red "GH_ERR_FILE mktemp (line $n_mk) is not immediately before trap on_exit EXIT (line $n_tr)"
green "GH_ERR_FILE is created immediately before the EXIT trap"
green "all provision gh-unavailable checks passed"
