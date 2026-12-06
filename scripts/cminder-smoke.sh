#!/usr/bin/env bash
#
# cminder-smoke.sh — check that the agents' corpusminder access works (#1116).
#
# Calls GET $URL/api/me and one REST search with the read-only key, prints who
# the key is and how many hits the search returned, exits 0 on success.
# Never prints the key. Exit codes: 0 ok, 2 missing variable, 3 HTTP 401/403
# (bad or revoked key), 4 any other failure (network, non-2xx, bad JSON).
#
# Variables: CM_KDEYOGA_URL + CM_KDEYOGA_API_KEY (the pair the committed
# .mcp.json reads), else CM_AGENT_URL + CM_AGENT_API_KEY (host-free names).
# URL and key must come from the SAME pair: a half-set CM_KDEYOGA pair is an
# error, never completed from CM_AGENT_*. The CM_AGENT_* pair checks the REST
# API only; .mcp.json does not read it, so the MCP server stays unconnected
# until the repo's .mcp.json references those names (a note says so).
# Not the runner's CMINDER_* key.
set -uo pipefail

# Pick up CM_* from <cwd>/.swarm/.env when run from a host checkout (the shell
# env wins; inside a worker container the values already arrive as env).
# shellcheck source=scripts/_load-env.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_load-env.sh" "$PWD"

k_url="${CM_KDEYOGA_URL:-}"; k_key="${CM_KDEYOGA_API_KEY:-}"
a_url="${CM_AGENT_URL:-}";   a_key="${CM_AGENT_API_KEY:-}"
usage="set CM_KDEYOGA_URL and CM_KDEYOGA_API_KEY (or CM_AGENT_URL and CM_AGENT_API_KEY)"

if [ -n "$k_url" ] || [ -n "$k_key" ]; then
    if [ -z "$k_url" ] || [ -z "$k_key" ]; then
        echo "cminder-smoke: only one of CM_KDEYOGA_URL / CM_KDEYOGA_API_KEY is set; $usage" >&2
        exit 2
    fi
    url="$k_url"; key="$k_key"
elif [ -n "$a_url" ] || [ -n "$a_key" ]; then
    if [ -z "$a_url" ] || [ -z "$a_key" ]; then
        echo "cminder-smoke: only one of CM_AGENT_URL / CM_AGENT_API_KEY is set; $usage" >&2
        exit 2
    fi
    url="$a_url"; key="$a_key"
    echo "cminder-smoke: note: using CM_AGENT_*; the committed .mcp.json reads only CM_KDEYOGA_*, so the MCP server will report missing variables" >&2
else
    echo "cminder-smoke: $usage" >&2
    exit 2
fi
url="${url%/}"
command -v jq >/dev/null 2>&1 || { echo "cminder-smoke: jq is required" >&2; exit 4; }

body="$(mktemp)"; trap 'rm -f "$body"' EXIT

# get <path> [curl args]: sets $code, leaves the body in $body. The key goes in
# a header read from stdin (-H @-), so it never appears in argv.
get() {
    local path="$1"; shift
    code="$(printf 'Authorization: Bearer %s\n' "$key" |
        curl -sS --max-time 30 -o "$body" -w '%{http_code}' -H @- "$@" "$url$path" 2>/dev/null)" || code="000"
}

check() { # check <what>
    case "$code" in
        2??) return 0 ;;
        401|403) echo "cminder-smoke: $1 returned HTTP $code: the API key is wrong, revoked or lacks access" >&2; exit 3 ;;
        000) echo "cminder-smoke: $1 could not reach the server (network, DNS or timeout)" >&2; exit 4 ;;
        *) echo "cminder-smoke: $1 returned HTTP $code" >&2; exit 4 ;;
    esac
}

get /api/me;  check "/api/me"
jq -e . "$body" >/dev/null 2>&1 || { echo "cminder-smoke: /api/me did not return JSON" >&2; exit 4; }
echo "me: $(jq -c '{username, role: .highestRole}' "$body")"
echo "forums: $(jq -r '[.forums[]?.label] | join(", ")' "$body")"

get /api/v1/search -G --data-urlencode "q=swarm"; check "search"
jq -e . "$body" >/dev/null 2>&1 || { echo "cminder-smoke: search did not return JSON" >&2; exit 4; }
echo "search: ok ($(jq -r '.returned // (.hits // [] | length)' "$body") hits returned for \"swarm\")"
