#!/usr/bin/env bash
# test-cminder-parts.sh — issue #1195: scripts/cminder-parts.sh parses a PR body into
# parts and PUTs them to corpusminder's github-parts endpoint. curl is a stub on PATH
# (no network). Covers: Decide table / Follow-up / checklist parsing, fenced-code
# skip, 60-part cap, owner stripping in the URL path, opt-in skip, empty body,
# HTTP error tolerance, and the API key staying out of curl's argv.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CP="$ROOT/scripts/cminder-parts.sh"
T="$(mktemp -d -t cminder-parts-XXXXXX)"
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/sandbox" "$T/bin" "$T/home" "$T/proj"
: > "$T/sandbox/.env.example"
export LLM_SWARM_DIR="$T/sandbox" HOME="$T/home"
unset NEEDS_YOU_BACKEND CMINDER_URL CMINDER_API_KEY CMINDER_FORUM_ID CMINDER_PARTS_PREFIX WORKSPACE

cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
body=""; prev=""
for a in "$@"; do [ "$prev" = "--data-binary" ] && body="${a#@}"; prev="$a"; done
printf '%s\n' "$*" >> "$CALLS"
case " $* " in
    *" -X PUT "*) ;;
    *) # GET: serve the canned view
        out=""; prev=""; for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
        [ -n "$out" ] && [ -f "$VIEW_FILE" ] && cp "$VIEW_FILE" "$out"
        cat "$GET_STATUS_FILE" 2>/dev/null || printf 200
        exit 0 ;;
esac
[ -n "$body" ] && { cat "$body" >> "$BODIES"; echo >> "$BODIES"; }
case "$(cat "$STATUS_FILE")" in fail) printf 500 ;; *) printf 200 ;; esac
exit 0
STUB
chmod +x "$T/bin/curl"
# gh must never be reached when everything is passed explicitly.
printf '#!/usr/bin/env bash\necho gh >> "$GH_LOG"; exit 1\n' > "$T/bin/gh"; chmod +x "$T/bin/gh"
export GH_LOG="$T/gh.log" PATH="$T/bin:$PATH" CALLS="$T/calls.log" BODIES="$T/bodies.log" STATUS_FILE="$T/status" VIEW_FILE="$T/view.json" GET_STATUS_FILE="$T/getstatus"
echo ok > "$STATUS_FILE"
calls() { [ -f "$CALLS" ] && wc -l < "$CALLS" | tr -d ' ' || echo 0; }
reset() { rm -f "$CALLS" "$BODIES" "$VIEW_FILE" "$GET_STATUS_FILE"; echo ok > "$STATUS_FILE"; }

cat > "$T/body.md" <<'BODY'
<!-- BLIND_MERGE_RISK: low -->
**Bottom line:** Did a thing.

#### Decide: how to ship
| Option | What | Pro/Con |
|---|---|---|
| **A** | Ship now | fast; risky |
| B | Wait | `safe`; slow |

✅ Recommend A.

<details><summary>Appendix</summary>

## Follow-up suggestions

1. **Stale cache** — it bites. **Do:** clear it
   in `cache.sh`.
2. **Pick a color** — **Decide:** red or blue.

## Test plan
- [ ] Ran unit tests
- [x] CI covers lint

```
- [ ] not a real item
```

## Review focus
- [ ] ignored outside checks sections
</details>
BODY
export NEEDS_YOU_BACKEND=corpusminder CMINDER_URL=http://cm.test CMINDER_API_KEY=sekrit-key-123 CMINDER_FORUM_ID=42
run() { "$CP" sync 77 --project "$T/proj" --title "My PR" --url "https://github.com/acme/widgets/pull/77" "$@"; }

# ── parsing + request shape ──────────────────────────────────────────────────
reset; run --body-file "$T/body.md" --prefix abc
check "one PUT" 1 "$(calls)"
grep -q -- '-X PUT' "$CALLS" && green "uses PUT" || red "uses PUT"
grep -q 'http://cm.test/api/v1/forums/42/github-parts/widgets/77$' "$CALLS" && green "repo derived from URL, no owner" || red "endpoint: $(cat "$CALLS")"
grep -q 'sekrit' "$CALLS" && red "api key leaked into curl argv" || green "api key not in argv"
b="$(cat "$BODIES")"
check "prefix/title/url" 'abc|My PR|https://github.com/acme/widgets/pull/77' "$(jq -r '[.prefix,.title,.url]|join("|")' <<<"$b")"
check "part count" 5 "$(jq '.parts|length' <<<"$b")"
check "decision rows" 2 "$(jq '[.parts[]|select(.partKind=="decision")]|length' <<<"$b")"
check "decision text" 'A — Ship now — fast; risky' "$(jq -r '[.parts[]|select(.partKind=="decision")][0].text' <<<"$b")"
check "markdown stripped" 'B — Wait — safe; slow' "$(jq -r '[.parts[]|select(.partKind=="decision")][1].text' <<<"$b")"
check "follow-up joins wrapped lines" 'Stale cache — it bites. Do: clear it in cache.sh.' "$(jq -r '[.parts[]|select(.partKind=="follow-up")][0].text' <<<"$b")"
check "follow-up count" 2 "$(jq '[.parts[]|select(.partKind=="follow-up")]|length' <<<"$b")"
check "checks (ticked, fence and other sections skipped)" 'Ran unit tests' "$(jq -r '[.parts[]|select(.partKind=="check")|.text]|join("|")' <<<"$b")"
check "no letter field" 0 "$(jq '[.parts[]|select(has("letter"))]|length' <<<"$b")"

# ── --repo owner stripping, bad prefix dropped ───────────────────────────────
reset; run --body-file "$T/body.md" --repo other/thing --prefix BAD1
grep -q 'github-parts/thing/77$' "$CALLS" && green "owner/repo -> repo" || red "owner strip: $(cat "$CALLS")"
check "invalid prefix becomes empty" '' "$(jq -r '.prefix' "$BODIES")"

# ── 60-part cap ──────────────────────────────────────────────────────────────
{ echo '## Test plan'; for i in $(seq 1 75); do echo "- [ ] check $i"; done; } > "$T/big.md"
reset; run --body-file "$T/big.md"
check "capped at 60" 60 "$(jq '.parts|length' "$BODIES")"

# ── skips: no parts, opt-in off, missing env ─────────────────────────────────
printf 'Just prose.\n- [ ] not under a heading\n' > "$T/none.md"
reset; run --body-file "$T/none.md"; [ ! -s "${BODIES}" ] 2>/dev/null && green "no parts, nothing active: no PUT" || red "PUT sent for empty body"
reset; NEEDS_YOU_BACKEND=file run --body-file "$T/body.md"; check "backend=file: no call" 0 "$(calls)"
for v in CMINDER_URL CMINDER_API_KEY CMINDER_FORUM_ID; do
    reset; env -u "$v" "$CP" sync 77 --project "$T/proj" --body-file "$T/body.md" --repo r; rc=$?
    check "$v unset: exit 0" 0 "$rc"; check "$v unset: no call" 0 "$(calls)"
done

# ── error tolerance ──────────────────────────────────────────────────────────
reset; echo fail > "$STATUS_FILE"
run --body-file "$T/body.md" 2>"$T/err"; rc=$?
check "HTTP 500: exit 0" 0 "$rc"
grep -q 'HTTP 500' "$T/err" && green "HTTP 500 warned" || red "HTTP 500 warned"
reset; run --body-file "$T/missing.md" 2>/dev/null; check "missing body file: exit 0" 0 "$?"
"$CP" bogus 2>/dev/null && red "bad usage should exit 2" || check "bad usage exit 2" 2 "$?"
[ ! -e "$GH_LOG" ] && green "gh never called" || red "gh was called"

# ── A1: ticked items are not sent ────────────────────────────────────────────
printf '## Test plan\n- [x] done thing\n- [ ] open thing\n- [X] also done\n' > "$T/a1.md"
reset; run --body-file "$T/a1.md"
check "A1 only unticked sent" 'open thing' "$(jq -r '[.parts[].text]|join("|")' "$BODIES")"

# ── A2: empty list clears only when something is active ─────────────────────
printf '## Test plan\n- [x] all done\n' > "$T/a2.md"
reset; echo '{"parts":[{"text":"old","state":"active"},{"text":"x","state":"superseded"}]}' > "$VIEW_FILE"
run --body-file "$T/a2.md"
check "A2 active part: GET then PUT" 2 "$(calls)"
check "A2 PUT sends empty parts" 0 "$(jq '.parts|length' "$BODIES")"
reset; echo '{"parts":[{"text":"x","state":"superseded"}]}' > "$VIEW_FILE"
run --body-file "$T/a2.md"
check "A2 nothing active: GET only" 1 "$(calls)"; [ ! -s "$BODIES" ] && green "A2 nothing active: no PUT" || red "A2 PUT sent"
reset; echo 404 > "$GET_STATUS_FILE"
run --body-file "$T/a2.md"
check "A2 GET 404: GET only" 1 "$(calls)"; [ ! -s "$BODIES" ] && green "A2 404: no PUT" || red "A2 PUT after 404"
reset; echo 500 > "$GET_STATUS_FILE"; echo '{"parts":[{"state":"active"}]}' > "$VIEW_FILE"
run --body-file "$T/a2.md"
check "A2 GET 500: no PUT" 1 "$(calls)"

# ── A3: placeholders survive, listed tags and comments go ────────────────────
cat > "$T/a3.md" <<'B3'
## Follow-up suggestions
- Run <N> for <project> with <b>bold</b><br/> and <a href="x">link</a> <!-- hidden --> end
<!-- multi
line comment -->
- after comment
B3
reset; run --body-file "$T/a3.md"
check "A3 placeholders kept" 'Run <N> for <project> with bold and link end' "$(jq -r '.parts[0].text' "$BODIES")"
check "A3 multiline comment dropped" 'after comment' "$(jq -r '.parts[1].text' "$BODIES")"

# ── A4: nested bullets fold into their parent item ───────────────────────────
cat > "$T/a4.md" <<'B4'
## Follow-up suggestions
1. **Parent** — first
   - sub one
     - sub two
2. Second item
B4
reset; run --body-file "$T/a4.md"
check "A4 two parts" 2 "$(jq '.parts|length' "$BODIES")"
check "A4 nested text folded" 'Parent — first sub one sub two' "$(jq -r '.parts[0].text' "$BODIES")"
# ── A5: comment markers in code / unclosed comments ─────────────────────────
cat > "$T/a5.md" <<'B5'
## Follow-up suggestions
- before

```
<!-- unclosed marker quoted in a fence
```
- after fence
B5
reset; run --body-file "$T/a5.md"
check "A5 fenced <!-- hides nothing" 'before|after fence' "$(jq -r '[.parts[].text]|join("|")' "$BODIES")"
cat > "$T/a5b.md" <<'B5'
## Follow-up suggestions
- one
<!-- real comment
```
still comment
-->
- two
B5
reset; run --body-file "$T/a5b.md"
check "A5 fence line inside comment skipped" 'one|two' "$(jq -r '[.parts[].text]|join("|")' "$BODIES")"
cat > "$T/a6.md" <<'B6'
## Follow-up suggestions
- quote `<!--` marker here
- next
B6
reset; run --body-file "$T/a6.md"
check "A6 inline-code marker ignored" 'quote <!-- marker here|next' "$(jq -r '[.parts[].text]|join("|")' "$BODIES")"
cat > "$T/a7.md" <<'B7'
## Follow-up suggestions
- kept
<!-- never closed
- hidden
B7
reset; echo '{"parts":[{"text":"old","state":"active"}]}' > "$VIEW_FILE"
run --body-file "$T/a7.md"
check "A7 unclosed comment: no calls" 0 "$(calls)"
printf '<!-- never closed\n' > "$T/a7b.md"
reset; echo '{"parts":[{"text":"old","state":"active"}]}' > "$VIEW_FILE"
run --body-file "$T/a7b.md"
check "A7 unclosed, nothing parsed: no PUT" 0 "$(calls)"
echo "all passed"
