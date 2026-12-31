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
#   - unticked "- [ ]" items under "## Test plan" / "## Acceptance*"  -> partKind check
#     Ticked "- [x]" items are NOT sent (a part has no "done" state, so a sent tick would
#     show on the desk as an open to-do). The PUT body is the full list: when a box is
#     ticked later the next sync leaves it out and corpusminder supersedes it.
#     (This deliberately replaces the issue's "- [ ] / - [x]" line.)
#   - a bullet indented 2+ spaces under an open follow-up item belongs to that item's text.
# and upserts them with
#   PUT $CMINDER_URL/api/v1/forums/$CMINDER_FORUM_ID/github-parts/<repo>/<number>
# If the body has no parts left, the script GETs the same path and, only when at least one
# part is still active there, PUTs an empty parts list so corpusminder supersedes them; a
# 404/failed GET or nothing active means no call (a PR that never had parts gets no item).
# <repo> is the repository name WITHOUT the owner. No letter is sent: corpusminder
# matches active parts by text and keeps their letters stable.
#
# Comment markers: fences are checked first, a `<!--` inside backticks is ignored, and a
# comment still open at the end of the body skips the sync (warning, no PUT).
#
# Opt-in and fail-open: exits 0 without any network call unless
# NEEDS_YOU_BACKEND=corpusminder and CMINDER_URL / CMINDER_API_KEY / CMINDER_FORUM_ID
# are set; also exits 0 when the body has no parts or the PUT fails (warning on stderr).
# Without --body-file/--title/--url/--repo the values come from `gh pr view`.
# A worker container has no corpusminder settings, so a ready run inside a container skips
# the sync; the host's ready sweep (pr-ready.sh once CI is green) is what sends it.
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
        gsub(/<!--[^>]*-->/, "", s)
        gsub(/<\/?(details|summary|sub|br|a|b|i|code|p)([ \t\/][^>]*)?>/, "", s)
        gsub(/\*\*|__|`/, "", s)
        gsub(/[ \t]+/, " ", s)
        sub(/^ /, "", s); sub(/ $/, "", s)
        if (length(s) > maxtext) s = substr(s, 1, maxtext)
        return s
    }
    function emit(kind, s) { s = clean(s); if (s != "") print kind "\t" s }
    function flush_item() { if (item != "") emit("follow-up", item); item = "" }
    BEGIN { sec = ""; item = ""; fence = 0; hdr = 0; cmt = 0; base = 0 }
    function indent_of(l,   t) { t = l; sub(/[^ \t].*$/, "", t); gsub(/\t/, "    ", t); return length(t) }
    # Blank out `inline code` spans (same length) so a marker inside them is ignored.
    function mask(s,   o, t) {
        o = ""
        while (match(s, /`[^`]*`/)) {
            t = substr(s, RSTART, RLENGTH); gsub(/./, "x", t)
            o = o substr(s, 1, RSTART - 1) t; s = substr(s, RSTART + RLENGTH)
        }
        return o s
    }
    # Fences win: nothing inside a fenced block opens or closes a comment. A fence line
    # inside a real comment is skipped by the comment rule (it never toggles the fence).
    !fence && cmt { if ($0 ~ /-->/) { sub(/^.*-->/, ""); cmt = 0 } else next }
    /^[ \t]*(```|~~~)/ { fence = !fence; next }
    fence { next }
    { m = mask($0); i = index(m, "<!--")
      if (i && index(substr(m, i + 4), "-->") == 0) { $0 = substr($0, 1, i - 1); cmt = 1 } }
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
            ind = indent_of($0); line = $0
            sub(/^[ \t]*([-*+]|[0-9]+[.)])[ \t]+/, "", line)
            if (item != "" && ind >= base + 2) { item = item " " line }   # nested bullet
            else { flush_item(); item = line; base = ind }
        } else if ($0 ~ /^[ \t]*$/) { flush_item() }
        else if (item != "") { item = item " " $0 }
        next
    }
    sec == "check" && /^[ \t]*[-*+][ \t]+\[ \]/ {
        line = $0
        sub(/^[ \t]*[-*+][ \t]+\[ \][ \t]*/, "", line)
        emit("check", line)
        next
    }
    END { flush_item(); if (cmt) print "unclosed-comment\t" }
    ' <<<"$body"
}

parsed="$(parse_parts)"
# A comment still open at the end means the parse cannot be trusted: no PUT (an empty
# list would supersede parts that are still open).
case $'\n'"$parsed" in
    *$'\n'unclosed-comment$'\t'*) warn "unclosed <!-- in PR body; skipping sync"; exit 0 ;;
esac
parts_json="$(printf '%s\n' "$parsed" \
    | jq -R -s -c --argjson max "$MAX_PARTS" 'split("\n") | map(select(length > 0) | split("\t") | {text: (.[1:] | join("\t")), partKind: .[0]}) | map(select(.text != "")) | .[:$max]')" \
    || { warn "could not build parts"; exit 0; }
[ -n "$parts_json" ] || exit 0

tmp="$(mktemp -t cminder-parts-XXXXXX)" || exit 0
view="$(mktemp -t cminder-parts-view-XXXXXX)" || exit 0
trap 'rm -f "$tmp" "$view"' EXIT
endpoint="${CMINDER_URL%/}/api/v1/forums/$CMINDER_FORUM_ID/github-parts/$repo/$pr"

if [ "$(jq 'length' <<<"$parts_json")" -eq 0 ]; then
    # No parts left: only clear what corpusminder still shows as active.
    gcode="$(curl -sS -o "$view" -w '%{http_code}' --max-time "${CMINDER_PARTS_TIMEOUT_SECS:-5}" \
        -K <(cminder_auth_config) "$endpoint" 2>/dev/null)" || gcode="000"
    case "$gcode" in 2??) ;; *) exit 0 ;; esac
    n_active="$(jq '[.parts[]? | select(.state == "active")] | length' "$view" 2>/dev/null || true)"
    [ "${n_active:-0}" -gt 0 ] || exit 0
fi
jq -n -c --arg prefix "$prefix" --arg title "$title" --arg url "$url" --argjson parts "$parts_json" \
    '{prefix: $prefix, title: $title, url: $url, parts: $parts}' > "$tmp" || { warn "could not build body"; exit 0; }

code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time "${CMINDER_PARTS_TIMEOUT_SECS:-5}" \
    -X PUT -H 'Content-Type: application/json' -K <(cminder_auth_config) \
    --data-binary "@$tmp" "$endpoint" 2>/dev/null)" || code="000"
case "$code" in
    2??) ;;
    *) warn "PUT github-parts/$repo/$pr returned HTTP $code (ignored)" ;;
esac
exit 0
