#!/usr/bin/env bash
# test-operator-signal.sh — issue #1083: split mode shows ONE quiet tmux line when
# a work run adds a Needs-you item (or a util job reports), and never touches a pane.
# tmux is a PATH stub that logs every call.
set -euo pipefail
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SIG="$ROOT/scripts/operator-signal.sh"
RUN="$ROOT/scripts/coord-work-run.sh"
export LLM_SWARM_DIR="$ROOT"
unset COORD_SIGNAL COORD_SIGNAL_NOTIFY_CMD SESSION_NAME

T="$(mktemp -d -t op-signal-XXXXXX)"; trap 'rm -rf "$T"' EXIT
P="$T/proj"; mkdir -p "$P/.swarm" "$T/bin"
cat > "$T/bin/tmux" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$T/tmux.log"
case "\$1" in
    has-session) exit 0 ;;
    set-option) if [ "\$4" = -u ]; then rm -f "$T/opt"; else printf '%s' "\${@:5}" > "$T/opt"; fi ;;
    show-option) cat "$T/opt" 2>/dev/null ;;
    list-clients) echo /dev/pts/7; echo /dev/pts/8 ;;
esac
exit 0
STUB
chmod +x "$T/bin/tmux"; export PATH="$T/bin:$PATH"
log() { cat "$T/tmux.log" 2>/dev/null || true; }
reset() { : > "$T/tmux.log"; }

printf '# Needs you\n- **1042a** 🟡 merge PR 3377\n- **1043a** 🔴 decide the reload\n' > "$P/.swarm/needs-you.md"
reset; "$SIG" "$P"
check "new items: one option set naming count and newest" "yes" \
    "$(log | grep -qF 'set-option -t llm-proj @swarm_signal needs you: 2 new, newest: 1043a 🔴 decide the reload' && echo yes || echo no)"
check "one display-message per attached client" "2" "$(log | grep -c '^display-message -c')"
check "never types into a pane" "0" "$(log | grep -cE 'send-keys|paste-buffer|load-buffer' || true)"

reset; "$SIG" "$P"
check "unchanged list: silent" "" "$(log)"

printf -- '- **1044a** 🟡 merge PR 3400\n' >> "$P/.swarm/needs-you.md"
reset; "$SIG" "$P"
check "one added item: '1 new'" "yes" "$(log | grep -qF 'needs you: 1 new, newest: 1044a 🟡 merge PR 3400' && echo yes || echo no)"

grep -v 1042a "$P/.swarm/needs-you.md" > "$T/ny"; cp "$T/ny" "$P/.swarm/needs-you.md"
reset; "$SIG" "$P"
check "an item only resolved: silent" "" "$(log)"

reset; "$SIG" "$P" --text "reload done, exit 0 #[x]"
check "--text signals the given line, # doubled so tmux shows it literally" "yes" \
    "$(log | grep -qF '@swarm_signal reload done, exit 0 ##[x]' && echo yes || echo no)"

reset; COORD_SIGNAL=0 "$SIG" "$P" --text "x"
check "COORD_SIGNAL=0: silent" "" "$(log)"

reset; COORD_SIGNAL_NOTIFY_CMD='printf %s "$1" > '"$T"'/notified' "$SIG" "$P" --text "hello"
check "COORD_SIGNAL_NOTIFY_CMD gets the line" "hello" "$(cat "$T/notified" 2>/dev/null || true)"

# One signal per work run: coord-work-run.sh calls it once, after the run.
printf '# Needs you\n- **9a** 🟡 only item\n' > "$P/.swarm/needs-you.md"; rm -f "$P/.swarm/needs-you.signaled"
reset
COORD_WORK_RUN_CMD='printf "%s\n" "- **9b** 🟡 added by the run" >> .swarm/needs-you.md' "$RUN" "$P" "go" >/dev/null 2>&1
check "work run that adds an item: exactly one needs-you signal" "1" "$(log | grep -c 'set-option -t llm-proj @swarm_signal needs you')"
check "...naming 2 new (the list had no snapshot yet)" "yes" "$(log | grep -qF 'needs you: 2 new, newest: 9b' && echo yes || echo no)"
reset
COORD_WORK_RUN_CMD=true "$RUN" "$P" "go" >/dev/null 2>&1
check "work run that changes nothing: no needs-you signal" "0" "$(log | grep -c '@swarm_signal needs you' || true)"

# Issue #1181: busy line at start, refresh with the latest action, done/failed at the end.
rm -f "$T/opt"
printf '# Needs you\n' > "$P/.swarm/needs-you.md"; cp "$P/.swarm/needs-you.md" "$P/.swarm/needs-you.signaled"
reset
rm -f "$T/opt"; COORD_BUSY_REFRESH_SECS=1 COORD_WORK_RUN_CMD='sleep 0.3; echo "{\"command\":\"swarm-merge.sh 3700 --expect-head abc\"}"; sleep 2.5' "$RUN" "$P" "go" >/dev/null 2>&1
check "run start: busy line with local start time" "yes" \
    "$(log | grep -qE 'set-option -t llm-proj @swarm_signal coordinator busy since [0-9]{2}:[0-9]{2}$' && echo yes || echo no)"
check "refresh: latest action from the run log" "yes" \
    "$(log | grep -qE '@swarm_signal coordinator busy since [0-9:]{5}, merging ##3700$' && echo yes || echo no)"
check "ok end: done line with status and minutes" "yes" \
    "$(log | grep -qE '@swarm_signal coordinator done [0-9:]{5} \(ok, 0 min\)$' && echo yes || echo no)"
check "no pane writes during a run" "0" "$(log | grep -cE 'send-keys|paste-buffer|load-buffer' || true)"
reset
COORD_WORK_RUN_CMD='exit 3' "$RUN" "$P" "go" >/dev/null 2>&1 || true
check "failed end: failed line" "yes" \
    "$(log | grep -qE '@swarm_signal coordinator failed [0-9:]{5} \(error, 0 min\)$' && echo yes || echo no)"
reset
COORD_WORK_RUN_CMD='printf "%s\n" "- **7a** 🟡 new thing" >> .swarm/needs-you.md' "$RUN" "$P" "go" >/dev/null 2>&1
check "new Needs-you items replace the done line" "yes" \
    "$(log | grep -qF '@swarm_signal needs you: 1 new, newest: 7a' && ! log | grep -q 'coordinator done' && echo yes || echo no)"
reset
COORD_SIGNAL=0 COORD_WORK_RUN_CMD=true "$RUN" "$P" "go" >/dev/null 2>&1
check "COORD_SIGNAL=0: no busy/done lines" "" "$(log)"

# Review fix: an unread needs-you alert survives the next run's busy/done lines, and they never pop up or notify.
reset; printf '# Needs you\n- **8a** 🟡 unread\n' > "$P/.swarm/needs-you.md"
COORD_WORK_RUN_CMD=true "$RUN" "$P" "go" >/dev/null 2>&1   # run A: signals needs-you
reset
COORD_SIGNAL_NOTIFY_CMD='echo x >> '"$T"'/notified2' COORD_WORK_RUN_CMD=true "$RUN" "$P" "go" >/dev/null 2>&1   # run B: nothing new
check "run B leaves the unread needs-you line alone" "0" "$(log | grep -c 'set-option .*@swarm_signal coordinator' || true)"
check "busy/done lines: no popup, no notify cmd" "00" "$(log | grep -c '^display-message' || true)$(cat "$T/notified2" 2>/dev/null | wc -l)"

# The operator's next message clears it.
cat > "$T/hookin.json" <<<'{}'
reset
mkdir -p "$P/.swarm"; printf 'COORD_MODE=split\n' > "$P/.swarm/.env"
CLAUDE_PROJECT_DIR="$P" "$ROOT/scripts/coord-hook.sh" UserPromptSubmit < "$T/hookin.json" >/dev/null 2>&1 || true
check "UserPromptSubmit clears @swarm_signal" "yes" "$(log | grep -qF 'set-option -t llm-proj -u @swarm_signal' && echo yes || echo no)"

# Orphaned refresh loop: SIGKILL runs no trap, so the loop must notice the dead
# wrapper itself and exit instead of rewriting a stale "busy" line forever.
OP="$T/orphan"; mkdir -p "$OP/.swarm"
COORD_BUSY_REFRESH_SECS=1 COORD_WORK_RUN_CMD='sleep 60' "$RUN" "$OP" p >/dev/null 2>&1 &
WRAP=$!
LOOP=""
for _ in $(seq 1 50); do
    LOOP="$(ps -o pid=,comm= --ppid "$WRAP" 2>/dev/null | awk '$2 != "timeout" && $2 != "tee" && $2 != "sleep" {print $1; exit}' || true)"
    [ -n "$LOOP" ] && break
    sleep 0.1
done
[ -n "$LOOP" ] || red "could not find the refresh loop under wrapper $WRAP"
kill -KILL "$WRAP"; wait "$WRAP" 2>/dev/null || true
GONE=no
for _ in $(seq 1 40); do
    kill -0 "$LOOP" 2>/dev/null || { GONE=yes; break; }
    sleep 0.1
done
pkill -x sleep -P 1 2>/dev/null || true
[ "$GONE" = yes ] || kill -KILL "$LOOP" 2>/dev/null || true
check "refresh loop exits within a couple of ticks after the wrapper is SIGKILLed" "yes" "$GONE"
echo "all ok"
