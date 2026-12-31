#!/usr/bin/env bash
#
# test-shape-host-admission.sh — shape tests for the host-wide admission
# check in provision-worker.sh (2026-09-29): pending-spawn markers count
# toward HOST_MAX_WORKERS, load / memory / stagger refusals are exit 3 with
# a cap.refused reason, and _load-env.sh ignores HOST_* keys in a project's
# .swarm/.env. Stubs gh/tmux/docker like test-shape-orchestration.sh.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"  # #1130

green()  { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()    { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
heading(){ printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROVISION="$SCRIPT_DIR/../scripts/provision-worker.sh"
LOAD_ENV="$SCRIPT_DIR/../scripts/_load-env.sh"

TEST_DIR=$(mktemp -d -t shape-host-admission-XXXXXX)
trap '[ "${KEEP:-0}" = 1 ] || rm -rf "$TEST_DIR"' EXIT
mkdir -p "$TEST_DIR/bin" "$TEST_DIR/host-state"

# Minimal project: a git repo with one commit, a .swarm dir, no .swarm/.env.
PROJECT_DIR="$TEST_DIR/proj"
mkdir -p "$PROJECT_DIR/.swarm"
git -C "$PROJECT_DIR" init -q -b master
git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git clone -q --bare "$PROJECT_DIR" "$TEST_DIR/origin.git"
git -C "$PROJECT_DIR" remote add origin "$TEST_DIR/origin.git"
git -C "$PROJECT_DIR" fetch -q origin

cat > "$TEST_DIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "issue" ] && [ "${2:-}" = "view" ]; then
    [ "${3:-}" = "404" ] && { echo "stub-gh: issue not found" >&2; exit 1; }
    echo "FAKE-GH issue #${3:-?}: synthetic body for shape test"; exit 0
fi
echo "stub-gh: unhandled args: $*" >&2; exit 1
STUB
cat > "$TEST_DIR/bin/tmux" <<STUB
#!/usr/bin/env bash
case "\${1:-}" in
    has-session)   exit 0 ;;
    list-windows)  echo "coordinator"; echo "util" ;;
    new-window)    echo "\$*" >> "$TEST_DIR/tmux.log" ;;
esac
exit 0
STUB
cat > "$TEST_DIR/bin/docker" <<STUB
#!/usr/bin/env bash
if [ "\${1:-}" = "ps" ]; then cat "$TEST_DIR/docker-containers.txt" 2>/dev/null; fi
exit 0
STUB
chmod +x "$TEST_DIR"/bin/*
export PATH="$TEST_DIR/bin:$PATH"
export HOST_STATE_DIR="$TEST_DIR/host-state"
export LLM_SWARM_DIR="$TEST_DIR/sandbox"
mkdir -p "$LLM_SWARM_DIR"
printf 'HOST_MAX_WORKERS=2\n' > "$LLM_SWARM_DIR/.env.example"
cp "$SCRIPT_DIR/../sandbox.sh" "$LLM_SWARM_DIR/sandbox.sh"
mkdir -p "$LLM_SWARM_DIR/scripts" && cp "$SCRIPT_DIR"/../scripts/_load-env.sh "$LLM_SWARM_DIR/scripts/"
cp "$SCRIPT_DIR"/../scripts/_window-flags.sh "$LLM_SWARM_DIR/scripts/"
cp "$SCRIPT_DIR"/../scripts/_swarm-dir.sh "$LLM_SWARM_DIR/scripts/"
cp "$SCRIPT_DIR"/../scripts/provision-worker.sh "$LLM_SWARM_DIR/scripts/"
cp "$SCRIPT_DIR"/../scripts/lint-brief.sh "$LLM_SWARM_DIR/scripts/" 2>/dev/null || true
PROVISION="$LLM_SWARM_DIR/scripts/provision-worker.sh"

run_prov() {  # $1 issue, rest = env assignments; prints exit code
    local issue="$1"; shift
    set +e
    ( cd "$PROJECT_DIR" && env "$@" bash ${TRACE:+-x} "$PROVISION" "$issue" > "$TEST_DIR/prov-$issue.log" 2>&1 )
    local rc=$?
    set -e
    echo "$rc"
}
# issue #493: this stub's docker never reports the just-spawned issue's own
# container as running (docker-containers.txt here tracks only the
# HOST_MAX_WORKERS cap scenario, under different container names) — same
# gap as test-shape-orchestration.sh's stub. PROVISION_SPAWN_CHECK_SECS=0
# disables provision-worker.sh's unrelated post-spawn health check so it
# doesn't misread every admitted spawn here as a failed one; spawn health
# is covered for real by test-shape-provision-stale-container.sh instead.
off="HOST_MAX_LOAD1=0 HOST_MIN_MEM_AVAIL_MB=0 HOST_SPAWN_STAGGER_SECS=0 PROVISION_SPAWN_CHECK_SECS=0"

heading "1: admitted spawn leaves a pending marker; marker counts toward the cap"
: > "$TEST_DIR/docker-containers.txt"
# shellcheck disable=SC2086
rc=$(run_prov 11 $off)
[ "$rc" -eq 0 ] || red "first spawn should be admitted, rc=$rc: $(cat "$TEST_DIR/prov-11.log")"
[ -e "$HOST_STATE_DIR/pending-swarm-llm-proj-iss-11" ] || red "pending marker missing"
echo "swarm-other-iss-1" > "$TEST_DIR/docker-containers.txt"   # 1 running + 1 pending = cap 2
# shellcheck disable=SC2086
rc=$(run_prov 12 $off)
[ "$rc" -eq 3 ] || red "second spawn should be refused by running+pending, rc=$rc: $(cat "$TEST_DIR/prov-12.log")"
grep -q 'reason=host_max_workers total=2 running=1 pending=1' "$PROJECT_DIR/.swarm/events.log" || red "expected pending=1 in cap.refused event"
green "pending marker counted (running=1 + pending=1 >= 2)"

heading "2: marker is dropped once the container is visible"
echo "swarm-llm-proj-iss-11" > "$TEST_DIR/docker-containers.txt"  # the pending one is now running
# shellcheck disable=SC2086
rc=$(run_prov 12 $off)
[ "$rc" -eq 0 ] || red "spawn should be admitted once marker resolves, rc=$rc: $(cat "$TEST_DIR/prov-12.log")"
[ ! -e "$HOST_STATE_DIR/pending-swarm-llm-proj-iss-11" ] || red "resolved marker should be removed"
green "resolved marker removed, 1 running + 0 pending < 2 admits"

heading "2b: a marker's own stored TTL outlives this reader's shorter default (issue #546, self-review round 7)"
# Simulate a sibling project's marker written with a longer
# PROVISION_SPAWN_CHECK_SECS (e.g. 270s -> stored TTL 300s), aged past
# what THIS reader's own default TTL (120s, from PROVISION_SPAWN_CHECK_SECS=0
# in `off`) would tolerate. The old code judged every marker by the
# reader's own HOST_PENDING_TTL_SECS and would have dropped this one even
# though its own writer intended it to live another 100s.
: > "$TEST_DIR/docker-containers.txt"
rm -f "$HOST_STATE_DIR"/pending-* "$HOST_STATE_DIR/last-spawn"
echo 300 > "$HOST_STATE_DIR/pending-swarm-other-iss-99"
touch -d "@$(( $(date +%s) - 200 ))" "$HOST_STATE_DIR/pending-swarm-other-iss-99"
# shellcheck disable=SC2086
rc=$(run_prov 14 $off)
[ "$rc" -eq 0 ] || red "spawn should be admitted (foreign marker + this one = 2, under cap), rc=$rc: $(cat "$TEST_DIR/prov-14.log")"
[ -e "$HOST_STATE_DIR/pending-swarm-other-iss-99" ] || red "foreign marker aged 200s with its own 300s TTL must survive this reader's 120s default"
green "a 200s-old foreign marker storing its own 300s TTL survives a reader whose own default TTL is 120s"
# shellcheck disable=SC2086
rc=$(run_prov 15 $off)
[ "$rc" -eq 3 ] || red "third spawn should be refused: foreign(1) + iss-14(1) pending >= cap 2, rc=$rc: $(cat "$TEST_DIR/prov-15.log")"
grep -q 'reason=host_max_workers total=2 running=0 pending=2' "$PROJECT_DIR/.swarm/events.log" || red "expected pending=2 (foreign marker still counted) in cap.refused event"
green "the still-live foreign marker keeps counting toward HOST_MAX_WORKERS, proving it wasn't dropped"

heading "3: load, memory and stagger refusals"
rm -f "$HOST_STATE_DIR"/pending-* "$HOST_STATE_DIR/last-spawn"
: > "$TEST_DIR/docker-containers.txt"
printf '99.00 50.00 20.00 1/1 1\n' > "$TEST_DIR/loadavg"
printf 'MemTotal: 131072000 kB\nMemAvailable: 4194304 kB\n' > "$TEST_DIR/meminfo"
rc=$(run_prov 13 HOST_LOADAVG_FILE="$TEST_DIR/loadavg" HOST_MAX_LOAD1=48 HOST_MIN_MEM_AVAIL_MB=0 HOST_SPAWN_STAGGER_SECS=0)
[ "$rc" -eq 3 ] && grep -q 'reason=host_load load1=99.00 max=48' "$PROJECT_DIR/.swarm/events.log" || red "load refusal: rc=$rc $(cat "$TEST_DIR/prov-13.log")"
[ -s "$PROJECT_DIR/.swarm/host-load-refused" ] && awk '{exit !($2==48 && $3==13)}' "$PROJECT_DIR/.swarm/host-load-refused" || red "host_load refusal must leave .swarm/host-load-refused (<epoch> 48 13) for the watcher (#803)"
green "host_load refusal leaves the retry marker (#803)"
printf '12.90 5.00 1.00 1/1 1\n' > "$TEST_DIR/loadavg"
rc=$(run_prov 13 HOST_LOADAVG_FILE="$TEST_DIR/loadavg" HOST_MAX_LOAD1=12 HOST_MIN_MEM_AVAIL_MB=0 HOST_SPAWN_STAGGER_SECS=0)
[ "$rc" -eq 3 ] && grep -q 'reason=host_load load1=12.90 max=12' "$PROJECT_DIR/.swarm/events.log" || red "fractional load refusal: rc=$rc $(cat "$TEST_DIR/prov-13.log")"
green "load1 12.90 > 12 refused (decimals compared, not truncated)"
printf '1.00 1.00 1.00 1/1 1\n' > "$TEST_DIR/loadavg"
# Issue 13 is refused (marker names 13). A passing dispatch for a DIFFERENT issue (14)
# must leave that marker so 13's retry wake still fires.
rc=$(run_prov 14 HOST_LOADAVG_FILE="$TEST_DIR/loadavg" HOST_MAX_LOAD1=48 HOST_MIN_MEM_AVAIL_MB=0 HOST_SPAWN_STAGGER_SECS=0 PROVISION_SPAWN_CHECK_SECS=0)
[ "$rc" -eq 0 ] || red "issue 14 should pass the load check, rc=$rc: $(cat "$TEST_DIR/prov-14.log")"
[ -s "$PROJECT_DIR/.swarm/host-load-refused" ] && awk '{exit !($3==13)}' "$PROJECT_DIR/.swarm/host-load-refused" || red "a passing dispatch for issue 14 must not clear issue 13's retry marker (#803)"
green "passing dispatch for another issue keeps the refused issue's marker (#803)"
rm -f "$HOST_STATE_DIR"/pending-* "$HOST_STATE_DIR/last-spawn"   # the admitted spawn above must not stagger later cases
rc=$(run_prov 13 HOST_LOADAVG_FILE="$TEST_DIR/loadavg" HOST_MEMINFO_FILE="$TEST_DIR/meminfo" HOST_MAX_LOAD1=48 HOST_MIN_MEM_AVAIL_MB=16384 HOST_SPAWN_STAGGER_SECS=0)
[ ! -e "$PROJECT_DIR/.swarm/host-load-refused" ] || red "a load check that passes must clear the retry marker (#803)"
green "passing load check clears the retry marker (#803)"

rc=$(run_prov 13 HOST_MEMINFO_FILE="$TEST_DIR/meminfo" HOST_MAX_LOAD1=0 HOST_MIN_MEM_AVAIL_MB=16384 HOST_SPAWN_STAGGER_SECS=0)
[ "$rc" -eq 3 ] && grep -q 'reason=host_mem avail_mb=4096 min_mb=16384' "$PROJECT_DIR/.swarm/events.log" || red "mem refusal: rc=$rc $(cat "$TEST_DIR/prov-13.log")"
green "MemAvailable 4096 MB < 16384 refused (exit 3, reason=host_mem)"
rc=$(run_prov 13 HOST_MAX_LOAD1=0 HOST_MIN_MEM_AVAIL_MB=0 HOST_SPAWN_STAGGER_SECS=600 PROVISION_SPAWN_CHECK_SECS=0)
[ "$rc" -eq 0 ] || red "first spawn with stagger should be admitted: $(cat "$TEST_DIR/prov-13.log")"
rc=$(run_prov 14 HOST_MAX_LOAD1=0 HOST_MIN_MEM_AVAIL_MB=0 HOST_SPAWN_STAGGER_SECS=600)
[ "$rc" -eq 3 ] && grep -q 'reason=spawn_stagger' "$PROJECT_DIR/.swarm/events.log" || red "stagger refusal: rc=$rc $(cat "$TEST_DIR/prov-14.log")"
green "second spawn inside the stagger window refused (exit 3, reason=spawn_stagger)"

heading "3b: dispatch pause refuses until it expires, then is removed"
rm -f "$HOST_STATE_DIR/last-spawn"
echo "$(( $(date +%s) + 600 )) nightly full-test run" > "$HOST_STATE_DIR/dispatch-paused"
# shellcheck disable=SC2086
rc=$(run_prov 15 $off)
[ "$rc" -eq 3 ] && grep -q 'reason=dispatch_paused left=' "$PROJECT_DIR/.swarm/events.log" \
    && grep -q 'Retry after' "$TEST_DIR/prov-15.log" || red "pause refusal: rc=$rc $(cat "$TEST_DIR/prov-15.log")"
green "live pause refused (exit 3, reason=dispatch_paused, names a retry wait)"
echo "$(( $(date +%s) - 1 )) stale" > "$HOST_STATE_DIR/dispatch-paused"
# shellcheck disable=SC2086
rc=$(run_prov 15 $off)
[ "$rc" -eq 0 ] || red "expired pause should admit, rc=$rc: $(cat "$TEST_DIR/prov-15.log")"
[ ! -e "$HOST_STATE_DIR/dispatch-paused" ] || red "expired pause file should be removed"
green "expired pause ignored and removed"
rm -f "$HOST_STATE_DIR"/pending-*
echo "garbage nightly" > "$HOST_STATE_DIR/dispatch-paused"
rm -f "$HOST_STATE_DIR/last-spawn"
# shellcheck disable=SC2086
rc=$(run_prov 16 $off)
[ "$rc" -eq 0 ] || red "malformed pause file should admit, not crash, rc=$rc: $(cat "$TEST_DIR/prov-16.log")"
[ ! -e "$HOST_STATE_DIR/dispatch-paused" ] || red "malformed pause file should be removed"
green "malformed pause file ignored and removed"

heading "3b2: the agy credit pause (#1250) refuses agy workers only"
rm -f "$HOST_STATE_DIR/last-spawn" "$HOST_STATE_DIR"/pending-*
echo "$(( $(date +%s) + 600 )) agy-credit: Gemini prepayment credits depleted (HTTP 402)" > "$HOST_STATE_DIR/agy-credit-paused"
# shellcheck disable=SC2086
rc=$(run_prov 17 WORKER_CMD=agy $off)
[ "$rc" -eq 3 ] && grep -q 'agy dispatch paused host-wide' "$TEST_DIR/prov-17.log" && grep -q 'reason=dispatch_paused left=' "$PROJECT_DIR/.swarm/events.log" \
    || red "agy worker should be refused like the nightly pause: rc=$rc $(cat "$TEST_DIR/prov-17.log")"
green "agy worker refused while the agy credit pause is live (exit 3, reason=dispatch_paused)"
# shellcheck disable=SC2086
rc=$(run_prov 18 WORKER_CMD=claude $off)
[ "$rc" -eq 0 ] || red "claude worker must still dispatch, rc=$rc: $(cat "$TEST_DIR/prov-18.log")"
green "claude worker still dispatched during the agy credit pause"
rm -f "$HOST_STATE_DIR/agy-credit-paused" "$HOST_STATE_DIR/last-spawn" "$HOST_STATE_DIR"/pending-*

heading "3c: a failed issue fetch refuses before admission (no pending marker, no brief)"
rm -f "$HOST_STATE_DIR"/pending-* "$HOST_STATE_DIR/last-spawn"
# shellcheck disable=SC2086
rc=$(run_prov 404 $off)
[ "$rc" -eq 2 ] || red "failed gh issue view should exit 2, rc=$rc: $(cat "$TEST_DIR/prov-404.log")"
[ ! -e "$HOST_STATE_DIR/pending-swarm-llm-proj-iss-404" ] || red "no pending marker should be written when the issue fetch fails"
[ -z "$(find "$TEST_DIR" -path '*wt-issue-404/.swarm/tasks/inbox/*' -type f)" ] || red "no brief (or .tmp file) should be left in inbox/"
green "gh issue view failure: exit 2, no pending marker, empty inbox"

heading "4: _load-env.sh ignores HOST_* keys in <project>/.swarm/.env"
printf 'HOST_MAX_WORKERS=99\nMAX_WORKERS=7\n' > "$PROJECT_DIR/.swarm/.env"
out=$(cd "$PROJECT_DIR" && bash -c ". '$LOAD_ENV' '$PROJECT_DIR'; echo \"\$HOST_MAX_WORKERS \$MAX_WORKERS\"" 2>"$TEST_DIR/loadenv.err")
[ "$out" = "2 7" ] || red "expected 'HOST_MAX_WORKERS=2 (host tier) MAX_WORKERS=7 (project)', got '$out'"
grep -q 'host-only keys are ignored' "$TEST_DIR/loadenv.err" || red "expected a warning about the ignored key"
green "project HOST_MAX_WORKERS=99 ignored with a warning; host tier value 2 wins; MAX_WORKERS still project-settable"

echo
green "all host-admission shape tests passed"
