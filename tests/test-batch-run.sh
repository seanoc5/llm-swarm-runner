#!/usr/bin/env bash
# Issue #491: batch-run.sh falls back to a plain exec without systemd-run,
# prefixes systemd-run when it works, and coordinator-claude.sh wraps only
# when SWARM_BATCH_SLICE=1.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0; ok() { echo "PASS: $1"; }; bad() { echo "FAIL: $1"; fail=1; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
BASH_BIN="$(command -v bash)"

# 1. No systemd-run on PATH -> plain exec.
mkdir "$T/empty"
out="$(PATH="$T/empty" "$BASH_BIN" "$ROOT/scripts/batch-run.sh" /bin/echo hi)"
[ "$out" = "hi" ] && ok "fallback runs command without systemd-run" || bad "fallback: got '$out'"

# 2. systemd-run present and working -> used with the batch slice.
mkdir "$T/stub"
cat > "$T/stub/systemd-run" <<S
#!/bin/sh
echo "\$@" >> "$T/calls"
while [ "\$1" != "--" ]; do shift; done; shift; exec "\$@"
S
cat > "$T/stub/systemctl" <<S
#!/bin/sh
echo "systemctl \$*" >> "$T/calls"
S
chmod +x "$T/stub/"*
out="$(PATH="$T/stub:$PATH" "$ROOT/scripts/batch-run.sh" /bin/echo hi)"
[ "$out" = "hi" ] && ok "command output preserved through systemd-run" || bad "wrapped: got '$out'"
grep -q -- '--user --scope --slice=batch.slice' "$T/calls" && ok "uses user scope in batch.slice" || bad "no batch.slice call"
grep -q 'set-property --runtime batch.slice CPUWeight=20 IOWeight=20' "$T/calls" && ok "sets slice weights" || bad "no set-property"

# 3. systemd-run failing (no user manager) -> fallback.
printf '#!/bin/sh\nexit 1\n' > "$T/stub/systemd-run"
out="$(PATH="$T/stub:$PATH" "$ROOT/scripts/batch-run.sh" /bin/echo hi)"
[ "$out" = "hi" ] && ok "falls back when systemd-run fails" || bad "failing systemd-run: got '$out'"

# 4. coordinator-claude.sh and coordinator-agy.sh wiring is opt-in.
grep -q 'SWARM_BATCH_SLICE:-0}" = "1"' "$ROOT/scripts/coordinator-claude.sh" && ok "coordinator-claude wrap gated on SWARM_BATCH_SLICE=1" || bad "claude wrap not gated"
grep -q 'SWARM_BATCH_SLICE:-0}" = "1"' "$ROOT/scripts/coordinator-agy.sh" && ok "coordinator-agy wrap gated on SWARM_BATCH_SLICE=1" || bad "agy wrap not gated"
grep -q 'SWARM_BATCH_SLICE' "$ROOT/.env.example" && ok ".env.example documents the knob" || bad ".env.example missing knob"

# 5. Issue #1216: coordinator-watch chk-<issue> panes wrap the runner in batch-run.sh only when SWARM_BATCH_SLICE=1.
W="$ROOT/scripts/coordinator-watch.sh"
grep -q 'SWARM_BATCH_SLICE:-0}" = "1" \] && \[ -x "\$SCRIPT_DIR/batch-run.sh"' "$W" && ok "watch wrap gated on SWARM_BATCH_SLICE=1" || bad "watch wrap not gated"
grep -q 'runner_cmd=("\$SCRIPT_DIR/batch-run.sh" bash "\$runner_script")' "$W" && ok "watch wraps runner in batch-run.sh" || bad "watch does not wrap runner"
n="$(grep -c 'bash "\$runner_script" 2>/dev/null' "$W" || true)"
[ "$n" = "0" ] && ok "no tmux spawn bypasses runner_cmd" || bad "$n tmux spawns still use bare runner"
[ "$(grep -c '"${runner_cmd\[@\]}" 2>/dev/null' "$W")" = "3" ] && ok "all 3 tmux paths use runner_cmd" || bad "runner_cmd not used in 3 paths"
exit $fail
