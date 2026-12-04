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
check "work run that adds an item: exactly one signal" "1" "$(log | grep -c 'set-option -t llm-proj @swarm_signal')"
check "...naming 2 new (the list had no snapshot yet)" "yes" "$(log | grep -qF 'needs you: 2 new, newest: 9b' && echo yes || echo no)"
reset
COORD_WORK_RUN_CMD=true "$RUN" "$P" "go" >/dev/null 2>&1
check "work run that changes nothing: no signal" "" "$(log)"

# The operator's next message clears it.
cat > "$T/hookin.json" <<<'{}'
reset
mkdir -p "$P/.swarm"; printf 'COORD_MODE=split\n' > "$P/.swarm/.env"
CLAUDE_PROJECT_DIR="$P" "$ROOT/scripts/coord-hook.sh" UserPromptSubmit < "$T/hookin.json" >/dev/null 2>&1 || true
check "UserPromptSubmit clears @swarm_signal" "yes" "$(log | grep -qF 'set-option -t llm-proj -u @swarm_signal' && echo yes || echo no)"
echo "all ok"
