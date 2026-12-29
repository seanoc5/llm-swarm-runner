#!/usr/bin/env bash
# test-cminder-backend.sh — issue #801: the opt-in corpusminder backend for
# needs-you.sh (answers back: tests/test-cminder-answers.sh). curl is a stub on
# PATH that logs every call, so no network and no corpusminder is touched.
#   - backend unset or "file": zero curl calls (the runner works without corpusminder)
#   - backend "corpusminder": add files an item, done completes it, an outage
#     keeps the local copy; placeholders ("none") are dropped
#   - render's one closing line, for both backends (the 2026-11-09 fixture)
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"  # #1130
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
check() { [ "$2" = "$3" ] && green "$1" || red "$1 (expected [$2] got [$3])"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NY="$ROOT/scripts/needs-you.sh"
LINT="$ROOT/scripts/lint-coordinator-reply.sh"
FX="$ROOT/tests/fixtures/reply-lint"
BG="Loads the county boundary shapefile into the development database so the map pages have data; it is open because last night's load job skipped it."
T="$(mktemp -d -t cminder-backend-XXXXXX)"
trap 'rm -rf "$T"' EXIT

# Hermetic: no host .env / .env.example can set the backend for us.
mkdir -p "$T/sandbox" "$T/bin"
: > "$T/sandbox/.env.example"
export LLM_SWARM_DIR="$T/sandbox"
export HOME="$T/home"; mkdir -p "$HOME"
unset NEEDS_YOU_BACKEND CMINDER_URL CMINDER_API_KEY CMINDER_FORUM_ID CMINDER_WORKSPACE_ID \
      CMINDER_SWARM_DIRS HOST_STATE_DIR

# curl stub: logs "<args>\t<body>" per call; FAIL=1 simulates an outage;
cat > "$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
body=""; prev=""
for a in "$@"; do
    [ "$prev" = "--data-binary" ] && body="$a"
    [ "$prev" = "-K" ] && cat "$a" >> "$CALLS.auth"   # what real curl would read as config
    prev="$a"
done
printf '%s\t%s\n' "$*" "$body" >> "$CALLS"
[ "${SLUG_TAKEN:-0}" = 1 ] && [[ "$body" == *'"slug"'* ]] && { echo "curl: (22) The requested URL returned error: 409" >&2; exit 22; }
[ "${FAIL:-0}" = 1 ] && { echo "curl: (22) The requested URL returned error: 503" >&2; exit 22; }
# Item 42 is stateful and its PATCH REPLACES fields (the worst case, issue #1172).
case "$*" in
    *"/complete"*)    echo '{"id":42,"status":"DONE"}' ;;
    *"/comments"*)    echo "curl: (22) The requested URL returned error: 404" >&2; exit 22 ;;  # no such endpoint (#1212)
    *"-X PATCH"*)     jq -c --slurpfile o "$CALLS.item" '{id: 42, fields: (.fields // $o[0].fields), notes: (.notes // $o[0].notes)}' <<<"$body" | tee "$CALLS.item.new"; mv "$CALLS.item.new" "$CALLS.item" ;;
    *"-X GET"*)       [ "${GET404:-0}" = 1 ] && { echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; }
                      [ "${GETOTHER:-0}" = 1 ] && { echo '{"id":42,"label":"Their item","fields":{"swarm":"fand-etl","item":"4548a","problem":"theirs"},"notes":"theirs"}'; exit 0; }
                      [ "${GETFAIL:-0}" = 1 ] && { echo "curl: (22) The requested URL returned error: 503" >&2; exit 22; }; [ "${BADFIELDS:-0}" = 1 ] && { jq -c '.fields = "garbled"' "$CALLS.item"; exit 0; }; cat "$CALLS.item" ;;
    *"/api/items"*)   jq -c '{id: 42, fields: .fields, notes: null}' <<<"$body" > "$CALLS.item"; echo "{\"id\":${NEWID:-42}}" ;;
esac
EOF
chmod +x "$T/bin/curl"
export PATH="$T/bin:$PATH" CALLS="$T/calls.log"
calls() { [ -f "$CALLS" ] && wc -l < "$CALLS" || echo 0; }
labels() { jq -r 'map(.label) | join(",")' <<<"$("$NY" render --json --project "$1")"; }

# ── default backend: no corpusminder calls ───────────────────────────────────
P="$T/p"; mkdir -p "$P/.swarm"
"$NY" add --check-source operator --background "$BG" --project "$P" --title "Merge PR 5" --kind decision --do 'Say `merge PR 5`' --url https://github.com/o/r/pull/5 >/dev/null
"$NY" render --project "$P" >/dev/null
"$NY" done r5a --project "$P"
check "backend unset: add/render/done make no corpusminder calls" "0" "$(calls)"
NEEDS_YOU_BACKEND=file "$NY" add --check-source operator --background "$BG" --project "$P" --title t --do 'run `x`' >/dev/null
check "backend=file: no calls either" "0" "$(calls)"
set +e; NEEDS_YOU_BACKEND=bogus "$NY" render --project "$P" >/dev/null 2>&1; ec=$?; set -e
check "an unknown backend is refused" "2" "$ec"
NEEDS_YOU_BACKEND=file "$NY" done N1 --project "$P"

# ── render closing line, both backends (no contradictory endings) ────────────
for B in file corpusminder; do
    export NEEDS_YOU_BACKEND=$B CMINDER_URL=http://cm.test CMINDER_API_KEY=k
    Q="$T/q-$B"; mkdir -p "$Q/.swarm"
    before="$(calls)"
    out="$("$NY" render --project "$Q")"
    check "$B: zero open items print Nothing to do." "Nothing to do." "$(tail -1 <<<"$out")"
    check "$B: zero open items print no Do now line" "0" "$(grep -c '^Do now:' <<<"$out" || true)"
    check "$B: zero open items make no corpusminder record" "0" "$(( $(calls) - before ))"
    "$NY" add --check-source operator --background "$BG" --project "$Q" --title "Load data" --do 'In 1:util run `./load.sh`' >/dev/null
    "$NY" add --check-source operator --background "$BG" --project "$Q" --title "PR 7" --kind decision --do 'Say `merge PR 7`' --url https://github.com/o/r/pull/7 >/dev/null
    out="$("$NY" render --project "$Q")"
    check "$B: open items print exactly one Do now line" "1" "$(grep -c '^Do now:' <<<"$out")"
    check "$B: open items never print Nothing to do / Nothing needed" "0" "$(grep -ciE 'nothing (to do|needed)' <<<"$out" || true)"
    check "$B: the Do now line names the label only (issue #1016)" "Do now: N1" "$(grep '^Do now:' <<<"$out")"
    check "$B: the rendered list passes the reply lint" "" "$("$LINT" <<<"$out" | cut -d: -f1 | paste -sd, -)"
done
check "the 2026-11-09 fixture is flagged by the lint" "two-endings" "$("$LINT" < "$FX/incident-contradictory-ending.txt" | cut -d: -f1 | sort -u | paste -sd, -)"
: > "$CALLS"

# ── corpusminder backend: file, complete, outage ─────────────────────────────
export NEEDS_YOU_BACKEND=corpusminder CMINDER_URL=http://cm.test/ CMINDER_API_KEY=secret CMINDER_FORUM_ID=77
C="$T/c"; mkdir -p "$C/.swarm"
check "add prints the label" "r9a" "$("$NY" add --check-source operator --background "$BG" --project "$C" --title "Approve PR 9" --kind decision --risk "touches auth" --rec "yes, high confidence" --default "automerges at 18:00" --do 'Say `merge PR 9`' --url https://github.com/o/r/pull/9)"
check "add made one POST /api/items" "1" "$(cut -f1 "$CALLS" | grep -c 'POST .*cm.test/api/items$' || true)"
body="$(cut -f2 "$CALLS" | tail -1)"
check "item slug is the lower-cased Needs-you label" "r9a" "$(jq -r .slug <<<"$body")"
check "item kind is DECISION" "DECISION" "$(jq -r .kind <<<"$body")"
check "item targetUrl is the PR" "https://github.com/o/r/pull/9" "$(jq -r .targetUrl <<<"$body")"
check "fields carry the do, risk and issue number" "Say \`merge PR 9\`|touches auth|9" "$(jq -r '.fields | [.do, .blast_radius, .issue] | join("|")' <<<"$body")"
check "forumId from CMINDER_FORUM_ID" "77" "$(jq -r .forumId <<<"$body")"
check "the API key goes in a bearer header (via -K config)" "1" "$(grep -c 'Authorization: Bearer secret' "$CALLS.auth")"
# issue #1097: the key must never appear in curl's argv (visible in ps / systemctl status)
check "the API key is not in any curl argv" "0" "$(grep -c 'secret' "$CALLS" || true)"
check "corpusminder id is kept in the local store" "42" "$(jq -r .cm_id "$C/.swarm/needs-you.jsonl")"
grep -q -- '- \*\*r9a\*\*' "$C/.swarm/needs-you.md" && got=yes || got=no
check "the local copy is written too" "yes" "$got"
"$NY" done r9a --project "$C"
check "done completes the corpusminder item" "1" "$(cut -f1 "$CALLS" | grep -c 'POST .*cm.test/api/items/42/complete' || true)"
# a taken slug (409) falls back to filing without one
: > "$CALLS"
clash="$(SLUG_TAKEN=1 "$NY" add --check-source operator --background "$BG" --project "$C" --title "Slug clash" --do 'run `y`')"
check "a 409 on the slug retries once without it" "2" "$(calls)"
check "...the retry carries no slug" "null" "$(cut -f2 "$CALLS" | tail -1 | jq -r '.slug // "null"')"
check "...and the corpusminder id is still kept" "42" "$(jq -r 'select(.title == "Slug clash") | .cm_id' "$C/.swarm/needs-you.jsonl")"
"$NY" done "$clash" --project "$C" >/dev/null
# issue #1172: done records the answer and follow-up links; find prints them
E="$T/e"; mkdir -p "$E/.swarm"
"$NY" add --check-source operator --background "$BG" --project "$E" --title "Accept guidance" --do 'Say `accept`' >/dev/null
: > "$CALLS"
"$NY" done N1 --resolution "accept all 10" --followup https://github.com/o/ui/issues/213 --followup https://github.com/o/ui/pull/214 --project "$E"
check "done stores the resolution" "accept all 10" "$(jq -r .resolution "$E/.swarm/needs-you.jsonl")"
check "done stores both follow-ups" "2" "$(jq -r '.followups | length' "$E/.swarm/needs-you.jsonl")"
check "PATCH carries resolution and followups in fields" "accept all 10|2" "$(grep -P 'PATCH .*cm.test/api/items/42\t' "$CALLS" | cut -f2 | jq -r '.fields | [.resolution, (.followups | split("\n") | length)] | join("|")')"
check "the replacing PATCH kept swarm/problem/do (issue #1172)" "Accept guidance|Say \`accept\`|accept all 10" "$(jq -r '.fields | [.problem, .do, .resolution] | join("|")' "$CALLS.item")"
check "the notes carry the follow-up URL (issue #1212)" "1" "$(jq -r .notes "$CALLS.item" | grep -c 'issues/213' || true)"
check "no call goes to the nonexistent comments endpoint" "0" "$(grep -c '/comments' "$CALLS" || true)"
"$NY" find n1 --project "$E" > "$T/find.out"
check "find shows the resolution" "1" "$(grep -c 'Resolution: accept all 10' "$T/find.out")"
check "find shows a follow-up" "1" "$(grep -c 'issues/213' "$T/find.out")"
# PR #1173: a done on an already-closed item attaches --resolution/--followup instead of dropping them
H="$T/h"; mkdir -p "$H/.swarm"
"$NY" add --check-source operator --background "$BG" --project "$H" --title "Late answer" --do 'Say `late`' >/dev/null
"$NY" done N1 --project "$H"
closed_at="$(jq -r .closed "$H/.swarm/needs-you.jsonl")"
: > "$CALLS"
set +e; "$NY" done N1 --resolution "ship it" --followup https://github.com/o/ui/issues/300 --project "$H" 2>"$T/err"; ec=$?; set -e
check "late done exits 0" "0" "$ec"
check "late done stores the resolution on the closed item" "ship it" "$(jq -r .resolution "$H/.swarm/needs-you.jsonl")"
check "late done stores the follow-up" "https://github.com/o/ui/issues/300" "$(jq -r '.followups | join(",")' "$H/.swarm/needs-you.jsonl")"
check "late done keeps the original close time" "$closed_at" "$(jq -r .closed "$H/.swarm/needs-you.jsonl")"
check "late done PATCHes the outcome with fields kept" "ship it|Late answer" "$(grep -P 'PATCH .*cm.test/api/items/42\t' "$CALLS" | cut -f2 | jq -r '.fields | [.resolution, .problem] | join("|")')"
check "late done writes the outcome to notes" "1" "$(jq -r .notes "$CALLS.item" | grep -c 'Resolution: ship it')"
check "late done does not complete the item twice" "0" "$(grep -c '/complete' "$CALLS" || true)"
"$NY" done n1 --resolution "other answer" --followup https://github.com/o/ui/issues/300 --followup https://github.com/o/ui/pull/301 --project "$H" 2>"$T/err"
check "second late done keeps the old resolution" "ship it" "$(jq -r .resolution "$H/.swarm/needs-you.jsonl")"
check "...warns about it" "1" "$(grep -c 'already has a resolution' "$T/err")"
check "...and dedupes follow-ups" "2" "$(jq -r '.followups | length' "$H/.swarm/needs-you.jsonl")"
: > "$CALLS"
"$NY" done N1 --project "$H" 2>"$T/err"
check "late done with no flags changes nothing and calls nothing" "0" "$(wc -l < "$CALLS")"
check "...and says already done" "1" "$(grep -c 'already done' "$T/err")"
# GET fails: nothing is sent (the existing notes are unknown, a PATCH would overwrite them)
G="$T/g"; mkdir -p "$G/.swarm"
"$NY" add --check-source operator --background "$BG" --project "$G" --title "Keep fields" --do 'Say `keep`' >/dev/null
jq -c '.notes = "old notes"' "$CALLS.item" > "$CALLS.item.new" && mv "$CALLS.item.new" "$CALLS.item"
: > "$CALLS"
GETFAIL=1 "$NY" done N1 --resolution "kept" --project "$G" 2>"$T/err"
check "GET failure: no PATCH is sent" "0" "$(grep -c PATCH "$CALLS" || true)"
check "GET failure: the existing notes are unchanged" "old notes" "$(jq -r .notes "$CALLS.item")"
check "GET failure: the fields on the server are untouched" "Keep fields|Say \`keep\`" "$(jq -r '.fields | [.problem, .do] | join("|")' "$CALLS.item")"
check "GET failure: warns that nothing was sent" "1" "$(grep -c 'could not read corpusminder item 42.*Sent nothing' "$T/err")"
# GET works but fields are unreadable: ownership cannot be shown, so nothing is written (issue #1212)
G2="$T/g2"; mkdir -p "$G2/.swarm"
"$NY" add --check-source operator --background "$BG" --project "$G2" --title "Bad fields" --do 'Say `bad`' >/dev/null
jq -c '.notes = "old notes"' "$CALLS.item" > "$CALLS.item.new" && mv "$CALLS.item.new" "$CALLS.item"
: > "$CALLS"
BADFIELDS=1 "$NY" done N1 --resolution "kept2" --project "$G2" 2>"$T/err"
check "unreadable fields: no write and no complete" "0" "$(grep -cE 'PATCH|/complete' "$CALLS" || true)"
check "unreadable fields: the item on the server is untouched" "old notes|Bad fields" "$(jq -r '[.notes, .fields.problem] | join("|")' "$CALLS.item")"

# ── issue #1212: never write to an item that is not ours ─────────────────────
# A leftover cm_id from the old server names another project's item here. done must send no PATCH and
# no /complete, still close the local entry, and warn once (naming the item and what it really is).
mkitem() { local d="$T/$1"; mkdir -p "$d/.swarm"; "$NY" add --check-source operator --background "$BG" --project "$d" --title "Stale link" --kind decision --do 'Say `merge PR 12`' --url https://github.com/o/r/pull/12 >/dev/null; : > "$CALLS"; }
for mode in GETOTHER GET404 GETFAIL; do
    mkitem "own-$mode"; d="$T/own-$mode"
    env "$mode=1" "$NY" done r12a --resolution "merged" --followup https://github.com/o/r/issues/99 --project "$d" 2>"$T/err"
    check "$mode: no PATCH and no /complete is sent" "0" "$(grep -cE 'PATCH|/complete' "$CALLS" || true)"
    check "$mode: the local entry is closed as usual" "true" "$(jq -r .done "$d/.swarm/needs-you.jsonl")"
    check "$mode: exactly one warning line" "1" "$(wc -l < "$T/err")"
    check "$mode: the warning names the item id" "1" "$(grep -c 'item 42' "$T/err")"
    check "$mode: the warning carries the resolution and the follow-up (to add by hand)" "1|1" "$(grep -c 'resolution: merged' "$T/err")|$(grep -c 'follow-ups: https://github.com/o/r/issues/99' "$T/err")"
done
mkitem own-other; GETOTHER=1 "$NY" done r12a --project "$T/own-other" 2>"$T/err"
check "not ours: the warning says what the item really is" "1" "$(grep -c 'fand-etl, item 4548a' "$T/err")"
check "not ours with no outcome: still no /complete" "0" "$(grep -c '/complete' "$CALLS" || true)"
mkitem own-404; GET404=1 "$NY" done r12a --project "$T/own-404" 2>"$T/err"
check "404: the warning says the item does not exist" "1" "$(grep -c 'does not exist' "$T/err")"
# ours: unchanged behaviour (PATCH with fields kept, then /complete)
mkitem own-yes
"$NY" done r12a --resolution "merged" --followup https://github.com/o/r/issues/99 --project "$T/own-yes" 2>"$T/err"
check "ours: one PATCH and one /complete" "1|1" "$(grep -c PATCH "$CALLS")|$(grep -c '/complete' "$CALLS")"
check "ours: no warning" "0" "$(wc -l < "$T/err")"

# verify refiles a dead link, but only for 404 or not-ours (never on a network error)
mkitem vf-404; d="$T/vf-404"
GET404=1 NEWID=77 "$NY" verify r12a --project "$d" 2>"$T/err"
check "verify on 404 files the entry again" "1" "$(grep -c 'POST .*cm.test/api/items\s' "$CALLS" || true)"
check "...and stores the new id" "77" "$(jq -r .cm_id "$d/.swarm/needs-you.jsonl")"
check "...and says so" "1" "$(grep -c 'filed it again as item 77' "$T/err")"
check "...without touching the old item" "0" "$(grep -cE 'PATCH|/complete' "$CALLS" || true)"
mkitem vf-other; d="$T/vf-other"
GETOTHER=1 NEWID=78 "$NY" verify r12a --project "$d" 2>"$T/err"
check "verify on a not-ours item refiles and stores the new id" "78" "$(jq -r .cm_id "$d/.swarm/needs-you.jsonl")"
check "...the refile body is our swarm and label" "vf-other|r12a" "$(grep -P 'POST .*cm.test/api/items\t' "$CALLS" | tail -1 | cut -f2 | jq -r '.fields | [.swarm, .item] | join("|")')"
for mode in GETFAIL BADREPLY; do
    mkitem "vf-$mode"; d="$T/vf-$mode"
    if [ "$mode" = BADREPLY ]; then
        # a 200 that is not an item (a login page) says nothing about ownership either
        mv "$T/bin/curl" "$T/bin/curl.real"
        { echo '#!/usr/bin/env bash'; echo 'case "$*" in *"-X GET"*) echo "<html>login</html>"; exit 0 ;; esac'; echo 'exec "$(dirname "$0")/curl.real" "$@"'; } > "$T/bin/curl"; chmod +x "$T/bin/curl"
    fi
    env GETFAIL=1 NEWID=79 "$NY" verify r12a --project "$d" 2>"$T/err" || true
    [ "$mode" != BADREPLY ] || mv "$T/bin/curl.real" "$T/bin/curl"
    check "verify on a $mode error does not refile" "42|0" "$(jq -r .cm_id "$d/.swarm/needs-you.jsonl")|$(grep -c 'POST .*cm.test/api/items\s' "$CALLS" || true)"
done
mkitem vf-ours; "$NY" verify r12a --project "$T/vf-ours" 2>"$T/err"
check "verify on our own item makes no POST" "0" "$(grep -c 'POST' "$CALLS" || true)"
# A1 (#1212 review): a relative --project (".") must name the swarm by its folder, not ".", or our own
# item looks like someone else's and verify files a duplicate.
mkitem vf-dot; d="$T/vf-dot"
( cd "$d" && NEWID=80 "$NY" verify r12a --project . 2>"$T/err" )
check "verify --project . on our own item makes no POST" "0|42" "$(grep -c 'POST' "$CALLS" || true)|$(jq -r .cm_id "$d/.swarm/needs-you.jsonl")"
: > "$CALLS"
( cd "$d" && "$NY" done r12a --resolution "merged" --project . 2>"$T/err" )
check "done --project . on our own item: one PATCH, one /complete, entry closed" "1|1|true" "$(grep -c PATCH "$CALLS")|$(grep -c '/complete' "$CALLS")|$(jq -r .done "$d/.swarm/needs-you.jsonl")"
set +e; "$NY" verify r12a --project "$T/no-such-folder" >/dev/null 2>"$T/err"; ec=$?; set -e
check "a missing --project folder is a clear error" "2|1" "$ec|$(grep -c 'no such project folder' "$T/err")"
FAIL=1 "$NY" add --check-source operator --background "$BG" --project "$C" --title "Outage item" --do 'run `x`' >/dev/null 2>"$T/err" && ec=0 || ec=$?
check "an outage does not fail add" "0" "$ec"
check "...it warns" "1" "$(grep -c 'corpusminder filing failed' "$T/err")"
check "...and the item is still in the local list" "N2" "$(labels "$C")"
FAIL=1 "$NY" done N2 --project "$C" 2>"$T/err"
check "an outage does not fail done; the item closes locally" "" "$(labels "$C")"

# ── issue #1131: structured answer options ──────────────────────────────────
: > "$CALLS"
"$NY" add --check-source operator --background "$BG" --project "$C" --title "Adopt 3393?" --kind decision --do 'Say `3393 adopt` or `3393 decline`' --options 'adopt*,decline' >/dev/null
body="$(cut -f2 "$CALLS" | tail -1)"
check "a decision filed with --options carries fields.options" '[{"key":"adopt","label":"Adopt","recommended":true},{"key":"decline","label":"Decline"}]' "$(jq -c ".fields.options | (type == \"string\") as \$s | if \$s then fromjson else \"NOT-A-STRING\" end" <<<"$body")"
check "...and the local store keeps them for the answer poller" "adopt,decline" "$(jq -r 'select(.title == "Adopt 3393?") | .options | map(.key) | join(",")' "$C/.swarm/needs-you.jsonl")"
: > "$CALLS"
"$NY" add --check-source operator --background "$BG" --project "$C" --title "Pick" --kind decision --do 'Say `go`' --options '[{"key":"go","label":"Go ahead","recommended":true}]' >/dev/null
check "a JSON list is accepted as given" '[{"key":"go","label":"Go ahead","recommended":true}]' "$(cut -f2 "$CALLS" | tail -1 | jq -c "(.fields.options | if type == \"string\" then fromjson else \"NOT-A-STRING\" end)")"
: > "$CALLS"
"$NY" add --check-source operator --background "$BG" --project "$C" --title "Merge PR 11" --kind decision --do 'Say `merge PR 11`' --url https://github.com/o/r/pull/11 >/dev/null
check "a merge decision with no --options gets the one merge option" '[{"key":"merge","label":"Merge"}]' "$(cut -f2 "$CALLS" | tail -1 | jq -c "(.fields.options | if type == \"string\" then fromjson else \"NOT-A-STRING\" end)")"
: > "$CALLS"
"$NY" add --check-source operator --background "$BG" --project "$C" --title "Plain todo" --do 'run `x`' >/dev/null
check "a todo with no options sends no fields.options" "null" "$(cut -f2 "$CALLS" | tail -1 | jq -c .fields.options)"
for bad in 'Adopt' 'a b' 'x,x' '[{"key":"Up"}]' 'a,b,c,d,e,f,g' '[1,2' ; do
    set +e; "$NY" add --check-source operator --background "$BG" --project "$C" --title "Bad" --kind decision --do 'run `x`' --options "$bad" >/dev/null 2>&1; ec=$?; set -e
    check "bad --options '$bad' is refused" "2" "$ec"
done
# status echo is local only, hides snoozed from the digest, and never calls corpusminder
: > "$CALLS"
lbl="$("$NY" add --check-source operator --background "$BG" --project "$C" --title "Snooze me" --do 'run `x`')"
: > "$CALLS"
"$NY" echo-status "$lbl" snoozed --project "$C"
check "echo-status makes no corpusminder call" "0" "$(calls)"
check "a snoozed item leaves the open list and the digest" "0|0" "$(labels "$C" | grep -c "$lbl")|$(grep -c "$lbl" "$C/.swarm/needs-you.md" || true)"
"$NY" echo-status "$lbl" open --project "$C"
check "un-snoozing brings it back" "1" "$(labels "$C" | grep -c "$lbl")"
"$NY" echo-status "$lbl" dismissed --project "$C"
check "dismissed closes it with the reason, still no call" "0|dismissed by operator" "$(calls)|$(jq -r --arg l "$lbl" 'select(.label == $l) | .closed_reason' "$C/.swarm/needs-you.jsonl")"
set +e; "$NY" echo-status "$lbl" bogus --project "$C" >/dev/null 2>&1; ec=$?; set -e
check "an unknown status is refused" "2" "$ec"

# ── empty fields: "none" placeholders are dropped ────────────────────────────
D="$T/d"; mkdir -p "$D/.swarm"
NEEDS_YOU_BACKEND=file "$NY" add --check-source operator --background "$BG" --project "$D" --title "PR 3" --risk None --rec "Nothing" --default "n/a" --do 'Say `merge PR 3`' >/dev/null
check "placeholder risk/rec/default are stored empty" "||" "$(jq -r '[.risk, .rec, .default] | join("|")' "$D/.swarm/needs-you.jsonl")"
check "needs-you.md has no 'risk:' or 'Default if silent' line" "0" "$(grep -c 'risk:\|Default if silent' "$D/.swarm/needs-you.md" || true)"
NEEDS_YOU_BACKEND=file "$NY" add --check-source operator --background "$BG" --project "$D" --title "PR 4" --default "automerges at 18:00" --do 'Say `merge PR 4`' >/dev/null
check "a real default is kept" "1" "$(grep -c 'Default if silent: automerges at 18:00' "$D/.swarm/needs-you.md")"

echo "all cminder backend checks passed"
