#!/usr/bin/env bash
# Adapter: scripts/lint-coordinator-reply.sh text hits -> JSON lines.
# Checks: backref, no-command, pointer, two-endings, stale-window (needs CHECKS_PROJECT=DIR), issue-merged (needs gh), carryover, lede-identifier, repeat-item, offer-to-act, ask-not-listed (the last four warn-only, issues #979 #980 #981 #1017).
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../_lib.sh"
FILE="$1"
args=(); [ -n "${CHECKS_PROJECT:-}" ] && args=(--project "$CHECKS_PROJECT")
[ -n "${CHECKS_SKIP_RULES:-}" ] && args+=(--skip "$CHECKS_SKIP_RULES")
out="$("$HERE/../../lint-coordinator-reply.sh" "${args[@]}" "$FILE")"; ec=$?
[ "$ec" -eq 0 ] || [ "$ec" -eq 3 ] || exit "$ec"
while IFS= read -r hit; do
    [ -n "$hit" ] || continue
    id="${hit%%: *}"; text="${hit#*: }"
    case "$id" in
        backref) msg="action points at text that is not on the screen; repeat it inline" ;;
        no-command) msg="action item says run/click/type but carries no command, code span or URL" ;;
        pointer) msg="item tells the operator to act \"yourself\" / \"on your end\" with no code span or file path; name the change (file, line, before/after) or the command" ;;
        two-endings) msg="reply has more than one closing line; end with exactly one" ;;
        stale-window) msg="sends the operator to a worker window that does not exist (on hold); use the coordinator" ;;
        issue-merged) msg="an issue cannot merge; say \"the fix PR for #N merges\" or \"#N closes\"" ;;
        carryover) msg="refers to a carried-over item by a label not open in the standing list, section number or \"from earlier\" without restating it; say what it is, the options and your recommendation here" ;;
        lede-identifier) emit "$id" warn "$(find_line "$FILE" "$text")" "$text" "first sentence leads with an identifier (#N, path, code span, ENV_VAR, sha); say the outcome in plain words first"; continue ;;
        repeat-item) emit "$id" warn "$(find_line "$FILE" "$text")" "$text" "the same issue/PR is asked for in more than one item; merge them into one item or say why they differ"; continue ;;
        offer-to-act) emit "$id" warn "$(find_line "$FILE" "$text")" "$text" "every command in this block is one the coordinator may run itself; run it and report instead of handing it over"; continue ;;
        ask-not-listed) emit "$id" warn "$(find_line "$FILE" "$text")" "$text" "an operator ask typed in reply text: file it with needs-you.sh add --check and cite its label"; continue ;;
        *) msg="see scripts/lint-coordinator-reply.sh" ;;
    esac
    emit "$id" error "$(find_line "$FILE" "$text")" "$text" "$msg"
done <<<"$out"
exit 0
