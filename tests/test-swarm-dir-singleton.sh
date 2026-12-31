#!/usr/bin/env bash
# Issue #1201: (a) a script's own checkout beats an inherited LLM_SWARM_DIR,
# (b) two coordinator-watch.sh from different checkout paths cannot run on one
# project.
set -uo pipefail
FAILS=0
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; FAILS=$((FAILS + 1)); }
check() { if [ "$2" = "$3" ]; then green "$1"; else red "$1 (expected [$2] got [$3])"; fi; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d -t swarm-dir-XXXXXX)"
WPID=""
trap '[ -n "$WPID" ] && kill "$WPID" 2>/dev/null; [ -n "${HPID:-}" ] && kill "$HPID" 2>/dev/null; rm -rf "$T"' EXIT

# --- (a) swarm_resolve_dir -------------------------------------------------
. "$ROOT/scripts/_swarm-dir.sh"
mkdir -p "$T/fix"
r() { ( "$@" ) 2>/dev/null; }
check "inherited foreign dir is overridden by own checkout" "$ROOT" \
    "$(LLM_SWARM_DIR=$T/fix r bash -c '. "$1/scripts/_swarm-dir.sh"; swarm_resolve_dir "$1/scripts"; echo $LLM_SWARM_DIR' _ "$ROOT")"
check "unset resolves to own checkout" "$ROOT" \
    "$(env -u LLM_SWARM_DIR bash -c '. "$1/scripts/_swarm-dir.sh"; swarm_resolve_dir "$1/scripts"; echo $LLM_SWARM_DIR' _ "$ROOT")"
check "LLM_SWARM_DIR_FORCE=1 keeps inherited" "$T/fix" \
    "$(LLM_SWARM_DIR=$T/fix LLM_SWARM_DIR_FORCE=1 bash -c '. "$1/scripts/_swarm-dir.sh"; swarm_resolve_dir "$1/scripts"; echo $LLM_SWARM_DIR' _ "$ROOT")"
mkdir -p "$T/nosb/scripts"   # not a real checkout (no sandbox.sh): inherited wins
check "non-checkout script dir keeps inherited" "$T/fix" \
    "$(LLM_SWARM_DIR=$T/fix bash -c '. "$1/scripts/_swarm-dir.sh"; swarm_resolve_dir "$2"; echo $LLM_SWARM_DIR' _ "$ROOT" "$T/nosb/scripts")"
# the reported failure: every script that derived LLM_SWARM_DIR with `${VAR:-}`
# must now go through swarm_resolve_dir before using it.
for f in provision-worker kill-finished-workers release-parked-worker requeue self-review-pr pr-ready watcher-check coordinator-watch; do
    check "$f resolves LLM_SWARM_DIR from its own checkout" 1 "$(grep -c '^\. .*_swarm-dir.sh.*swarm_resolve_dir' "$ROOT/scripts/$f.sh")"
done
# #1341: self-review-pr.sh must load prompts from its own checkout even with a
# foreign LLM_SWARM_DIR exported. Evaluate its resolution + SKILL/FOLLOWUP lines.
SR_LINES="$(grep -E '^(\. "\$SCRIPT_DIR/_swarm-dir.sh"|SKILL=|FOLLOWUP_SKILL=)' "$ROOT/scripts/self-review-pr.sh")"
check "self-review-pr.sh loads its skill prompts from its own checkout" \
    "$ROOT/prompts/skill-self-review.md $ROOT/prompts/skill-self-review-followup.md" \
    "$(LLM_SWARM_DIR=$T/fix bash -c 'SCRIPT_DIR="$1/scripts"; eval "$2"; echo "$SKILL $FOLLOWUP_SKILL"' _ "$ROOT" "$SR_LINES" 2>/dev/null)"
check "no script keeps the hijackable \${LLM_SWARM_DIR:-dirname} form" 0 \
    "$(grep -lE '^LLM_SWARM_DIR="\$\{LLM_SWARM_DIR:-\$\((dirname|cd)' "$ROOT"/scripts/*.sh | wc -l)"

# --- (b) cross-checkout watcher singleton -----------------------------------
command -v flock >/dev/null 2>&1 || { echo "flock missing; skipping (b)"; exit "$FAILS"; }
mkdir -p "$T/proj" && git -C "$T/proj" init -q
ln -s "$ROOT" "$T/other-checkout"
DRY_RUN=1 "$ROOT/scripts/coordinator-watch.sh" "$T/proj" >"$T/a.log" 2>&1 &
WPID=$!
for _ in $(seq 1 100); do [ -s "$T/proj/.swarm/coord-watch.pid" ] && break; sleep 0.2; done
check "first watcher records its pid in the lock" "$WPID" "$(cut -d' ' -f1 "$T/proj/.swarm/coord-watch.pid" 2>/dev/null)"
WATCH_SINGLETON_WAIT_SECS=1 DRY_RUN=1 timeout 30 "$T/other-checkout/scripts/coordinator-watch.sh" "$T/proj" >"$T/b.log" 2>&1; ec=$?
check "second watcher from another checkout path exits 3" 3 "$ec"
check "second watcher names the holder pid" 1 "$(grep -c "pid $WPID," "$T/b.log")"
kill "$WPID" 2>/dev/null; wait "$WPID" 2>/dev/null; WPID=""
check "a stopped watcher releases its claim" "no" "$([ -s "$T/proj/.swarm/coord-watch.pid" ] && echo yes || echo no)"

# restart race (#296 self-restart): the old holder is still alive when the
# replacement starts and dies a few seconds later; the replacement must end up
# running, not exit 3. The fake holder's cmdline names coordinator-watch.
cat >"$T/coordinator-watch-fake.sh" <<'FAKE'
#!/usr/bin/env bash
sleep 300
FAKE
chmod +x "$T/coordinator-watch-fake.sh"
"$T/coordinator-watch-fake.sh" & HPID=$!
echo "$HPID $T" >"$T/proj/.swarm/coord-watch.pid"
WATCH_SINGLETON_WAIT_SECS=20 DRY_RUN=1 "$ROOT/scripts/coordinator-watch.sh" "$T/proj" >"$T/d.log" 2>&1 &
WPID=$!
sleep 3
check "replacement still waiting while old holder lives" "$HPID" "$(cut -d' ' -f1 "$T/proj/.swarm/coord-watch.pid")"
kill "$HPID" 2>/dev/null; wait "$HPID" 2>/dev/null
for _ in $(seq 1 100); do [ "$(cut -d' ' -f1 "$T/proj/.swarm/coord-watch.pid" 2>/dev/null)" = "$WPID" ] && break; sleep 0.2; done
check "replacement claims after the old holder dies" "$WPID" "$(cut -d' ' -f1 "$T/proj/.swarm/coord-watch.pid" 2>/dev/null)"
check "replacement is still running" "yes" "$(kill -0 "$WPID" 2>/dev/null && echo yes || echo no)"
kill "$WPID" 2>/dev/null; wait "$WPID" 2>/dev/null; WPID=""

# a holder that never dies: the second watcher gives up with exit 3 after the wait
"$T/coordinator-watch-fake.sh" & HPID=$!
echo "$HPID $T" >"$T/proj/.swarm/coord-watch.pid"
WATCH_SINGLETON_WAIT_SECS=2 DRY_RUN=1 timeout 60 "$ROOT/scripts/coordinator-watch.sh" "$T/proj" >"$T/e.log" 2>&1; ec=$?
check "live holder: second watcher exits 3 after the bounded wait" 3 "$ec"
kill "$HPID" 2>/dev/null; wait "$HPID" 2>/dev/null
rm -f "$T/proj/.swarm/coord-watch.pid"
DRY_RUN=1 ONCE=1 timeout 60 "$ROOT/scripts/coordinator-watch.sh" "$T/proj" >"$T/c.log" 2>&1
check "ONCE=1 never takes the lock (no 'already runs for')" 0 "$(grep -c "already runs for" "$T/c.log")"

[ "$FAILS" -eq 0 ] && echo "all passed" || echo "$FAILS failed" >&2
exit "$FAILS"
