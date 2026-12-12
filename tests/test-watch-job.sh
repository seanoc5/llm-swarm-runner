#!/usr/bin/env bash
# test-watch-job.sh — issue #1189: watch-job.sh records a util-pane job (job file, log,
# quiet signal, inbox note) and coord-hook.sh shows each finished job once, on the
# operator's next message in split mode. tmux is a PATH stub; nothing is typed into a pane.
set -euo pipefail
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WJ="$ROOT/scripts/watch-job.sh"
HOOK="$ROOT/scripts/coord-hook.sh"
export LLM_SWARM_DIR="$ROOT"
unset COORD_SIGNAL COORD_SIGNAL_NOTIFY_CMD SESSION_NAME

T="$(mktemp -d -t watch-job-XXXXXX)"; trap 'rm -rf "$T"' EXIT
P="$T/proj"; mkdir -p "$P/.swarm" "$T/bin"
cat > "$T/bin/tmux" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$T/tmux.log"
case "\$1" in has-session) exit 0 ;; list-clients) echo /dev/pts/7 ;; esac
exit 0
STUB
chmod +x "$T/bin/tmux"; export PATH="$T/bin:$PATH"
printf 'COORD_MODE=split\n' > "$P/.swarm/.env"

echo "=== success ==="
rc=0; "$WJ" "$P" --label "publish overlay" -- 'echo built; echo done' >/dev/null || rc=$?
check "exit code is the job's" "0" "$rc"
J="$(ls "$P"/.swarm/jobs/*.json)"
check "one job file" "1" "$(ls "$P"/.swarm/jobs/*.json | wc -l)"
check "job file: label/exit/tail" "publish overlay|0|done" "$(jq -r '[.label, .exit, .tail[-3]] | join("|")' "$J")"
LOG="$(jq -r .log "$J")"
check "log ends FINISHED then EXIT=0" "EXIT=0" "$(tail -n 1 "$LOG")"
grep -q '^FINISHED ' "$LOG" && green "FINISHED line" || red "no FINISHED line"
grep -qF '@swarm_signal publish overlay finished, exit 0' "$T/tmux.log" && green "quiet signal sent" || red "no signal"
check "never types into a pane" "0" "$(grep -cE 'send-keys|paste-buffer|load-buffer' "$T/tmux.log" || true)"
N="$(ls "$P"/.swarm/coord-inbox/*-job-*.md)"
grep -q '^exit=0$' "$N" && green "inbox note names exit=0" || red "inbox note missing exit"

echo "=== failure, argv quoting ==="
rc=0; "$WJ" "$P" --label "bad one" -- bash -c 'echo "a b"; exit 7' >/dev/null || rc=$?
check "failing job's exit code passes through" "7" "$rc"
check "job file records 7" "7" "$(jq -r .exit "$(ls -t "$P"/.swarm/jobs/*.json | head -1)")"

echo "=== interrupted job is still reported ==="
setsid "$WJ" "$P" --label "killed one" -- sleep 30 >/dev/null 2>&1 &
wpid=$!; sleep 1; kill -TERM -- "-$wpid" 2>/dev/null || true; wait "$wpid" 2>/dev/null || true
KJ="$(grep -l '"killed one"' "$P"/.swarm/jobs/*.json 2>/dev/null | head -1)"
[ -n "$KJ" ] && green "job file written after TERM" || red "no job file after TERM"
check "recorded as a signal exit (143)" "143" "$(jq -r .exit "$KJ")"

echo "=== --until wait stops on TERM ==="
setsid "$WJ" "$P" --label "until killed" --until false --every 1 >/dev/null 2>&1 &
upid=$!; sleep 2; kill -TERM "$upid" 2>/dev/null || true
t0=$SECONDS; urc=0
while kill -0 "$upid" 2>/dev/null && [ $((SECONDS - t0)) -lt 5 ]; do sleep 0.2; done
if kill -0 "$upid" 2>/dev/null; then kill -KILL "$upid" 2>/dev/null; red "--until wait still running 5s after TERM"; fi
wait "$upid" 2>/dev/null || urc=$?
check "--until exits 143 on TERM" "143" "$urc"
UJ="$(grep -l '"until killed"' "$P"/.swarm/jobs/*.json 2>/dev/null | head -1)"
[ -n "$UJ" ] && green "job file written after TERM in --until" || red "no job file after TERM in --until"
check "--until job file records 143" "143" "$(jq -r .exit "$UJ")"
grep -q '^interrupted by SIGTERM' "$(jq -r .log "$UJ")" && green "log names SIGTERM" || red "log lacks interruption line"

echo "=== inbox urgency ==="
. "$ROOT/scripts/_coord-inbox-batch.sh"
urg=""; for f in "$P"/.swarm/coord-inbox/*-job-*.md; do urg="$urg$(grep -h '^exit=' "$f")=$(coord_item_urgency "$f") "; done
check "exit=0 batched, failure urgent" "exit=0=batched exit=143=urgent exit=143=urgent exit=7=urgent" "$(printf '%s\n' $urg | sort | paste -sd' ')"

echo "=== hook: shown once on the next operator message ==="
hook() { printf '{}' | CLAUDE_PROJECT_DIR="$P" COORD_HOOK_STATE=0 COORD_REPLY_LINT=0 "$HOOK" UserPromptSubmit; }
out="$(hook | jq -r '.hookSpecificOutput.additionalContext')"
grep -qF 'Jobs finished since your last message: publish overlay exit 0' <<<"$out" && grep -qF 'bad one exit 7' <<<"$out" \
    && green "both jobs injected" || red "hook output: $out"
out2="$(hook || true)"
check "second message: nothing new" "" "$out2"
sleep 0.1
"$WJ" "$P" --label "later" -- true >/dev/null
out3="$(hook | jq -r '.hookSpecificOutput.additionalContext')"
grep -qF 'later exit 0' <<<"$out3" && ! grep -qF 'publish overlay' <<<"$out3" && green "only the new job" || red "hook output: $out3"

echo "=== --until ==="
rc=0; "$WJ" "$P" --label "wait ok" --until 'true' --every 1s --timeout 5s >/dev/null || rc=$?
check "check passes: exit 0" "0" "$rc"
rc=0; "$WJ" "$P" --label "wait never" --until 'false' --every 1s --timeout 2s >/dev/null || rc=$?
check "timeout: exit 124" "124" "$rc"

echo "=== bad args ==="
rc=0; "$WJ" "$P" -- true >/dev/null 2>&1 || rc=$?; check "missing --label exits 2" "2" "$rc"
rc=0; "$WJ" "$P" --label x >/dev/null 2>&1 || rc=$?; check "missing command exits 2" "2" "$rc"
echo "all ok"
