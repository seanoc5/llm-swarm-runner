#!/usr/bin/env bash
# _cminder-item.sh — the one place that talks to /api/items/<id> (issue #1212). Source it after
# _cminder-auth.sh. Callers: needs-you.sh (done, verify) and cminder-answers.sh (answers, status).
#
# Why: a corpusminder item id is only meaningful on the server that issued it. After the
# 2026-12-16 server move, an entry's old cm_id names a different project's item on the new
# server, and `done` closed three of someone else's open items. So nothing may write to, or
# believe anything read from, /api/items/<cm_id> until cm_item_check says the item is ours.
#
# An item is ours when GET returns fields.swarm == this project's swarm name AND fields.item ==
# the entry's label (the same two values `needs-you.sh add` sends).

# cm_api <METHOD> <path> [json-body]: prints the response body, returns non-zero on any
# failure (--fail: an HTTP error status is a failure). Callers warn and carry on.
cm_api() {
    local method="$1" path="$2" body="${3-}"
    [ -n "${CMINDER_URL:-}" ] && [ -n "${CMINDER_API_KEY:-}" ] \
        || { echo "CMINDER_URL and CMINDER_API_KEY are needed" >&2; return 1; }
    local args=(-sS --fail --max-time "${CMINDER_TIMEOUT_SECS:-15}" -X "$method"
        -H "Accept: application/json")
    [ -z "$body" ] || args+=(-H "Content-Type: application/json" --data-binary "$body")
    curl -K <(cminder_auth_config) "${args[@]}" "${CMINDER_URL%/}$path"
}

# cm_item_check <cmid> <label> <swarm>: GETs the item and sets
#   cm_item_state  ours | notours | missing | unreadable
#     ours       the item's fields.swarm and fields.item match (the only state that allows a write)
#     notours    readable, but it belongs to something else (or carries no usable fields)
#     missing    HTTP 404: no such item on this server
#     unreadable any other failure (network, 5xx, 401, a reply that is not an item): says nothing
#                about ownership, so callers neither write nor refile
#   cm_item_cur    the item JSON when it was readable
#   cm_item_desc   what the item really is, for warnings
# Returns 0 only for "ours".
cm_item_check() {
    local id="$1" label="$2" swarm="$3" errf rc=0
    cm_item_state=unreadable; cm_item_cur=""; cm_item_desc=""
    [[ "$id" =~ ^[0-9]+$ ]] || { cm_item_desc="id '$id' is not a number"; return 1; }
    errf="$(mktemp -t cm-item-err.XXXXXX)" || return 1
    cm_item_cur="$(cm_api GET "/api/items/$id" 2>"$errf")" || rc=$?
    if [ "$rc" -ne 0 ]; then
        cm_item_cur=""
        if grep -q 'error: 404' "$errf"; then
            cm_item_state=missing; cm_item_desc="no such item (404)"
        else
            cm_item_desc="read failed ($(tr '\n' ' ' <"$errf" | cut -c1-120))"
        fi
        rm -f "$errf"; return 1
    fi
    rm -f "$errf"
    if ! jq -e 'type == "object"' <<<"$cm_item_cur" >/dev/null 2>&1; then
        cm_item_cur=""; cm_item_desc="the reply was not an item"; return 1
    fi
    cm_item_desc="$(jq -r '(.fields | objects) as $f
        | "\"" + (.label // "untitled" | tostring) + "\" (swarm " + ($f.swarm // "?" | tostring) + ", item " + ($f.item // "?" | tostring) + ")"' <<<"$cm_item_cur" 2>/dev/null)" \
        || cm_item_desc="an item we cannot describe"
    if jq -e --arg s "$swarm" --arg l "$label" '(.fields | type) == "object" and .fields.swarm == $s and .fields.item == $l' <<<"$cm_item_cur" >/dev/null 2>&1; then
        cm_item_state=ours; return 0
    fi
    cm_item_state=notours; return 1
}
