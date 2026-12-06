#!/usr/bin/env bash
# Issue #1116: agents' read-only corpusminder access.
#  - the key VALUES never reach provision-worker.sh's tmux window_cmd (argv,
#    visible in `ps`, kept as pane_start_command): CM_* are NOT in PASS_VARS;
#    the real code block is extracted and run, and the generated window_cmd and
#    the mode-600 .swarm/cminder-agent.env are checked. sandbox.sh forwards the
#    names with `-e NAME` and adds the env-file via --env-file.
#  - the listener passes --settings enableAllProjectMcpServers to claude, and a
#    real `claude mcp list` with that exact setting no longer shows the
#    committed .mcp.json server as "Pending approval" (skipped without claude).
#  - cminder-smoke.sh: exit 2 on missing vars, 3 on 401, 0 on success, never
#    prints the key (curl stubbed; no network).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0; ok() { echo "PASS: $1"; }; bad() { echo "FAIL: $1"; fail=1; }
VARS="CM_KDEYOGA_URL CM_KDEYOGA_API_KEY CM_AGENT_URL CM_AGENT_API_KEY"

S="$(sed -n '/^for _v in WORKER_HEADLESS/,/; do$/p' "$ROOT/sandbox.sh" | tr -s ' \;' '\n')"
for v in $VARS; do
  grep -qx "$v" <<<"$S" && ok "$v in sandbox forward list (-e NAME)" || bad "$v missing from sandbox forward list"
  grep -q "^$v=\$" "$ROOT/.env.example" && ok "$v empty in .env.example" || bad "$v not an empty entry in .env.example"
done
grep -q -- '--env-file "$PROJECT_DIR/.swarm/cminder-agent.env"' "$ROOT/sandbox.sh" && ok "sandbox.sh passes cminder-agent.env via --env-file" || bad "sandbox.sh lacks --env-file for cminder-agent.env"

# Run the real window_cmd construction with fake key values.
PV="$(sed -n '/^    # corpusminder access (#1116)/,/^    window_cmd+=" \$(printf .%q. "\$SANDBOX_SH")/p' "$ROOT/scripts/provision-worker.sh" | sed -n '1,/^    window_cmd+=" \$(printf/p')"
PASS="$(sed -n '/^    PASS_VARS=(/,/^    )/p' "$ROOT/scripts/provision-worker.sh")"
if [ -n "$PV" ] && [ -n "$PASS" ]; then
  W="$(mktemp -d)"; mkdir -p "$W/.swarm"
  # shellcheck disable=SC2016
  WC="$(WT="$W" CONTAINER=c SANDBOX_SH=/x/sandbox.sh \
        CM_KDEYOGA_URL=http://lan.example CM_KDEYOGA_API_KEY=kd-secret-111 \
        CM_AGENT_URL=http://pub.example CM_AGENT_API_KEY=ag-secret-222 \
        bash -c "$PASS"$'\n'"$PV"$'\n''printf "%s" "$window_cmd"')"
  [ -n "$WC" ] && ok "window_cmd generated" || bad "window_cmd empty (extraction broke)"
  grep -qE 'kd-secret-111|ag-secret-222' <<<"$WC" && bad "key value in window_cmd (tmux argv)" || ok "key values not in window_cmd"
  grep -qE 'CM_(KDEYOGA|AGENT)_' <<<"$WC" && bad "CM_* names in window_cmd" || ok "no CM_* in window_cmd"
  EF="$W/.swarm/cminder-agent.env"
  [ "$(stat -c %a "$EF" 2>/dev/null)" = 600 ] && ok "env-file mode 600" || bad "env-file mode $(stat -c %a "$EF" 2>/dev/null)"
  [ "$(grep -c '' "$EF")" = 4 ] && grep -qx 'CM_KDEYOGA_API_KEY=kd-secret-111' "$EF" && ok "env-file holds the four values" || bad "env-file content wrong"
  # A newline in a value must not inject a line.
  WT="$W" CONTAINER=c SANDBOX_SH=/x CM_KDEYOGA_URL=http://u CM_KDEYOGA_API_KEY=$'a\nINJECT=1' \
    bash -c "$PASS"$'\n'"$PV" >/dev/null 2>&1
  ! grep -q '^INJECT=' "$EF" && ok "newline value cannot inject a line" || bad "env-file line injection"
  rm -rf "$W"
else
  bad "could not extract provision-worker.sh blocks"
fi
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
# Drain stdin first: the smoke script pipes the header in (-H @-); exiting before it is
# read gives printf SIGPIPE under pipefail (#1136). Key goes to a file, never to STUB_LOG.
cat > "${STUB_LOG}.hdr"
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
mkdir -p "$D/proj" && cd "$D/proj"   # smoke script loads ./.swarm/.env; keep it empty here
KEY="sekrit-key-123"
# Scrub the caller's real CM_* so each case sets exactly the variables it names.
sm() { env -u CM_KDEYOGA_URL -u CM_KDEYOGA_API_KEY -u CM_AGENT_URL -u CM_AGENT_API_KEY "$@"; }
out="$(env -u CM_KDEYOGA_URL -u CM_KDEYOGA_API_KEY -u CM_AGENT_URL -u CM_AGENT_API_KEY "$SM" 2>&1)"; rc=$?
[ "$rc" = 2 ] && ok "missing vars -> exit 2" || bad "missing vars rc=$rc"
out="$(sm STUB_MODE=200 CM_KDEYOGA_URL=http://x CM_KDEYOGA_API_KEY=$KEY "$SM" 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q '"role":"USER"' <<<"$out" && ok "success -> exit 0, role printed" || bad "success rc=$rc out=$out"
out="$(sm STUB_MODE=200 CM_AGENT_URL=http://x CM_AGENT_API_KEY=$KEY "$SM" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "CM_AGENT_* fallback works" || bad "CM_AGENT fallback rc=$rc out=$out"
out="$(sm STUB_MODE=200 CM_KDEYOGA_URL=http://x CM_AGENT_API_KEY=$KEY "$SM" 2>&1)"; rc=$?
[ "$rc" = 2 ] && ok "half-set KDEYOGA pair is not completed from CM_AGENT_* -> exit 2" || bad "mixed pair rc=$rc out=$out"
out="$(sm STUB_MODE=200 CM_AGENT_URL=http://x CM_AGENT_API_KEY=$KEY "$SM" 2>&1)"
grep -q 'reads only CM_KDEYOGA' <<<"$out" && ok "CM_AGENT_* run warns .mcp.json reads only CM_KDEYOGA_*" || bad "no CM_AGENT note"
out="$(sm STUB_MODE=401 CM_KDEYOGA_URL=http://x CM_KDEYOGA_API_KEY=$KEY "$SM" 2>&1)"; rc=$?
[ "$rc" = 3 ] && grep -q 'HTTP 401' <<<"$out" && ok "401 -> exit 3 with plain message" || bad "401 rc=$rc out=$out"
grep -q "$KEY" <<<"$out" && bad "key printed in output" || ok "key not in output"
grep -q "$KEY" "$D/log" && bad "key in curl argv" || ok "key not in curl argv"
exit $fail
