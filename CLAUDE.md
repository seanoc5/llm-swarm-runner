# llm-swarm-runner

## corpusminder (read-only agent access)

Before guessing about this app's own docs, design decisions or the related corpora, look them up in corpusminder.

- Needs `CM_KDEYOGA_URL` and `CM_KDEYOGA_API_KEY` in the environment (`CM_AGENT_*` is the same pair under host-free names, but the committed `.mcp.json` reads only `CM_KDEYOGA_*`; the REST fallback works with either pair). The key is read-only: never print, commit or paste it.
- MCP server `cminder-kdeyoga` (from `.mcp.json`): call `whoami` first, then `search` (mode=BOTH, includePassages=true), then `get_document`. Cite results by contentId.
- REST fallback: `curl -H "Authorization: Bearer $CM_KDEYOGA_API_KEY" "$CM_KDEYOGA_URL/api/v1/search?q=..."`.
- Check access with `scripts/cminder-smoke.sh`. This is separate from the runner's own `CMINDER_*` swarm-events key.
