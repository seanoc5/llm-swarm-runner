#!/usr/bin/env bash
#
# lint-coordinator-reply.sh — deterministic check on a coordinator's reply
# (issue #798, ADR 0007). Reads the reply on stdin (or a file argument).
#
# Rules (a rule name per hit; a hit prints "<rule>: <offending line>"):
#   backref      an action item points the operator at text that is not on the
#                screen: "command above", "from my last message", "as before",
#                "see earlier", "in my previous", "details in .swarm/needs-you.md".
#   no-command   a Needs-you item (a "- **A1**" bullet and its continuation
#                lines) says run/start/copy/click/type/paste/execute/open/edit/apply but
#                carries no fenced block, `code span`, https URL, file path with an
#                extension, file:line or quoted phrase. A "Pending your approval:" line
#                and its continuation lines count as an item too (issue #680); a "yes/no"
#                ask or Pending line needs no command for run/start/open, but copy/click/type/paste/execute/edit/apply
#                must still show the change. In a list item the verb must be aimed at the operator (issue #1008):
#                at the item start, after punctuation or after then/please/you/can/should/must/and/or;
#                "the run finished" or "3 open PRs" is a description and needs no command.
#   pointer      the #680 incident phrase only: an item tells the operator to act "yourself" /
#                "on your end" (also "on your side", "yourselves") and carries no `code span`
#                and no file path. The fix is the change itself: file, line, before and after.
#                Deliberately narrow; other pointer phrasings are Known limits (PR #933).
#   two-endings  the reply has two closing lines: "Nothing to do" /
#                "Nothing needed ..." together with "Do now:", or two of "Do now:" /
#                "Pending your approval:" / nothing-lines (#801 fixture).
#
#   bare-list    a line outside a code fence starts with a bare number ("1." or "1)"):
#                the terminal renumbers every such list from 1, so two lists both read
#                "1, 2, 3" and "your 2" is ambiguous (issue #800). Say A1, B1... instead.
#                The same regex backs the user-level Stop hook scripts/hooks/no-bare-numbered-lists.sh.
#
#   stale-window an item sends the operator to type something "in its worker
#                window" / "in its iss-N pane" for a PR or issue whose worker is
#                on hold (sidelined: no window exists; issue #841). Needs
#                --project DIR; without one this rule
#                is skipped. A worker counts as on hold when its worktree has
#                .swarm/sidelined; a PR maps to its worker through the "pr" in
#                the worktree's .swarm/tasks/status/*.json. Right wording: type
#                the phrase in the coordinator.
#
#   issue-merged "#N merges/merged" where #N is an issue, not a PR (issue #716:
#                "hold deploys until #1910 merges" when #1910 was an issue and its fix
#                PR did not exist yet). Resolves each #N within two words of
#                merge/merges/merged/merging via gh api repos/{owner}/{repo}/issues/N
#                (in --project, else the cwd); flags only a confirmed issue, so an
#                offline or failing gh stays silent. Say "the fix PR for #N merges"
#                or "#N closes".
#
#   carryover    a bare backward reference with no gloss on the same line (issue #646;
#                research #645 found 12 dated misses of "I carried an item instead of
#                restating it"). Outside code fences, code spans and URLs, a line is
#                flagged when it has (a) a section pointer ("§4") or a carry-over
#                phrase ("from earlier", "carried over", "as noted", "mentioned
#                earlier", "in the previous digest") and fewer than
#                --gloss N (default 12) other words on the line to
#                explain it, or (b) a short label the reply never defines: a letter+digit
#                such as "your A2", "see B1", "per A3" or a bare "B3" opening a line (not a mid-sentence H2, p95, G1), a range such as "A-D", "option B", "your d)". A label is
#                defined when a line starts with it ("- **A1**", "B)", "A.") or it is
#                followed on its own line by ":", "(" or a dash. Naive on purpose: it cannot
#                see a coined phrase ("the keyboard overlay") or a bare "On #1378:" opener.
#                Fix: restate the item (what it is, options, recommendation) on this screen.
#
#   (issue #1046 E) carryover treats a label that is OPEN in <project>/.swarm/needs-you.jsonl
#                (needs --project) as defined: a reply cites a standing-list item by its label
#                and states only new items and changed status, without restating it.
#
#   lede-identifier  the first sentence leads with identifiers, not plain words (issue #979;
#                failure 1 of epic #488: SAMlytics 2026-09-26 opened with migration numbers,
#                script names and PR numbers). "First sentence" = the first non-empty line
#                outside a code fence (a leading "Woke for: ..." line is skipped), cut at the
#                first ". " or a final "." (not the dot of "e.g." / "i.e."). Hit when an identifier sits in its first 6 words
#                and fewer than 2 plain words come before it. Identifier: #NNN, a `code span`,
#                a path with "/" or a file extension, an ALL_CAPS_ENV token (needs "_"), a
#                7-40 char hex sha (needs a digit). Not plain: label nouns (PR, issue,
#                migration, script, commit...), stopwords (and, the, of...) and any word with
#                a digit (V42). "PR #974 merged" and "Migration V42 and `scripts/x.sh`: ..."
#                hit; "Both merged: #972 and #974" does not. coord-hook.sh runs it warn-only
#                by default (COORD_REPLY_LINT_LEDE=warn|block|off).
#                Fix: open with the outcome in plain words; identifiers come after it.
#
#   lede-action-trailing  the first paragraph reports an action the coordinator already took ("I've
#                (just) started/queued/filed/dispatched/merged/opened/sent...") only after its first
#                sentence (issue #1085: "...Nine checks block that publish. I've just started workers on
#                the other two, so those run while you're out." answered the context question first; the
#                operator asked "did you answer the anything-we-can-start question?"). First paragraph =
#                first non-empty block outside a code fence (a "Woke for:" line is skipped; a heading or
#                table row ends it). Hit when the lede (sentence 1, or 2 after a "Yes."-style opener of up to 3 words) has no such phrase but a later sentence does.
#                Narrow on purpose: it sees only first-person action verbs, not a buried "you need do
#                nothing", and not the multi-question case. coord-hook.sh runs it warn-only by default
#                (COORD_REPLY_LINT_ACTION=warn|block|off). Fix: lead with the action and what the operator
#                must or need not do; the context sentence follows.
#
#   repeat-item  one action item is asked for twice in one reply (issue #980; failure 2 of epic
#                #488: the same pending item sat in the lede, body, Needs-you list and close).
#                An ask is a Needs-you bullet ("- **A1**"), a "Do now:" line or a "Pending your
#                approval:" line, each with its continuation lines up to a blank line (a fenced
#                block is ignored). An ask's subject is the PR/issue numbers of its https URLs, or
#                its "#N" mentions when it has no URL. Hit when two asks share a subject. The
#                sanctioned shape passes: Needs-you items say what/why and a "Do now:" runs one
#                command ("sm 972 && sm 974" in a fence) without repeating their URLs or #N.
#                A plain mention outside an ask ("In flight: iss-973 waiting on #974") is no ask.
#                coord-hook.sh runs it warn-only by default (COORD_REPLY_LINT_REPEAT=warn|block|off).
#                Fix: say each item once: operator-only work in Do now, work the coordinator does
#                on a yes in the approval line, never both.
#
#   ask-not-listed an operator ask made in plain reply text (issue #1017): a "Pending your
#                approval:" line that names no Needs-you label (1042a, N1...) and is not
#                "Nothing needed" / "Nothing to do". Asks live in the Needs-you list, where
#                `needs-you.sh add --check` runs a real check before filing them, so an ask typed
#                from memory skips it. coord-hook.sh runs it warn-only by default
#                (COORD_REPLY_LINT_ASK=warn|block|off). Fix: file the ask with needs-you.sh add
#                --check '<command>' and cite its label.
#
#   offer-to-act a fenced block under a "Do now:" line or inside a Needs-you item hands the
#                operator commands the coordinator may run itself (issue #981; failure 3 of
#                epic #488: it listed commands to paste for small, reversible fixes it could
#                have done after a yes). Hit when every command in the block (split on &&, ||, |,
#                ; and newlines; a leading "cd <dir>" is ignored; quoted text is not split) is
#                on the OFFER_ALLOW list in offer_hits: gh issue comment/edit/close/create/label,
#                gh label create, gh pr comment, scripts/requeue.sh, scripts/provision-worker.sh,
#                scripts/needs-you.sh, mv .swarm/..., and sm / swarm-merge.sh with --auto-low or
#                --auto-medium. One operator-only or unrecognised command (plain sm, sudo, tmux
#                kill-window, watcher-check.sh --pause, git push, ci-wait.sh...) makes the block
#                legitimate. Naive: a heredoc body counts as unrecognised; each side of a pipe is checked.
#                coord-hook.sh runs it warn-only by default (COORD_REPLY_LINT_OFFER=warn|block|off).
#                Fix: run the commands yourself and report; ask a yes first only when the step
#                is not cheap and reversible.
#   dup-label    a list label is used for two items in one reply (operator, repeated
#                since 2025): "A." in a why-list and "A." again in a fix-list, or "A1" twice.
#                Also a bare single-letter label ("- **A.**", "- B)"), since those restart
#                per list by habit. Also a two-letter list label ("- **AG2**"): letters are
#                local to one reply and restart at A every reply, so a session counter that
#                ran past Z is the only source (issue #1080). Fix: one letter per list, digits
#                per item: A1-A3 for the first list, B1-B2 for the next; next reply starts at A.
#   mixed-labels a reply stacks label schemes (issue #1080: "A36" ask beside "AG2" option beside
#                "3377c" beside bare "3377"). Hit when list labels ("- **A1**") and PR-derived
#                Needs-you labels ("3376a") both appear, or more than 6 distinct labels appear.
#                Outside code fences, code spans and URLs. Also, ask-not-listed now accepts a
#                Pending line that cites a list option, a PR-derived label or a PR/issue number.
#                coord-hook.sh runs it warn-only by default (COORD_REPLY_LINT_MIXED=warn|block|off).
#                Fix: cite the ask by its list option or its PR number, one scheme per reply.
#   quiet-stale  a reply says the Needs-you list is "unchanged" while the open list's content
#                signature (`needs-you.sh signature`) differs from .swarm/needs-you.rendered (written by
#                `needs-you.sh render`): the one-line quiet wake (#1091) is only honest when the list
#                content has not changed since the last full render. `verify` timestamps don't count.
#                Needs --project; silent with no stamp. Fix: paste `scripts/needs-you.sh render`.
#
#   label-not-reused  the operator labelled their own items (M1, M2...) and the reply answers
#                under fresh letters (issue #1074: operator wrote M1-M4, the coordinator
#                answered under N1/N2/N3; "WTF is N1"). Needs --operator-msg FILE (the
#                operator's last message); without it the rule is skipped. Operator labels =
#                [A-Za-z][0-9]+ words that OPEN a line of that message ("m1:", "- M2"), case-insensitive;
#                "v2" or "x86" mid-sentence is no label. Hit when the reply has labelled list
#                items ("- **N1**", "N1:", "N1)", "N1.") with a label the operator did not
#                write AND no item reuses an operator label (optionally suffixed: M1.a, M1-b),
#                so a new A1 list beside answers under M1.a still passes. Explanation bullets get no label.
#                Fix: answer under the operator's label (M1.a, M1.b); never invent a letter.
#
# Usage: lint-coordinator-reply.sh [--project DIR] [--operator-msg FILE] [--only RULE[,RULE]] [--skip RULE[,RULE]] [--gloss N] [--why] [file]
# --gloss N sets the carryover threshold; --why prints the matched reference for each carryover hit to stderr.
# --only keeps just the named rules (and skips the slow gh/worktree passes when
# their rule is not named); the Stop hook uses --only bare-list.
# --skip drops the named rules and keeps every other (future rules included); prefer it
# to --only when the intent is "all but X".
# Exit 0 clean, 3 hits (printed to stdout), 2 usage error. Naive on purpose:
# a regex that catches the real incident beats a perfect check nobody runs.
# Fixtures: tests/fixtures/reply-lint/.
set -uo pipefail

PROJECT=""; FILE=""; ONLY=""; SKIP=""; GLOSS=12; WHY=""; OPMSG=""
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) sed -n "3,120p" "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        --project) [ $# -ge 2 ] || { echo "--project needs a value" >&2; exit 2; }; PROJECT="$2"; shift 2 ;;
        --only) [ $# -ge 2 ] || { echo "--only needs a value" >&2; exit 2; }; ONLY=",$2,"; shift 2 ;;
        --only=*) ONLY=",${1#*=},"; shift ;;
        --skip) [ $# -ge 2 ] || { echo "--skip needs a value" >&2; exit 2; }; SKIP=",$2,"; shift 2 ;;
        --skip=*) SKIP=",${1#*=},"; shift ;;
        --gloss) [ $# -ge 2 ] && [[ "$2" =~ ^[0-9]+$ ]] || { echo "--gloss needs a number" >&2; exit 2; }; GLOSS="$2"; shift 2 ;;
        --why) WHY=1; shift ;;
        --operator-msg) [ $# -ge 2 ] || { echo "--operator-msg needs a value" >&2; exit 2; }; OPMSG="$2"; shift 2 ;;
        --operator-msg=*) OPMSG="${1#*=}"; shift ;;
        --project=*) PROJECT="${1#*=}"; shift ;;
        -*) echo "unknown option $1" >&2; exit 2 ;;
        *) [ -z "$FILE" ] || exit 2; FILE="$1"; shift ;;
    esac
done
if [ -n "$FILE" ]; then
    [ -r "$FILE" ] || { echo "cannot read $FILE" >&2; exit 2; }
    text="$(cat "$FILE")"
else
    text="$(cat)"
fi

FENCE_RE='^[[:space:]]*(```|~~~)'   # one fence definition for the main pass and issue_merged_hits
hits="$(printf '%s\n' "$text" | awk -v fence="$FENCE_RE" '
function flush_item(   hit, li, body) {
    li = tolower(item)
    if (item != "") {
        if (li ~ pointer && item !~ cmd_ptr) hits[++n] = "pointer: " first
        else if (item !~ cmd) {
            # Issue #1008: a list item that only describes a change ("the run finished", "3 open PRs")
            # has no verb aimed at the operator, so it needs no command. A Pending line keeps the loose match.
            body = li; sub(/^[[:space:]]*-[[:space:]]+\*\*[a-z][0-9]+\*\*[[:space:]:.-]*/, "", body)
            sub(/^[^a-z0-9]+/, "", body)   # em dash, emoji, bold markers between the label and the verb
            if (ispend ? li ~ verbs_hard : (body ~ ctx_hard || (li !~ /yes\/no/ && body ~ ctx_soft))) hits[++n] = "no-command: " first
        }
    }
    item = ""; first = ""
}
BEGIN {
    back = "(command|commands|step|steps|link|url|snippet|block)s? above|from my (last|previous|earlier) (message|reply)|as (before|above)|see (earlier|above|my (last|previous))|in my (previous|last|earlier)|details in [`]?\\.swarm/needs-you\\.md"
    verbs = "(^|[^a-z])(run|start|copy|click|type|paste|execute|open|edit|apply)([^a-z]|$)"
    verbs_hard = "(^|[^a-z])(copy|click|type|paste|execute|edit|apply)([^a-z]|$)"   # no yes/no or Pending exemption: only run/start/open are exempt (the change itself must be on screen)
    # Operator-aimed verb (issue #1008): at the start of the item body, after clause punctuation, or after
    # then/please/you/can/should/must/and/or, or at the start of a continuation line. "the run finished" and "3 open PRs" do not match.
    lead = "(^|\n[^a-z0-9\n]*|[:;.,(!?] *|(^|[^a-z])(then|please|you|can|should|must|and|or)[[:space:]]+)"
    ctx_hard = lead "(copy|click|type|paste|execute|edit|apply)([^a-z]|$)"
    ctx_soft = lead "(run|start|open|copy|click|type|paste|execute|edit|apply)([^a-z]|$)"
    # An action item names its change: a command, a fence, a URL, a path with an
    # extension (".github/workflows/ci.yml"), file:line, or a quoted phrase to type.
    cmd = "```|`[^`]+`|https://|[A-Za-z0-9_./-]+\\.(ya?ml|kts?|sh|md|json|sql|java|py|html|toml|properties|xml|gradle|env|txt)([^A-Za-z]|$)|[A-Za-z0-9_-]*[./][A-Za-z0-9_./-]*:[0-9]+|\"[^\"]{5,}\""
    # Pointer payload (issue #680): a code span / fence or a file path. A URL or a quoted phrase is not one.
    cmd_ptr = "```|`[^`]+`|[A-Za-z0-9_./-]+\\.(ya?ml|kts?|sh|md|json|sql|java|py|html|toml|properties|xml|gradle|env|txt)([^A-Za-z]|$)|[A-Za-z0-9_-]*[./][A-Za-z0-9_./-]*:[0-9]+"
    # The one incident phrase: the operator is told to do it "yourself" / "on your end".
    pointer = "(^|[^a-z])(yourself|yourselves|(on|at) your (end|side))([^a-z]|$)"
    nothing = "^[[:space:]]*(nothing to do|nothing needed|nothing is needed|nothing needed from you)"
    dono = "^[[:space:]]*(\\*\\*)?do now(\\*\\*)?:"
    pend = "^[[:space:]]*(\\*\\*)?pending your approval(\\*\\*)?:"
    bl = 0; ispend = 0
    infence = 0; item = ""; first = ""; n = 0; nn = 0; nd = 0; np = 0
}
{
    line = $0; l = tolower(line)
    if (line ~ fence) {
        infence = !infence
        if (item != "") item = item "\n" line
        next
    }
    if (infence) { if (item != "") item = item "\n" line; next }
    # issue #1223: a phrase quoted in "straight" or curly double quotes is being discussed, not used.
    # Curly quotes are folded to straight first (byte-wise, so it works in mawk too).
    lq = l; gsub(/“|”/, "\"", lq); gsub(/"[^"]*"/, " ", lq)
    if (lq ~ back) hits[++n] = "backref: " line
    if (line ~ /^[[:space:]]*[0-9]+[.)][[:space:]]/ && !bl++) hits[++n] = "bare-list: " line
    if (line ~ /^[[:space:]]*-[[:space:]]+\*\*([A-Za-z][0-9]+|[a-z]*[0-9]+[a-z]+)\*\*/ || l ~ pend) {
        flush_item(); item = line; first = line; ispend = (l ~ pend)
    } else if (item != "") {
        if (line ~ /^[[:space:]]*$/ || line ~ /^(#|\*\*)/ ) flush_item()
        else item = item "\n" line
    }
    if (l ~ nothing) nn++
    if (l ~ dono) nd++
    if (l ~ pend) np++
}
END {
    flush_item()
    if (nn + nd + np >= 2) hits[++n] = "two-endings: " nn " nothing-line(s), " nd " Do now, " np " Pending your approval"
    for (i = 1; i <= n; i++) print hits[i]
}')"

# stale-window (issue #841): needs the project's worktrees, so it is a bash pass.
stale_window_hits() {
    [ -n "$PROJECT" ] && [ -d "$PROJECT" ] || return 0
    local self_dir lister wt issue f p
    local -A hold_issue=() hold_pr=()
    self_dir="$(cd "$(dirname "$0")" && pwd)"
    lister="$self_dir/list-own-worktrees.sh"
    while IFS= read -r wt; do
        [ -n "$wt" ] && [ -e "$wt/.swarm/sidelined" ] || continue
        issue="$(basename "$wt")"; issue="${issue#wt-issue-}"
        hold_issue[$issue]=1
        for f in "$wt"/.swarm/tasks/status/*.json "$wt"/.swarm/tasks/done/*.json; do
            [ -e "$f" ] || continue
            p="$(jq -r '.pr // empty' "$f" 2>/dev/null)"
            [[ "$p" =~ ^[0-9]+$ ]] && hold_pr[$p]=1
        done
    done < <("$lister" "$PROJECT" 2>/dev/null)
    [ "${#hold_issue[@]}" -gt 0 ] || return 0
    local block n
    while IFS= read -r block; do
        printf '%s' "$block" | tr 'A-Z' 'a-z' \
            | grep -E "(in|into) (its|the|that|their) ((iss-[0-9]+|worker|worker.s) )*(window|pane)" >/dev/null || continue
        while IFS= read -r n; do
            [ -n "$n" ] || continue
            if [ -n "${hold_pr[$n]:-}" ] || [ -n "${hold_issue[$n]:-}" ]; then
                echo "stale-window: ${block:0:200}"; break
            fi
        done < <(printf '%s' "$block" | grep -oiE '(PR[ #/]*|pull/|iss-|#)[0-9]+' | grep -oE '[0-9]+')
    done < <(printf '%s\n' "$text" | awk '
        function out() { if (b != "") print b; b = "" }
        /^[[:space:]]*-[[:space:]]+\*\*([A-Za-z][0-9]+|[a-z]*[0-9]+[a-z]+)\*\*/ { out(); b = $0; next }
        /^[[:space:]]*$/ || /^(#|\*\*)/ { out(); next }
        { if (b != "" && $0 ~ /^[[:space:]]/) b = b " " $0; else { out(); b = $0 } }
        END { out() }')
}
# issue-merged (issue #716): "#N merges" where #N is an issue. Candidates are a
# "#N" within two words of merge/merges/merged/merging on one line (either order,
# "merge conflict" excluded, fenced lines skipped); each distinct N is resolved
# with `gh api repos/{owner}/{repo}/issues/N` (run in --project, else the cwd) and
# flagged only when GitHub says it is not a pull request. A lookup that fails
# (offline, 404, no gh) never flags: the rule only fires on a confirmed issue.
issue_merged_hits() {
    command -v gh >/dev/null 2>&1 || return 0
    local w='[A-Za-z0-9_'"'"'-]+' mw='merg(e|es|ed|ing)' line n verdict looked=0
    local -A is_issue=(); local t0=$SECONDS
    local pf="(PR|pull[[:space:]]+request)[[:space:]]+for"
    local fwd="(${pf}[[:space:]]+)?#[0-9]+([[:space:]]+$w){0,2}[[:space:]]+$mw([^A-Za-z]|\$)"
    local rev="(^|[^A-Za-z])$mw([[:space:]]+$w){0,2}[[:space:]]+#[0-9]+"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        local cands body; body="$(printf '%s\n' "$line" | sed -E "s/${mw}[[:space:]]+conflicts?//Ig")"
        # Dropped: "merge conflict" (stripped first), "the fix PR for #N merges" (the suggested wording), and
        # a rev match whose gap crosses a conjunction ("PR #1913 merges and #1910 closes").
        cands="$( { printf "%s\n" "$body" | grep -oiE "$fwd" | grep -viE "^$pf" | grep -oE '#[0-9]+'
                    printf "%s\n" "$body" | grep -oiE "$rev" | grep -viE "[[:space:]](and|or|but|then|while|which|that)[[:space:]]|${pf}[[:space:]]+#" | grep -oE '#[0-9]+$'; } | tr -d "#" | sort -un)"
        local hit=0
        while IFS= read -r n; do
            [ -n "$n" ] || continue
            if [ -z "${is_issue[$n]+x}" ]; then
                [ "$looked" -lt 10 ] && [ $((SECONDS - t0)) -lt 15 ] || continue    # cap: 10 calls and 15s in total per reply (the Stop hook gets 60s)
                looked=$((looked + 1))
                verdict="$( cd "${PROJECT:-.}" 2>/dev/null && timeout 5 gh api "repos/{owner}/{repo}/issues/$n" --jq '.pull_request != null' 2>/dev/null )" || verdict=""
                case "$verdict" in false) is_issue[$n]=1 ;; *) is_issue[$n]=0 ;; esac
            fi
            [ "${is_issue[$n]}" = 1 ] && hit=1
        done <<<"$cands"
        [ "$hit" = 1 ] && echo "issue-merged: $line"
    done < <(printf '%s\n' "$text" | awk -v fence="$FENCE_RE" '$0 ~ fence { f = !f; next } !f')
}

# open_labels (issue #1046 E): the labels of the open items in the standing list
# (<project>/.swarm/needs-you.jsonl), space-separated, lowercase. A reply may cite one of
# these by its label without restating the item: the operator sees the full item in the
# standing list, and the reply carries only new items and changed status.
open_labels() {
    local store="${PROJECT:+$PROJECT/.swarm/needs-you.jsonl}"
    [ -n "$store" ] && [ -s "$store" ] || return 0
    jq -rs '[.[] | select(.done != true) | .label | ascii_downcase] | join(" ")' "$store" 2>/dev/null || true
}

# carryover (issue #646): see the rule text in the header. Fenced lines are skipped; code
# spans and URLs are blanked before matching so a command or link never reads as a label.
carryover_hits() {
    printf '%s\n' "$text" | awk -v fence="$FENCE_RE" -v gloss="$GLOSS" -v dbg="$WHY" -v known="$(open_labels)" '
    function nwords(s,   a) { return split(s, a, /[ \t]+/) - (s ~ /^[ \t]/) - (s ~ /[ \t]$/) }
    function skip_label(t) { return t ~ /^(q[1-4]|s3|v[0-9]+|x[0-9]+|p[0-3]|i18n|l10n)$/ }
    BEGIN {
        # labels open in the standing list count as defined (issue #1046 E)
        nk = split(known, K, " "); for (k = 1; k <= nk; k++) def[K[k]] = 1
        phrase = "§ ?[0-9]|from earlier|carried over|carry-over|carryover|as noted|noted (earlier|above|before)|as (discussed|mentioned)|(mentioned|discussed|described|listed) (earlier|before|previously)|(from|in) (an |the )?(earlier|previous|prior|last) (digest|report|reply|wake|session)"
        # A label is a letter+digits (A12, B3) and only counts with a reference cue: after "your" /
        # "see" / "per", or bare at the start of a line. Mid-sentence "H2 database", "p95", "G1 GC" are not labels.
        lab = "(^|[^A-Za-z0-9_#/.-])(your|see|per) [A-Za-z][0-9]{1,2}([^A-Za-z0-9_]|$)"
        lead = "^[A-Za-z][0-9]{1,2}($|[,;)]| (below|above|earlier|please|again|too|and|plus|is|was|still)([^A-Za-z]|$))"
    }
    $0 ~ fence { inf = !inf; next }
    inf { next }
    {
        raw = $0; c = $0
        gsub(/`[^`]*`/, " ", c); gsub(/https?:\/\/[^ )>\]]*/, " ", c)
        n++; R[n] = raw; C[n] = c
        # definitions: a line that starts with the label, or an inline "X:" / "X (" / "X —"
        s = c; sub(/^[ \t>|*#-]+/, "", s); gsub(/\*\*/, "", s)
        if (match(s, /^[A-Za-z][0-9]{0,2}([)\].:|]|[ ]*[—–=-]|$)/) || raw ~ /^[ \t>-]*\*\*[A-Za-z][0-9]{0,2}([ *:.)]|$)/) {
            d = s; sub(/[^A-Za-z0-9].*$/, "", d); def[tolower(d)] = 1
        }
        t = c
        while (match(t, /(^|[^A-Za-z0-9_])[A-Za-z][0-9]{0,2}[ ]?(:|\(|[—–=]|--| - )/)) {
            d = substr(t, RSTART, RLENGTH); gsub(/^[^A-Za-z]+|[^A-Za-z0-9].*$/, "", d); def[tolower(d)] = 1
            t = substr(t, RSTART + RLENGTH)
        }
    }
    END {
        for (i = 1; i <= n; i++) {
            c = C[i]; l = tolower(c); bad = 0; why = ""; others = 0
            # explanation available: the other words on this line, plus the block it introduces
            # when it ends in a colon ("Needs you (carried over):" then the restated items)
            ctx = 0
            if (c ~ /:(\*\*)?[ \t]*$/) {
                for (j = i + 1; j <= n && C[j] ~ /^[ \t]*$/; j++) ;
                for (; j <= n && C[j] !~ /^[ \t]*$/ && ctx < 200; j++) ctx += nwords(C[j])
            }
            if (match(l, phrase)) { bad = 1; why = "phrase: " substr(l, RSTART, RLENGTH); others = nwords(substr(l, 1, RSTART - 1) " " substr(l, RSTART + RLENGTH)) }
            else others = nwords(c) - 1
            t = l
            while (!bad && match(t, lab)) {
                d = substr(t, RSTART, RLENGTH); sub(/^.*(your|see|per) /, "", d); gsub(/[^A-Za-z0-9]/, "", d)
                if (!skip_label(tolower(d)) && !(tolower(d) in def)) { bad = 1; why = "label: " d }
                t = substr(t, RSTART + RLENGTH - 1)
            }
            # a same-letter range of list labels ("M1-M3") is a reference too
            if (!bad && match(l, /(^|[^a-z0-9_#\/.-])[a-z][0-9]{1,2}(–|-)[a-z][0-9]{1,2}([^a-z0-9_]|$)/)) {
                t = substr(l, RSTART, RLENGTH); gsub(/^[^a-z]+|[^a-z0-9]+$/, "", t); d = substr(t, 1, 1)
                if (d == substr(t, index(t, "-") + 1, 1) && !(d in def) && !(substr(t, 1, index(t, "-") - 1) in def)) { bad = 1; why = "label-range: " t }
            }
            s = c; sub(/^[ \t>|*#-]+/, "", s); gsub(/\*\*/, "", s)
            if (!bad && match(s, lead)) {
                d = s; sub(/[^A-Za-z0-9].*$/, "", d)
                if (!skip_label(tolower(d)) && !(tolower(d) in def)) { bad = 1; why = "label: " d }
            }
            t = c
            if (!bad && match(t, /(^|[^A-Za-z0-9])[A-H](–|-)[A-H]([^A-Za-z0-9]|$)/)) {
                d = substr(t, RSTART, RLENGTH); gsub(/^[^A-H]+/, "", d); d = tolower(substr(d, 1, 1))
                if (!(d in def)) { bad = 1; why = "range: " d }
            }
            if (!bad && (match(t, /(option|item|choice|pick|follow-ups?|your) [A-H]([^A-Za-z0-9]|$)/) || match(t, /[(,;:—-] ?[A-H] recommended/) || match(t, /your [a-z]\)/))) {
                d = substr(t, RSTART, RLENGTH); gsub(/ recommended/, "", d); gsub(/[^A-Za-z]*$/, "", d); gsub(/^.* /, "", d); d = tolower(d)
                if (!(d in def)) { bad = 1; why = "ref: " d }
            }
            if (bad && others + ctx < gloss) { print "carryover: " R[i]; if (dbg) print "  why " why " (" others "+" ctx " words)" > "/dev/stderr" }
        }
    }'
}

# lede-identifier (issue #979): see the rule text in the header.
lede_hits() {
    printf '%s\n' "$text" | awk -v fence="$FENCE_RE" '
    function isid(w,   b) {
        if (w ~ /^`/ || w ~ /^#[0-9]+/) return 1
        b = w; gsub(/^[("\[*]+|[)"\]*,;:!?.]+$/, "", b)
        if (b ~ /^`/ || b ~ /^#[0-9]+$/) return 1
        if (b ~ /\// || b ~ /[A-Za-z0-9_-]\.(sh|md|json|ya?ml|kts?|sql|java|py|html|toml|xml|gradle|env|txt|jsonl|log)$/) return 1
        if (b ~ /^[A-Z][A-Z0-9]*(_[A-Z0-9]+)+$/) return 1
        if (b ~ /^[0-9a-f]{7,40}$/ && b ~ /[0-9]/ && b ~ /[a-f]/) return 1
        return 0
    }
    function plain(w,   b) {
        b = tolower(w); gsub(/[^a-z0-9]/, "", b)
        if (b == "" || b ~ /[0-9]/) return 0
        return !(b in skip)
    }
    BEGIN {
        n = split("pr prs issue issues migration migrations script scripts commit commits branch worker workers file files sha pull request the a an and or of to for in on at is are was were with from by", s, " ")
        for (i = 1; i <= n; i++) skip[s[i]] = 1
    }
    $0 ~ fence { inf = !inf; next }
    inf || $0 ~ /^[[:space:]]*$/ { next }
    done { next }
    {
        line = $0
        if (!seen_woke && tolower(line) ~ /^[[:space:]*_>-]*woke for:/) { seen_woke = 1; next }
        done = 1
        sub(/^[[:space:]>#*_-]+/, "", line); sub(/^[A-Za-z][0-9]{1,2}[*:.)]+[[:space:]]+/, "", line)   # list bullet and its A1 label
        # cut at the first ". " that is not the end of "e.g." / "i.e."
        cut = 0; rest = line; off = 0
        while (match(rest, /\. /)) {
            pre = tolower(substr(line, 1, off + RSTART))
            if (pre !~ /(e\.g|i\.e)\.$/) { cut = off + RSTART; break }
            off += RSTART + 1; rest = substr(line, off + 1)
        }
        if (cut) line = substr(line, 1, cut)
        else sub(/\.[[:space:]]*$/, "", line)
        nw = split(line, w, /[[:space:]]+/); pl = 0
        for (i = 1; i <= nw && i <= 6; i++) {
            if (isid(w[i])) { if (pl < 2) print "lede-identifier: " $0; break }
            if (plain(w[i])) pl++
        }
    }'
}

# lede-action-trailing (issue #1085): see the rule text in the header.
action_lede_hits() {
    printf '%s\n' "$text" | awk -v fence="$FENCE_RE" '
    BEGIN {
        verbs = "(started|queued|filed|dispatched|merged|opened|requeued|launched|kicked off|spawned|sent|posted|pushed|closed|fixed|restarted|paused)"
        act = "(^|[^a-z])i(\047ve|’ve| have)?( just)? " verbs "([^a-z]|$)"
    }
    $0 ~ fence { inf = !inf; next }
    inf { next }
    {
        if (!para && $0 ~ /^[[:space:]]*$/) next
        if (!para && !seen_woke && tolower($0) ~ /^[[:space:]*_>-]*woke for:/) { seen_woke = 1; next }
        if ($0 ~ /^[[:space:]]*$/) exit            # end of the first paragraph
        if ($0 ~ /^[[:space:]]*(#|\||```)/) exit    # heading, table: no prose lede
        para = para (para == "" ? "" : " ") $0
    }
    END {
        if (para == "") exit
        n = split(para, s, /[.!?] /)
        lead = 1
        if (split(s[1], w, /[[:space:]]+/) <= 3) lead = 2    # "Yes." answers, the next sentence is the lede
        for (i = 1; i <= lead && i <= n; i++) if (tolower(s[i]) ~ act) exit   # action already in the lede
        for (i = lead + 1; i <= n; i++) if (tolower(s[i]) ~ act) { print "lede-action-trailing: " s[i]; exit }
    }'
}

# repeat-item (issue #980): see the rule text in the header.
repeat_hits() {
    printf '%s\n' "$text" | awk -v fence="$FENCE_RE" '
    function start(kind, label, line) { n++; kind_[n] = kind; label_[n] = label; txt[n] = line; cur = n }
    BEGIN {
        dono = "^[[:space:]]*(\\*\\*)?do now(\\*\\*)?:"
        pend = "^[[:space:]]*(\\*\\*)?pending your approval(\\*\\*)?:"
    }
    $0 ~ fence { inf = !inf; next }
    inf { next }
    {
        l = tolower($0)
        if ($0 ~ /^[[:space:]]*$/ || $0 ~ /^#/) { cur = 0; next }
        if ($0 ~ /^[[:space:]]*-[[:space:]]+\*\*([A-Za-z][0-9]+|[a-z]*[0-9]+[a-z]+)\*\*/) {
            lab = $0; sub(/^[[:space:]]*-[[:space:]]+\*\*/, "", lab); sub(/\*\*.*$/, "", lab)
            start("L", lab, $0)
        } else if (l ~ dono) start("D", "Do now", $0)
        else if (l ~ pend) start("P", "Pending your approval", $0)
        else if (cur && $0 ~ /^[[:space:]]/) txt[cur] = txt[cur] "\n" $0
        else cur = 0
    }
    END {
        # ref[i, num] = owner/repo for a URL ref, "-" for a bare #N. A URL names its repo, so
        # #972 in two repos is two items; a bare #N matches any repo (the URL form may be
        # elsewhere in the reply).
        for (i = 1; i <= n; i++) {
            nu = 0; t = txt[i]; delete ku; delete kh
            while (match(t, /https:\/\/github\.com\/[^ \/]+\/[^ \/]+\/(pull|issues)\/[0-9]+/)) {
                m = substr(t, RSTART, RLENGTH); nm = m; sub(/^.*\//, "", nm)
                sub(/^https:\/\/github\.com\//, "", m); sub(/\/(pull|issues)\/.*$/, "", m)
                ku[nm] = m; nu++
                t = substr(t, RSTART + RLENGTH)
            }
            t = txt[i]; gsub(/https?:\/\/[^ )>\]]*/, " ", t)
            while (match(t, /#[0-9]+/)) { kh[substr(t, RSTART + 1, RLENGTH - 1)] = "-"; t = substr(t, RSTART + RLENGTH) }
            if (nu) { for (k in ku) { ref[i, k] = ku[k]; nums[k] = 1 } }
            else { for (k in kh) { ref[i, k] = "-"; nums[k] = 1 } }
        }
        for (k in nums) {
            names = ""; c = 0
            for (i = 1; i <= n; i++) {
                if (!((i, k) in ref)) continue
                hit = 0
                for (j = 1; j <= n; j++) {
                    if (j == i || !((j, k) in ref)) continue
                    if (ref[i, k] == "-" || ref[j, k] == "-" || ref[i, k] == ref[j, k]) { hit = 1; break }
                }
                if (hit) { c++; names = names (c > 1 ? ", " : "") label_[i] }
            }
            if (c >= 2) out[++m2] = sprintf("repeat-item: #%s is asked for %d times (%s)", k, c, names)
        }
        for (i = 1; i <= m2; i++) print out[i]
    }'
}


# offer-to-act (issue #981): see the rule text in the header.
# Coordinator-runnable commands (prompts/coordinator.md "Act, then report": cheap, reversible steps that
# touch nothing live are done, not handed over; "Auto-merge low/medium/high-risk PRs": the coordinator
# merges with --auto-low / --auto-medium / --auto-high). One ERE per entry, matched at the start of a command
# segment. Anything not matching (sm / swarm-merge.sh without an auto flag, sudo, tmux kill-window,
# watcher-check.sh --pause, git push, unknown commands) is operator-only and clears the block.
OFFER_ALLOW=(
    'gh issue (comment|edit|close|create|label)'                  # filing, commenting, relabeling: "Act, then report"
    'gh label create'                                             # a label is a cheap, reversible repo setting
    'gh pr comment'                                               # a comment touches nothing live
    '([^[:space:]]*/)?scripts/requeue\.sh'                        # requeue = write a brief into the inbox
    '([^[:space:]]*/)?scripts/provision-worker\.sh'               # provisioning a worktree is coordinator work
    '([^[:space:]]*/)?scripts/needs-you\.sh'                      # the coordinator owns the needs-you store
    'mv \.swarm/'                                                 # inbox/outbox housekeeping inside .swarm
    '(sm|([^[:space:]]*/)?(scripts/)?swarm-merge\.sh)[[:space:]].*--auto-(low|medium|high)'   # the "Auto-merge" gates run these
)
offer_hits() {
    local allow; allow="$(IFS='|'; printf '%s' "${OFFER_ALLOW[*]}")"
    # ENVIRON, not -v: -v would eat the backslashes in the patterns.
    printf '%s\n' "$text" | OFFER_RE="$allow" awk -v fence="$FENCE_RE" '
    function flush(   i, k, nseg, seg, s, parts, np, j, ok, cmds) {
        if (blk == "") return
        ok = 1; cmds = 0
        gsub(/\\\n/, " ", blk)
        nseg = split(blk, seg, /\n/)
        for (i = 1; i <= nseg; i++) {
            s = seg[i]; sub(/^[ \t]+/, "", s)
            if (s == "" || s ~ /^#/) continue
            gsub(/"[^"]*"/, "\"\"", s); gsub(/\047[^\047]*\047/, "\047\047", s)   # quoted text may hold ; or &&; per line so a stray apostrophe cannot span lines
            sub(/^\$ /, "", s)
            gsub(/&&|\|\||;|\|/, "\n", s)
            np = split(s, parts, /\n/)
            for (j = 1; j <= np; j++) {
                k = parts[j]; gsub(/^[ \t]+|[ \t]+$/, "", k)
                if (k == "" || k ~ /^cd [^ ]+$/) continue
                cmds++
                if (k !~ ("^(" ENVIRON["OFFER_RE"] ")([ \t]|$)")) ok = 0
            }
        }
        if (ok && cmds > 0) print "offer-to-act: " firstcmd
        blk = ""; firstcmd = ""
    }
    BEGIN {
        dono = "^[[:space:]]*(\\*\\*)?do now(\\*\\*)?:"
        pend = "^[[:space:]]*(\\*\\*)?pending your approval(\\*\\*)?:"
    }
    $0 ~ fence {
        if (inf) { inf = 0; flush(); if (ctx == "D") ctx = ""; next }
        inf = 1; collect = (ctx != ""); blk = ""; firstcmd = ""; next
    }
    inf { if (collect) { if (blk != "") blk = blk "\n"; blk = blk $0; if (firstcmd == "" && $0 !~ /^[ \t]*(#|$)/) firstcmd = $0 } ; next }
    {
        l = tolower($0)
        if ($0 ~ /^#/ || l ~ pend) ctx = ""
        else if (l ~ dono) { ctx = "D"; blank = 0 }
        else if ($0 ~ /^[[:space:]]*-[[:space:]]+\*\*([A-Za-z][0-9]+|[a-z]*[0-9]+[a-z]+)\*\*/) ctx = "L"
        else if ($0 ~ /^[[:space:]]*$/) { if (ctx == "L") ctx = ""; blank = 1 }
        else if (ctx == "D" && blank) ctx = ""   # a new prose paragraph after Do now ends it
        else if (ctx == "L" && $0 !~ /^[[:space:]]/) ctx = ""
    }'
}
# ask-not-listed (issue #1017): see the rule text in the header.
ask_hits() {
    printf '%s\n' "$text" | awk -v fence="$FENCE_RE" -v known="$(open_labels)" '
    $0 ~ fence { inf = !inf; next }
    inf { next }
    {
        l = tolower($0)
        if (l !~ /^[[:space:]]*(\*\*)?(pending your approval)(\*\*)?:/) next
        if (l ~ /nothing (needed|to do)/) next
        if ($0 ~ /(^|[^A-Za-z0-9])[A-Z][0-9]+([^A-Za-z0-9]|$)/) next        # list option or no-URL Needs-you label
        if ($0 ~ /(^|[^A-Za-z0-9])[0-9]{3,}[a-ce-gi-ln-rt-z]([^A-Za-z0-9]|$)/) next   # PR-derived Needs-you label (1042a); not a duration unit s/m/h/d (#1123)
        ref = l; gsub(/(lines?|rows?|steps?|items?|col(umn)?s?|pages?|numbers?|no\.?) #[0-9]+/, " ", ref)   # "line #42" is no PR reference (#1123)
        if (ref ~ /#[0-9]{2,}|\/(pull|issues)\/[0-9]+/) next                    # a PR or issue by number (issue #1080)
        nk = split(known, K, " "); for (k = 1; k <= nk; k++) if (l ~ ("(^|[^a-z0-9])" K[k] "([^a-z0-9]|$)")) next   # any open standing-list label (#1126)
        print "ask-not-listed: " $0
    }'
}
# mixed-labels (issue #1080): see the rule text in the header.
mixed_label_hits() {
    printf '%s\n' "$text" | awk -v fence="$FENCE_RE" '
    $0 ~ fence { inf = !inf; next }
    inf { next }
    {
        line = $0
        gsub(/`[^`]*`/, " ", line); gsub(/https?:\/\/[^ )]*/, " ", line)
        # list labels: a bullet that starts with "**A1**"
        if (match(line, /^[[:space:]]*[-*][[:space:]]+\*\*[A-Z][0-9]+\*\*/)) {
            t = substr(line, RSTART, RLENGTH); gsub(/[^A-Z0-9]/, "", t); lst[t] = 1
        }
        # PR-derived Needs-you labels (3376a): digits then letters, never after # or /
        while (match(line, /(^|[^A-Za-z0-9#\/.-])[0-9]{3,}[a-ce-gi-ln-rt-z]([^A-Za-z0-9]|$)/)) {
            t = substr(line, RSTART, RLENGTH); gsub(/[^A-Za-z0-9]/, "", t); pr[t] = 1
            line = substr(line, RSTART + RLENGTH - 1)
        }
    }
    END {
        for (k in lst) nl++
        for (k in pr) np++
        if (nl > 0 && np > 0) print "mixed-labels: " nl " list label(s) and " np " PR-derived Needs-you label(s) in one reply; cite the ask by its list option or by its PR number, not both schemes"
        else if (nl + np > 6) print "mixed-labels: " nl + np " distinct labels in one reply (about 4 per screen is the budget); fold or park the rest"
    }'
}
dup_label_hits() {
    printf '%s\n' "$text" | awk -v fence="$FENCE_RE" '
    $0 ~ fence { inf = !inf; next }
    inf { next }
    {
        line = $0
        if (line ~ /^[[:space:]]*\*\*[A-Z]\.[[:space:]].*:\*\*/) next   # digest list heading "**A. Needs you:**"
        if (match(line, /^[[:space:]]*[-*][[:space:]]+\*\*[A-Z][A-Z]+[0-9]+\*\*/)) {   # "- **AG2**": session counter past Z (#1080)
            lab = substr(line, RSTART, RLENGTH); gsub(/[^A-Z0-9]/, "", lab)
            print "dup-label: two-letter label " lab " (letters restart at A every reply): " line
            next
        }
        if (!match(line, /^[[:space:]]*([-*][[:space:]]+)?(\*\*)?[A-Z][0-9]*[.):]?(\*\*)?([[:space:]]|$)/)) next
        head = substr(line, RSTART, RLENGTH)
        lab = head; gsub(/[^A-Z0-9]/, "", lab)
        if (lab == "") next
        if (head !~ /^[[:space:]]*[-*][[:space:]]/ && head !~ /\*\*/ && head !~ /[A-Z][0-9]*[.)]/) next
        if (lab ~ /^[A-Z]$/ && head !~ /^[[:space:]]*[-*][[:space:]]+\*\*/ && head !~ /[A-Z][.)]/) next
        if (lab ~ /^[A-Z]$/) { print "dup-label: bare letter " lab " (use " lab "1, " lab "2...): " line }
        if (lab in seen) print "dup-label: " lab " used twice: " line
        seen[lab] = 1
    }'
}
# label-not-reused (issue #1074): see the rule text in the header.
label_reuse_hits() {
    [ -n "$OPMSG" ] && [ -r "$OPMSG" ] || return 0
    local labels
    labels="$(grep -oiE '^[[:space:]]*([-*][[:space:]]+)?(\*\*)?[A-Za-z][0-9]+([^A-Za-z0-9]|$)' "$OPMSG" | grep -oE '[A-Za-z][0-9]+' | tr 'a-z' 'A-Z' | sort -u | paste -sd, -)"
    [ -n "$labels" ] || return 0
    printf '%s\n' "$text" | awk -v fence="$FENCE_RE" -v ops=",$labels," '
    $0 ~ fence { inf = !inf; next }
    inf { next }
    {
        line = $0
        if (!match(line, /^[[:space:]]*([-*][[:space:]]+)?(\*\*)?[A-Za-z][0-9]+([.-][a-z]+)?[.):]?(\*\*)?([[:space:]]|$)/)) next
        head = substr(line, RSTART, RLENGTH)
        if (head !~ /^[[:space:]]*[-*][[:space:]]/ && head !~ /\*\*/ && head !~ /[.):]/) next   # bare "H2 is slow" is prose
        lab = head; sub(/^[^A-Za-z]*/, "", lab); match(lab, /^[A-Za-z][0-9]+/); lab = toupper(substr(lab, 1, RLENGTH))
        if (index(ops, "," lab ",") > 0) reused = 1
        else miss[++nm] = "label-not-reused: " lab " is not one of the operator\x27s labels (" substr(ops, 2, length(ops) - 2) "); answer under theirs (e.g. " substr(ops, 2, index(substr(ops, 2), ",") - 1) ".a): " line
    }
    END { if (!reused) for (i = 1; i <= nm; i++) print miss[i] }'
}
# quiet-stale (issue #1091): a one-line quiet wake may say the Needs-you list is unchanged only while
# the open list's content signature (`needs-you.sh signature`) matches .swarm/needs-you.rendered, which the
# last full `needs-you.sh render` wrote. Timestamp-only rewrites (`verify`) don't change it. Needs --project;
# with no stamp the rule stays silent.
quiet_stale_hits() {
    [ -n "$PROJECT" ] || return 0
    local stamp="$PROJECT/.swarm/needs-you.rendered" now
    [ -f "$stamp" ] || return 0
    now="$("$(dirname "${BASH_SOURCE[0]}")/needs-you.sh" signature --project "$PROJECT" 2>/dev/null)" || return 0
    [ -n "$now" ] && [ "$now" != "$(cat "$stamp")" ] || return 0
    printf '%s\n' "$text" | awk -v fence="$FENCE_RE" '
    $0 ~ fence { inf = !inf; next }
    inf { next }
    tolower($0) ~ /(needs[- ]you|list)[^.]{0,30}unchanged|unchanged \([0-9]+ items?\)/ {
        print "quiet-stale: list changed since the last full render; paste needs-you.sh render: " $0; exit
    }'
}
want() { { [ -z "$ONLY" ] || [[ "$ONLY" == *",$1,"* ]]; } && ! [[ "$SKIP" == *",$1,"* ]]; }
stale=""; issue=""; carry=""; lede=""; actlede=""; repeat=""; offer=""; ask=""; dup=""; reuse=""; quiet=""; mixed=""
want stale-window && stale="$(stale_window_hits)"
want issue-merged && issue="$(issue_merged_hits)"
want carryover && carry="$(carryover_hits)"
want lede-identifier && lede="$(lede_hits)"
want lede-action-trailing && actlede="$(action_lede_hits)"
want repeat-item && repeat="$(repeat_hits)"
want offer-to-act && offer="$(offer_hits)"
want ask-not-listed && ask="$(ask_hits)"
want dup-label && dup="$(dup_label_hits)"
want label-not-reused && reuse="$(label_reuse_hits)"
want quiet-stale && quiet="$(quiet_stale_hits)"
want mixed-labels && mixed="$(mixed_label_hits)"
all="$(printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' "$hits" "$stale" "$issue" "$carry" "$lede" "$actlede" "$repeat" "$offer" "$ask" "$dup" "$reuse" "$quiet" "$mixed" | sed '/^$/d')"
if [ -n "$ONLY" ]; then
    all="$(printf '%s\n' "$all" | awk -v only="$ONLY" '{ split($0, p, ":"); if (index(only, "," p[1] ",")) print }')"
fi
if [ -n "$SKIP" ]; then
    all="$(printf '%s\n' "$all" | awk -v skip="$SKIP" '{ split($0, p, ":"); if (!index(skip, "," p[1] ",")) print }')"
fi
[ -z "$all" ] && exit 0
printf '%s\n' "$all"
exit 3
