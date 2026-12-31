# shellcheck shell=bash
# _gh-cache-guard.sh — evict poisoned ~/.cache/gh entries carrying stale GraphQL
# RATE_LIMIT errors.
#
# Background: gh CLI caches GraphQL schema introspection responses (such as
# SearchType_enumValues used by `gh pr list --search` and `gh issue list --search`)
# for 24h (`X-Gh-Cache-Ttl: 24h0m0s`). Because GitHub returns HTTP 200 OK with a
# JSON `errors` array (`type: RATE_LIMIT`, `code: graphql_rate_limit`) when GraphQL
# quota hits zero, gh caches that error on disk for a full 24 hours — long after
# `X-Ratelimit-Reset` has passed. Every subsequent `--search` call then fails
# locally in <1ms with "API rate limit already exceeded" even when quota is full.
#
# Usage (sourced by coordinator-watch.sh):
#   gh_cache_evict_poisoned_ratelimit [trigger] [now_epoch]
#     Returns 0 if >=1 stale poisoned cache file was removed, 1 otherwise.
#
# Env knobs:
#   GH_CACHE_GUARD=1               Set 0 to disable.
#   GH_CACHE_GUARD_MIN_SECS=60     Minimum seconds between scans (bypassed for
#                                  trigger=startup).
#   GH_CACHE_DIR                   Override gh's cache dir (default:
#                                  ${XDG_CACHE_HOME:-$HOME/.cache}/gh).

GH_CACHE_GUARD="${GH_CACHE_GUARD:-1}"
GH_CACHE_GUARD_MIN_SECS="${GH_CACHE_GUARD_MIN_SECS:-60}"
_GH_CACHE_GUARD_LAST_SCAN=0

gh_cache_dir() {
    if [ -n "${GH_CACHE_DIR:-}" ]; then
        printf '%s' "$GH_CACHE_DIR"
    else
        printf '%s/gh' "${XDG_CACHE_HOME:-$HOME/.cache}"
    fi
}

gh_cache_evict_poisoned_ratelimit() {
    [ "${GH_CACHE_GUARD:-1}" = "1" ] || return 1
    local trigger="${1:-poll_error}"
    local now="${2:-$(date +%s)}"
    local cache_dir
    cache_dir="$(gh_cache_dir)"
    [ -d "$cache_dir" ] || return 1

    if [ "$trigger" != "startup" ] && [ "${GH_CACHE_GUARD_MIN_SECS:-60}" -gt 0 ]; then
        if [ $((now - _GH_CACHE_GUARD_LAST_SCAN)) -lt "$GH_CACHE_GUARD_MIN_SECS" ]; then
            return 1
        fi
    fi
    _GH_CACHE_GUARD_LAST_SCAN="$now"

    local evicted=0 kept=0 f reset
    while IFS= read -r -d '' f; do
        if [ ! -f "$f" ] || [ -L "$f" ]; then continue; fi
        reset="$(grep -a -i -m1 -oE 'X-Ratelimit-Reset:[[:space:]]*[0-9]+' "$f" 2>/dev/null \
            | grep -oE '[0-9]+' || true)"
        if [[ "$reset" =~ ^[0-9]+$ ]] && [ "$now" -lt "$reset" ]; then
            kept=$((kept + 1))
            continue
        fi
        if rm -f "$f" 2>/dev/null; then
            evicted=$((evicted + 1))
        fi
    done < <(grep -rlaZ -E '"code"[[:space:]]*:[[:space:]]*"graphql_rate_limit"|"type"[[:space:]]*:[[:space:]]*"RATE_LIMIT(ED)?"' "$cache_dir" 2>/dev/null || true)

    if [ "$evicted" -gt 0 ]; then
        if declare -F log_event >/dev/null 2>&1; then
            log_event gh_cache.evicted "count=$evicted kept=$kept trigger=$trigger"
        fi
        return 0
    fi
    return 1
}
