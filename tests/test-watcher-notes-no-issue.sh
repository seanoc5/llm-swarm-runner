#!/usr/bin/env bash
# test-watcher-notes-no-issue.sh — issue #1254: the watcher_dead, watcher_back and
# runner_offline notes cite other issues in their text (#756, #1143, #899). Each is
# written by the real coordinator-watch.sh function, then mirrored by cminder-events.sh
# (curl is a stub). The event payload must carry the project but NO issue: the cited
# number is not the note's subject, and a sidecar without an issue must not fall back
# to the text regex.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"  # #1130
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WATCH="$ROOT/scripts/coordinator-watch.sh"
EV="$ROOT/scripts/cminder-events.sh"
T="$(mktemp -d -t watcher-notes-no-issue-XXXXXX)"
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/sandbox" "$T/bin" "$T/home"
: > "$T/sandbox/.env.example"
export HOME="$T/home"
unset NEEDS_YOU_BACKEND CMINDER_URL CMINDER_API_KEY CMINDER_FORUM_ID CMINDER_EVENTS WORKSPACE COORD_INBOX_DIR

# curl stub: appends each posted body (--data-binary @file) to $BODIES, answers 200.
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
body=""; prev=""
for a in "$@"; do [ "$prev" = "--data-binary" ] && body="${a#@}"; prev="$a"; done
[ -n "$body" ] && cat "$body" >> "$BODIES" && echo >> "$BODIES"
printf 200
STUB
chmod +x "$T/bin/curl"
export PATH="$T/bin:$PATH" BODIES="$T/bodies.log"

P="$T/ws/proj"; mkdir -p "$P/.swarm"
git -C "$P" init -q -b main
git -C "$P" remote add origin https://github.com/acme/proj.git

# The real functions from the watcher, with its state pointed at the scratch project.
eval "$(sed -n '/^sibling_fields_line() {/,/^}/p; /^sibling_back_note() {/,/^}/p; /^watcher_sibling_sweep_pass() {/,/^}/p; /^sibling_back_restart_scan() {/,/^}/p; /^sibling_watcher_running() {/,/^}/p; /^runner_health_sweep_pass() {/,/^}/p; /^coord_meta() {/,/^}/p; /^coord_inbox_write() {/,/^}/p; /^log_event() {/,/^}/p' "$WATCH")"
declare -A SIBLING_DEAD_LOGGED=() RUNNER_HEALTH_LOGGED=()
PROJECT_DIR="$P"; DRY_RUN=0; LLM_SWARM_DIR="$T/sandbox"
COORD_INBOX_DIR="$P/.swarm/coord-inbox"; COORD_INBOX_PROCESSED_DIR="$COORD_INBOX_DIR/processed"
COORD_INBOX_SELF_DIR="$COORD_INBOX_DIR/.self"; EVENTS_LOG="$P/.swarm/events.log"
WATCHER_DEAD_RING_DIR="$P/.swarm/watcher-dead-ring-pending"
RUNNER_OFFLINE_RING_DIR="$P/.swarm/runner-offline-ring-pending"
SIBLING_BACK_SCANNED=1
coord_split_flag_urgent() { :; }

# Fake watcher-check: one dead sibling ("dir<TAB>secs<TAB>last"). Fake runner health: one offline runner.
SIB="$T/ws/sib"; mkdir -p "$SIB/.swarm"
WATCHER_CHECK="$T/fake-watcher-check.sh"
printf '#!/usr/bin/env bash\n[ "$1" = "--siblings" ] && printf "%%s\\t100\\t2026-12-29T00:00:00Z\\n" "%s"\nexit 0\n' "$SIB" > "$WATCHER_CHECK"
chmod +x "$WATCHER_CHECK"
CI_RUNNER_HEALTH="$T/fake-health.sh"
cat > "$CI_RUNNER_HEALTH" <<'FAKE'
#!/usr/bin/env bash
echo '{"check":"runner-offline-with-queue","severity":"error","line":0,"match":"o/repo r1","message":"runner r1 is offline","repo":"o/repo","runner":"r1","queued_mins":30}'
exit 1
FAKE
chmod +x "$CI_RUNNER_HEALTH"
CI_HEALTH_REPOS="o/repo"

watcher_sibling_sweep_pass
sibling_back_note "$SIB" "seen after a watcher restart"
runner_health_sweep_pass

check "three notes were written" "3" "$(find "$COORD_INBOX_DIR" -maxdepth 1 -name '*.md' | wc -l | tr -d ' ')"
for k in watcher_dead watcher_back runner_offline; do
    f="$(find "$COORD_INBOX_DIR" -maxdepth 1 -name "*-$k-*.md")"
    case "$k" in
        watcher_dead)   cited=756 ;;
        watcher_back)   cited=1143 ;;
        runner_offline) cited=899 ;;
    esac
    check "$k note text still cites issue #$cited" "1" "$(grep -c "issue #$cited" "$f")"
    check "$k has a sidecar" "yes" "$([ -f "${f%.md}.meta.json" ] && echo yes || echo no)"
done

export NEEDS_YOU_BACKEND=corpusminder CMINDER_URL=http://cm.test CMINDER_API_KEY=test-api-key-0001 CMINDER_FORUM_ID=9 CMINDER_EVENTS=1
"$EV" sweep --project "$P"

payload() { jq -sc --arg k "$1" '.[]|select(.kind==$k)|.payload' "$BODIES"; }
for k in watcher_dead watcher_back runner_offline; do
    check "$k: exactly one event" "1" "$(jq -s --arg k "$k" '[.[]|select(.kind==$k)]|length' "$BODIES")"
    check "$k: payload has no issue" "false" "$(payload "$k" | jq 'has("issue")')"
done
check "watcher_dead: payload project is the sibling" "sib" "$(payload watcher_dead | jq -r .project)"
check "watcher_back: payload project is the sibling" "sib" "$(payload watcher_back | jq -r .project)"
check "runner_offline: payload project is this swarm" "proj" "$(payload runner_offline | jq -r .project)"
echo "all watcher-notes-no-issue tests passed"
