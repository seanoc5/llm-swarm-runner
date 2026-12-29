# shellcheck shell=bash
# _github-source.sh — sourced by coordinator-watch.sh (issue #1210).
#
# GITHUB_SOURCE=gh|cminder picks where the watcher's READ-ONLY PR/issue/CI polls
# get their data. `gh` (default) calls GitHub directly. `cminder` reads
# corpusminder's central mirror (GET /api/v1/swarm/github-refs), so ten swarms
# share one GitHub sync instead of each burning GraphQL points. cminder always
# falls back to gh for that pass when the mirror is unconfigured, unreachable,
# HTTP-error, sync-disabled, never-synced or older than
# GITHUB_CMINDER_MAX_STALE_SECS. Mutations (comments, statuses, labels, merges)
# stay on gh: the mirror is read-only.
#
# Needs from the caller: PROJECT_DIR, log_event; CMINDER_URL + CMINDER_API_KEY
# for cminder mode. Reuses _cminder-auth.sh so the key never lands in argv.

# shellcheck source=scripts/_cminder-auth.sh
. "$(dirname "${BASH_SOURCE[0]}")/_cminder-auth.sh"

GITHUB_SOURCE="${GITHUB_SOURCE:-gh}"
GITHUB_CMINDER_MAX_STALE_SECS="${GITHUB_CMINDER_MAX_STALE_SECS:-300}"
GITHUB_SOURCE_LOG_SECS="${GITHUB_SOURCE_LOG_SECS:-600}"
GITHUB_SOURCE_TIMEOUT_SECS="${GITHUB_SOURCE_TIMEOUT_SECS:-15}"

# github_source_is_cminder: true when this watcher is asked to read the mirror.
github_source_is_cminder() {
    case "${GITHUB_SOURCE:-gh}" in cminder|cminder-fallback) return 0 ;; esac
    return 1
}

# github_source_repo: owner/name of PROJECT_DIR's origin, lower-cased, without
# a gh call. GITHUB_SOURCE_REPO overrides (forks, odd remotes).
github_source_repo() {
    local r="${GITHUB_SOURCE_REPO:-}" url
    if [ -z "$r" ]; then
        url="$(git -C "$PROJECT_DIR" remote get-url origin 2>/dev/null)" || return 1
        r="$(printf '%s' "$url" | sed -E 's#^(git@|ssh://git@|https?://)[^/:]+[/:]##; s#\.git$##; s#/+$##')"
    fi
    [[ "$r" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
    printf '%s' "${r,,}"
}

# github_source_note <hit|fallback> <detail>: rate-limited event log.
# One github_source.hit line per GITHUB_SOURCE_LOG_SECS carrying the number of
# mirror reads since the last line (= gh calls saved, for gh-cost-report.sh);
# a fallback logs when its reason changes, or once per interval. State lives in
# files because callers run in $(...) subshells.
github_source_note() {
    local kind="$1" detail="${2:-}" dir f now last=0 n=0 lastkey=""
    dir="${PROJECT_DIR:-.}/.swarm/github-source-state"
    mkdir -p "$dir" 2>/dev/null || return 0
    now="$(date +%s)"
    f="$dir/$kind"
    if [ "$kind" = fallback ]; then
        local key="${detail%% *}"
        { IFS=$'\t' read -r last n lastkey; } 2>/dev/null < "$f" || true
        [[ "$last" =~ ^[0-9]+$ ]] || last=0
        [[ "$n" =~ ^[0-9]+$ ]] || n=0
        n=$((n + 1))
        if [ "$lastkey" != "$key" ] || [ $((now - last)) -ge "$GITHUB_SOURCE_LOG_SECS" ]; then
            log_event github_source.fallback "$detail count=$n"
            printf '%s\t0\t%s\n' "$now" "$key" > "$f" 2>/dev/null || true
        else
            printf '%s\t%s\t%s\n' "$last" "$n" "$lastkey" > "$f" 2>/dev/null || true
        fi
        return 0
    fi
    { IFS=$'\t' read -r last n _; } 2>/dev/null < "$f" || true
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    n=$((n + 1))
    if [ "$last" -eq 0 ]; then last="$now"; fi
    if [ $((now - last)) -ge "$GITHUB_SOURCE_LOG_SECS" ]; then
        log_event github_source.hit "reads=$n since_secs=$((now - last)) $detail"
        printf '%s\t0\t-\n' "$now" > "$f" 2>/dev/null || true
    else
        printf '%s\t%s\t-\n' "$last" "$n" > "$f" 2>/dev/null || true
    fi
}

# github_refs_fetch <kind PR|ISSUE> <state OPEN|CLOSED|MERGED|ALL> [limit] [updatedSince]
# Prints the full response JSON and returns 0 when the mirror is fresh. Returns
# 1 (after logging github_source.fallback reason=...) when the caller must use
# gh instead. Prints nothing on failure.
github_refs_fetch() {
    local kind="$1" state="$2" limit="${3:-200}" since="${4:-}"
    local repo url code body rc=0 enabled last_ok stale
    if [ -z "${CMINDER_URL:-}" ] || [ -z "${CMINDER_API_KEY:-}" ]; then
        github_source_note fallback "reason=no_config"; return 1
    fi
    repo="$(github_source_repo)" || { github_source_note fallback "reason=no_repo"; return 1; }
    url="${CMINDER_URL%/}/api/v1/swarm/github-refs?repo=$repo&kind=$kind&state=$state&limit=$limit"
    [ -z "$since" ] || url="$url&updatedSince=$since"
    body="$(mktemp -t github-refs.XXXXXX)" || { github_source_note fallback "reason=tmpfile"; return 1; }
    code="$(curl -sS --max-time "$GITHUB_SOURCE_TIMEOUT_SECS" -o "$body" -w '%{http_code}' \
            -K <(cminder_auth_config) "$url" 2>/dev/null)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        rm -f "$body"; github_source_note fallback "reason=unreachable rc=$rc"; return 1
    fi
    if [ "$code" != 200 ]; then
        rm -f "$body"; github_source_note fallback "reason=http_$code"; return 1
    fi
    if ! jq -e '(.refs | type) == "array" and (.sync | type) == "object"' "$body" >/dev/null 2>&1; then
        rm -f "$body"; github_source_note fallback "reason=bad_json"; return 1
    fi
    enabled="$(jq -r '.sync.enabled // false' "$body")"
    last_ok="$(jq -r '.sync.lastOkAt // ""' "$body")"
    stale="$(jq -r '.sync.staleSeconds // ""' "$body")"
    if [ "$enabled" != true ]; then
        rm -f "$body"; github_source_note fallback "reason=sync_disabled"; return 1
    fi
    if [ -z "$last_ok" ]; then
        rm -f "$body"; github_source_note fallback "reason=never_synced"; return 1
    fi
    if ! [[ "$stale" =~ ^[0-9]+$ ]] || [ "$stale" -gt "$GITHUB_CMINDER_MAX_STALE_SECS" ]; then
        rm -f "$body"; github_source_note fallback "reason=stale stale_secs=${stale:-unknown} max=$GITHUB_CMINDER_MAX_STALE_SECS"; return 1
    fi
    cat "$body"; rm -f "$body"
    github_source_note hit "kind=$kind state=$state"
    return 0
}

# github_ci_map: jq fragment mapping the mirror's ciStatus to pass|fail|pending|none.
# shellcheck disable=SC2034  # used by coordinator-watch.sh
GITHUB_CI_MAP_JQ='def ci: ((.ciStatus // "") | ascii_upcase) as $s
    | if $s == "SUCCESS" then "pass"
      elif $s == "FAILURE" or $s == "ERROR" then "fail"
      elif $s == "PENDING" or $s == "EXPECTED" then "pending"
      else "none" end;'
