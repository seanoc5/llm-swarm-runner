#!/usr/bin/env bash
#
# cminder-parts.sh — push a PR body's structured parts to corpusminder (issue #1195,
# runner side of #1066 R2; endpoint: corpusminder-spring docs/api/swarm-integration.md §13).
#
#   cminder-parts.sh sync <pr-number> [--body-file PATH] [--title TITLE] [--url URL]
#                         [--repo REPO] [--prefix PREFIX] [--project DIR]
#
# Extracts from the PR body, in order:
#   - "Decide" table rows (a #### / ### heading starting "Decide")   -> partKind decision
#   - bullet/numbered items under "## Follow-up suggestions"          -> partKind follow-up
#   - "- [ ]" / "- [x]" items under "## Test plan" / "## Acceptance*" -> partKind check
# and upserts them with
#   PUT $CMINDER_URL/api/v1/forums/$CMINDER_FORUM_ID/github-parts/<repo>/<number>
# <repo> is the repository name WITHOUT the owner. No letter is sent: corpusminder
# matches active parts by text and keeps their letters stable.
#
# Opt-in and fail-open: exits 0 without any network call unless
# NEEDS_YOU_BACKEND=corpusminder and CMINDER_URL / CMINDER_API_KEY / CMINDER_FORUM_ID
# are set; also exits 0 when the body has no parts or the PUT fails (warning on stderr).
# Without --body-file/--title/--url/--repo the values come from `gh pr view`.
# Knobs: CMINDER_PARTS_TIMEOUT_SECS (5), CMINDER_PARTS_PREFIX (default prefix).
# Exit 2 only for usage errors.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAX_PARTS=60
MAX_TEXT=500
die() { echo "cminder-parts: $*" >&2; exit 2; }
warn() { echo "cminder-parts: $*" >&2; }

usage="usage: cminder-parts.sh sync <pr-number> [--body-file PATH] [--title TITLE] [--url URL] [--repo REPO] [--prefix PREFIX] [--project DIR]"
cmd="${1:-}"
[ "$cmd" = sync ] || die "$usage"
shift
pr="${1:-}"
[[ "$pr" =~ ^[0-9]+$ ]] || die "$usage"
shift
body_file="" title="" url="" repo="" prefix="${CMINDER_PARTS_PREFIX:-}"
project="${CLAUDE_PROJECT_DIR:-$PWD}"
while [ $# -gt 0 ]; do
    [ $# -ge 2 ] || die "missing value for $1"
    case "$1" in
        --body-file) body_file="$2" ;;
        --title) title="$2" ;;
        --url) url="$2" ;;
        --repo) repo="$2" ;;
        --prefix) prefix="$2" ;;
        --project) project="$2" ;;
        *) die "unknown argument $1" ;;
    esac
    shift 2
done
project="$(cd "$project" 2>/dev/null && pwd)" || die "no such project $project"

# shellcheck source=scripts/_cminder-auth.sh
. "$SELF_DIR/_cminder-auth.sh"
# shellcheck source=scripts/_load-env.sh
. "$SELF_DIR/_load-env.sh" "$project"

# Gate: the default path makes no gh call and no network call.
[ "${NEEDS_YOU_BACKEND:-file}" = corpusminder ] || exit 0
[ -n "${CMINDER_URL:-}" ] && [ -n "${CMINDER_API_KEY:-}" ] && [ -n "${CMINDER_FORUM_ID:-}" ] || exit 0
command -v jq >/dev/null 2>&1 || { warn "jq is needed"; exit 0; }

if [ -n "$body_file" ]; then
    [ -r "$body_file" ] || { warn "cannot read $body_file"; exit 0; }
    body="$(cat "$body_file")"
else
    body="$(gh pr view "$pr" --json body --jq .body 2>/dev/null)" || { warn "gh pr view $pr failed"; exit 0; }
fi
if [ -z "$title" ] || [ -z "$url" ]; then
    meta="$(gh pr view "$pr" --json title,url 2>/dev/null || true)"
    [ -n "$title" ] || title="$(jq -r '.title // ""' <<<"$meta" 2>/dev/null || true)"
    [ -n "$url" ] || url="$(jq -r '.url // ""' <<<"$meta" 2>/dev/null || true)"
fi
if [ -z "$repo" ] && [[ "$url" =~ ^https://[^/]+/[^/]+/([^/]+)/pull/ ]]; then
    repo="${BASH_REMATCH[1]}"
fi
[ -n "$repo" ] || repo="$(gh repo view --json name --jq .name 2>/dev/null || true)"
repo="${repo##*/}"   # owner/repo -> repo
[[ "$repo" =~ ^[A-Za-z0-9._-]+$ ]] || { warn "no usable repo name (got '$repo')"; exit 0; }
[[ "$prefix" =~ ^[a-z]{0,6}$ ]] || prefix=""

# Parse: emits "<kind><TAB><text>" lines. Fenced code is skipped.
parse_parts() {
    awk -v maxtext="$MAX_TEXT" '
    function clean(s) {
        gsub(/\r/, "", s)
        gsub(/<[^>]*>/, "", s)
        gsub(/\*\*|__|`/, "", s)
        gsub(/[ \t]+/, " ", s)
        sub(/^ /, "", s); sub(/ $/, "", s)
        if (length(s) > maxtext) s = substr(s, 1, maxtext)
        return s
    }
    function emit(kind, s) { s = clean(s); if (s != "") print kind "\t" s }
    function flush_item() { if (item != "") emit("follow-up", item); item = "" }
    BEGIN { sec = ""; item = ""; fence = 0; hdr = 0 }
    /^[ \t]*(```|~~~)/ { fence = !fence; next }
    fence { next }
    /^#{1,6}[ \t]/ {
        flush_item()
        h = tolower($0); sub(/^#+[ \t]+/, "", h)
        hdr = 0
        if (h ~ /^decide/) sec = "decide"
        else if (h ~ /^follow-up suggestions/) sec = "followup"
        else if (h ~ /^(test plan|acceptance)/) sec = "check"
        else sec = ""
        next
    }
    sec == "decide" && /^[ \t]*\|/ {
        line = $0
        if (line ~ /^[ \t]*\|[ \t:|-]+$/) { next }          # separator row
        if (!hdr) { hdr = 1; next }                         # header row
        sub(/^[ \t]*\|/, "", line); sub(/\|[ \t]*$/, "", line)
        n = split(line, c, "|")
        out = ""
        for (i = 1; i <= n; i++) { t = clean(c[i]); if (t != "") out = out (out == "" ? "" : " — ") t }
        if (out != "") print "decision\t" out
        next
    }
    sec == "followup" {
        if ($0 ~ /^[ \t]*([-*+]|[0-9]+[.)])[ \t]+/) {
            flush_item(); line = $0
            sub(/^[ \t]*([-*+]|[0-9]+[.)])[ \t]+/, "", line); item = line
        } else if ($0 ~ /^[ \t]*$/) { flush_item() }
        else if (item != "") { item = item " " $0 }
        next
    }
    sec == "check" && /^[ \t]*[-*+][ \t]+\[[ xX]\]/ {
        line = $0
        sub(/^[ \t]*[-*+][ \t]+\[[ xX]\][ \t]*/, "", line)
        emit("check", line)
        next
    }
    END { flush_item() }
    ' <<<"$body"
}

parts_json="$(parse_parts \
    | jq -R -s -c --argjson max "$MAX_PARTS" 'split("\n") | map(select(length > 0) | split("\t") | {text: (.[1:] | join("\t")), partKind: .[0]}) | map(select(.text != "")) | .[:$max]')" \
    || { warn "could not build parts"; exit 0; }
[ -n "$parts_json" ] && [ "$(jq 'length' <<<"$parts_json")" -gt 0 ] || exit 0

tmp="$(mktemp -t cminder-parts-XXXXXX)" || exit 0
trap 'rm -f "$tmp"' EXIT
jq -n -c --arg prefix "$prefix" --arg title "$title" --arg url "$url" --argjson parts "$parts_json" \
    '{prefix: $prefix, title: $title, url: $url, parts: $parts}' > "$tmp" || { warn "could not build body"; exit 0; }

endpoint="${CMINDER_URL%/}/api/v1/forums/$CMINDER_FORUM_ID/github-parts/$repo/$pr"
code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time "${CMINDER_PARTS_TIMEOUT_SECS:-5}" \
    -X PUT -H 'Content-Type: application/json' -K <(cminder_auth_config) \
    --data-binary "@$tmp" "$endpoint" 2>/dev/null)" || code="000"
case "$code" in
    2??) ;;
    *) warn "PUT github-parts/$repo/$pr returned HTTP $code (ignored)" ;;
esac
exit 0
