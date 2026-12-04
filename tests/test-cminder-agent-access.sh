#!/usr/bin/env bash
# Issue #1116: agents' read-only corpusminder access.
#  - CM_KDEYOGA_* / CM_AGENT_* are in BOTH forward lists (provision-worker.sh
#    PASS_VARS and sandbox.sh WORKER_ENV_OPTS), as names only (no values).
#  - the listener passes --settings enableAllProjectMcpServers to claude, and a
#    real `claude mcp list` with that exact setting no longer shows the
#    committed .mcp.json server as "Pending approval" (skipped without claude).
#  - cminder-smoke.sh: exit 2 on missing vars, 3 on 401, 0 on success, never
#    prints the key (curl stubbed; no network).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0; ok() { echo "PASS: $1"; }; bad() { echo "FAIL: $1"; fail=1; }
VARS="CM_KDEYOGA_URL CM_KDEYOGA_API_KEY CM_AGENT_URL CM_AGENT_API_KEY"

P="$(sed -n '/^    PASS_VARS=(/,/^    )/p' "$ROOT/scripts/provision-worker.sh" | tr ' ' '\n' | sed -E 's/=.*//')"
S="$(sed -n '/^for _v in WORKER_HEADLESS/,/; do$/p' "$ROOT/sandbox.sh" | tr -s ' \;' '\n')"
for v in $VARS; do
  grep -qx "$v" <<<"$P" && ok "$v in provision PASS_VARS" || bad "$v missing from PASS_VARS"
  grep -qx "$v" <<<"$S" && ok "$v in sandbox forward list" || bad "$v missing from sandbox forward list"
  grep -q "^$v=\$" "$ROOT/.env.example" && ok "$v empty in .env.example" || bad "$v not an empty entry in .env.example"
done
! grep -qE '^CM_(KDEYOGA|AGENT)_API_KEY=.+' "$ROOT/.env.example" && ok "no key value in .env.example" || bad "key value in .env.example"

# .mcp.json: server present, env-var references only.
jq -e '.mcpServers["cminder-kdeyoga"] | .type=="http" and .url=="${CM_KDEYOGA_URL}/mcp" and (.headers.Authorization=="Bearer ${CM_KDEYOGA_API_KEY}")' "$ROOT/.mcp.json" >/dev/null \
  && ok ".mcp.json cminder-kdeyoga entry" || bad ".mcp.json entry wrong"

# Listener wiring.
LST="$ROOT/scripts/worker-listener.sh"
[ "$(grep -c '"${MCP_OPTS\[@\]}" --disallowedTools' "$LST")" = 2 ] && ok "both claude launches pass MCP_OPTS" || bad "claude launch lacks MCP_OPTS"
SETTINGS="$(sed -n "s/^WORKER_MCP_SETTINGS='\(.*\)'$/\1/p" "$LST")"
jq -e '.enableAllProjectMcpServers==true' <<<"$SETTINGS" >/dev/null && ok "listener settings enable project MCP servers" || bad "WORKER_MCP_SETTINGS not parseable: $SETTINGS"

# Behavioural: a worker-style claude on a project with .mcp.json lists the server.
if command -v claude >/dev/null 2>&1 && [ "${SKIP_CLAUDE_MCP:-0}" != 1 ]; then
  T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
  printf '%s\n' '{"mcpServers":{"probe-srv":{"type":"http","url":"http://127.0.0.1:9/mcp"}}}' > "$T/.mcp.json"
  plain="$(cd "$T" && timeout 120 claude mcp list 2>&1 | grep 'probe-srv:')"
  with="$(cd "$T" && timeout 120 claude --settings "$SETTINGS" mcp list 2>&1 | grep 'probe-srv:')"
  grep -q 'Pending approval' <<<"$plain" && ok "control: without the setting the server is Pending approval" || bad "control did not show Pending approval: $plain"
  [ -n "$with" ] && ! grep -q 'Pending approval' <<<"$with" && ok "with the listener's setting the server is listed and approved" || bad "server still pending or missing: $with"
else
  echo "SKIP: claude CLI not available (or SKIP_CLAUDE_MCP=1)"
fi

# Smoke script, curl stubbed.
SM="$ROOT/scripts/cminder-smoke.sh"
D="$(mktemp -d)"; trap 'rm -rf "${T:-}" "$D"' EXIT
cat > "$D/curl" <<'STUB'
#!/usr/bin/env bash
# Stub: records argv, answers by URL. Behaviour from STUB_MODE.
echo "$*" >> "$STUB_LOG"
out=""; url=""; while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift;; http*) url="$1";; esac; shift; done
if [ "$STUB_MODE" = 401 ]; then printf '{}' > "$out"; printf 401; exit 0; fi
case "$url" in
  */api/me) printf '{"username":"u","highestRole":"USER","forums":[{"label":"F1"}]}' > "$out" ;;
  *) printf '{"hits":[],"returned":0}' > "$out" ;;
esac
printf 200
STUB
chmod +x "$D/curl"
export STUB_LOG="$D/log" PATH="$D:$PATH"
KEY="sekrit-key-123"
out="$(env -u CM_KDEYOGA_URL -u CM_KDEYOGA_API_KEY -u CM_AGENT_URL -u CM_AGENT_API_KEY "$SM" 2>&1)"; rc=$?
[ "$rc" = 2 ] && ok "missing vars -> exit 2" || bad "missing vars rc=$rc"
out="$(STUB_MODE=200 CM_KDEYOGA_URL=http://x CM_KDEYOGA_API_KEY=$KEY "$SM" 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q '"role":"USER"' <<<"$out" && ok "success -> exit 0, role printed" || bad "success rc=$rc out=$out"
out="$(STUB_MODE=200 CM_AGENT_URL=http://x CM_AGENT_API_KEY=$KEY "$SM" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "CM_AGENT_* fallback works" || bad "CM_AGENT fallback rc=$rc"
out="$(STUB_MODE=401 CM_KDEYOGA_URL=http://x CM_KDEYOGA_API_KEY=$KEY "$SM" 2>&1)"; rc=$?
[ "$rc" = 3 ] && grep -q 'HTTP 401' <<<"$out" && ok "401 -> exit 3 with plain message" || bad "401 rc=$rc out=$out"
grep -q "$KEY" <<<"$out" && bad "key printed in output" || ok "key not in output"
grep -q "$KEY" "$D/log" && bad "key in curl argv" || ok "key not in curl argv"
exit $fail
