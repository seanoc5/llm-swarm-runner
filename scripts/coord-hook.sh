#!/usr/bin/env bash
# coord-hook.sh — Claude Code hook for the coordinator session (issue #666).
#
# Installed by coordinator-claude.sh via `claude --settings` when
# COORD_HOOK_STATE=1, so it runs for the coordinator process only — never
# for workers or for an operator's ad-hoc `claude` in the same project.
#
# Two jobs, both replacing a screen read in coordinator-watch.sh:
#
#   1. State file. Writes "<state> <epoch>" to .swarm/coordinator-state:
#        UserPromptSubmit -> busy     (a turn started)
#        Stop             -> idle     (the turn ended)
#        Notification     -> waiting  (permission / idle prompt)
#      The watcher reads it instead of matching spinner text on the pane.
#
#   2. Doorbell at turn end. On Stop, if coord-inbox/ holds items newer than
#      the last ring, the hook returns {"decision":"block","reason":<nudge>}
#      and Claude Code continues the turn with the nudge as input — nothing
#      is typed into the composer, so a half-typed operator draft is never
#      at risk. The ring is recorded in .swarm/coord-hook-rang so the
#      watcher treats that wake as delivered instead of pasting it again.
#      stop_hook_active=true (we already rang once this turn end) never
#      rings again, so this cannot loop.
#
#   2b. Dead-watcher WARN (issue #756). On Stop, if watcher-check.sh says this
#      project's coordinator-watch.sh is gone (and not stopped on purpose),
#      the WARN with the restart command rides the doorbell or is sent on its
#      own, at most once per WATCHER_DEAD_WARN_SECS (default 1800), so the
#      coordinator's next turn shows it and tells the operator.
#
#   3. Inbox waiter (COORD_INBOX_WAITER=1). An idle coordinator fires no
#      hooks, so coord-inbox-wait.sh runs as its background shell and wakes
#      it when an item lands. When no waiter is running, Stop asks the
#      coordinator to arm one (appended to the doorbell, or on its own).
#      An ask the coordinator hasn't answered (the waiter deletes
#      coord-waiter-asked when it arms) isn't repeated for
#      COORD_INBOX_WAITER_ASK_SECS, so a coordinator that can't arm it
#      never loops.
#
#   4. Split mode (COORD_MODE=split in .swarm/.env, issue #767). The session is a conversation
#      nobody wakes, so Stop never rings and never asks for a waiter. On
#      UserPromptSubmit the hook adds one line of context when
#      .swarm/needs-you.md changed since it last told the operator's session,
#      and clears the 📥 window flag (see _coord-split.sh). The same hook
#      prepends the dead-watcher WARN (2b) on every operator message while the
#      watcher is dead (issue #779); Stop never reaches it. Active even with
#      COORD_HOOK_STATE=0; state-file writes still need COORD_HOOK_STATE=1.
#
#      Also one line "Jobs finished since your last message: <label> exit N (log ...)"
#      per new .swarm/jobs/*.json written by watch-job.sh (issue #1189).
#
#   5. Reply lint (issue #798, ADR 0007). On Stop, the coordinator's last reply
#      goes through lint-coordinator-reply.sh: an action item that points at
#      text off the screen ("command above", "details in .swarm/needs-you.md"),
#      a run/start/click item with no command or URL, or two closing lines
#      blocks the stop once with the findings; the coordinator answers with a
#      short "Correction:" of only the failing lines, not a reprint (issue #1008;
#      needs-you.sh render only if the whole screen changed). Every hit is counted in
#      events.log: coord.reply_lint.hit (blocked) / coord.reply_lint.unfixed
#      (still failing after the nudge; stop_hook_active, so no second block).
#      COORD_REPLY_LINT=0 turns it off. Runs in split mode too.
#      The lede-identifier rule (#979) only warns: it logs coord.reply_lint.hit rules=lede-identifier
#      and never blocks unless COORD_REPLY_LINT_LEDE=block (off drops it; default warn). repeat-item (#980) is the same via COORD_REPLY_LINT_REPEAT, offer-to-act (#981) via COORD_REPLY_LINT_OFFER.
#
#   6. Hand-written Needs-you list and stale prompt (issue #964). On Stop (once
#      per reply chain) and, in split mode, on UserPromptSubmit: if
#      .swarm/needs-you.md was not produced by needs-you.sh (needs-you.sh check
#      exits 3: no .jsonl, or a body that differs), the coordinator is told to
#      rebuild it with `needs-you.sh add` (events.log: coord.needs_you.handwritten);
#      if prompts/coordinator*.md changed since the session started
#      (.swarm/coord-prompt.sha, written by coordinator-claude.sh), it is told
#      once per change to re-read its prompt (coord.prompt.stale).
#
# Fails open: any error leaves the hook silent (exit 0, no output), which
# Claude Code treats as "no opinion" — the watcher then falls back to its
# screen-based checks because the state file goes stale.

set -uo pipefail

event="${1:-}"
input="$(cat 2>/dev/null || true)"
# shellcheck source=scripts/_coord-split.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_coord-split.sh"
project="${CLAUDE_PROJECT_DIR:-$PWD}"
here_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
hook_state=0; [ "${COORD_HOOK_STATE:-0}" = "1" ] && hook_state=1
split=0; [ "$(coord_mode "$project")" = "split" ] && split=1
lint_on=1; [ "${COORD_REPLY_LINT:-1}" = "0" ] && lint_on=0
[ "$hook_state" = "1" ] || [ "$split" = "1" ] || [ "$lint_on" = "1" ] || exit 0

swarm="$project/.swarm"
[ -d "$swarm" ] || exit 0

state_file="$swarm/coordinator-state"
rang_file="$swarm/coord-hook-rang"
inbox="$swarm/coord-inbox"
events="$swarm/events.log"
# Must match coordinator-watch.sh's COORD_INBOX_NUDGE_TEMPLATE default
# (tests/test-coord-hook.sh asserts it): the watcher recognises its own
# doorbell by this text.
template="${COORD_INBOX_NUDGE_TEMPLATE:-Inbox: %N item(s) in .swarm/coord-inbox/ — read and triage them (see prompts/coordinator.md \"Inbox\").}"

now="$(date +%s)"
# shellcheck source=scripts/_coord-inbox-batch.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_coord-inbox-batch.sh"
# shellcheck source=scripts/_watch-pause.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_watch-pause.sh"
# shellcheck source=scripts/_window-flags.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_window-flags.sh"
SESSION_NAME="${SESSION_NAME:-llm-$(basename "$project")}"

write_state() {
    local tmp
    tmp="$(mktemp "$swarm/.tmp.coordinator-state.XXXXXX" 2>/dev/null)" || return 0
    printf '%s %s\n' "$1" "$now" > "$tmp" && mv -f "$tmp" "$state_file" || rm -f "$tmp"
}

log_event() {
    printf '%s  %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$events" 2>/dev/null || true
}

# waiter_arm_request: prints the "arm the waiter" sentence when
# COORD_INBOX_WAITER=1, no live waiter heartbeat exists, and no unanswered ask
# is younger than COORD_INBOX_WAITER_ASK_SECS; records the ask. Prints
# nothing otherwise.
waiter_arm_request() {
    [ "${COORD_INBOX_WAITER:-0}" = "1" ] || return 0
    # Issue #743: the waiter runs via run_in_background, which does not exist
    # when background tasks are disabled (the default since #715). Asking for
    # it would only waste a turn; the watcher batches by typing instead.
    [ "${CLAUDE_CODE_DISABLE_BACKGROUND_TASKS:-0}" = "1" ] && return 0
    local pid_file="$swarm/coord-inbox-waiter" asked_file="$swarm/coord-waiter-asked"
    local pid m asked
    if read -r pid _ 2>/dev/null < "$pid_file" && [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
        m="$(stat -c %Y "$pid_file" 2>/dev/null || echo 0)"
        [ $((now - m)) -le "${COORD_INBOX_WAITER_STALE_SECS:-30}" ] && return 0
    fi
    asked="$(cat "$asked_file" 2>/dev/null || echo 0)"
    [[ "$asked" =~ ^[0-9]+$ ]] || asked=0
    [ $((now - asked)) -ge "${COORD_INBOX_WAITER_ASK_SECS:-300}" ] || return 0
    printf '%s\n' "$now" > "$asked_file" 2>/dev/null || true
    log_event "coord.waiter.ask"
    printf 'Arm the inbox waiter: run %s %s with run_in_background (Bash), then end your turn. It wakes you when an inbox item lands; nothing more to do with it until then.' \
        "$(printf '%q' "$(cd "$(dirname "$0")" && pwd)/coord-inbox-wait.sh")" "$(printf '%q' "$project")"
}

# watcher_dead_warning [min-secs]: prints the one-line WARN (restart command
# included) when the watcher is dead and none was sent in the last min-secs
# (default WATCHER_DEAD_WARN_SECS, 1800); records the send. Prints nothing
# otherwise. Split mode passes 0: every operator message carries the WARN.
watcher_dead_warning() {
    local warned_file="$swarm/watcher-dead-warned" warned out min_secs="${1:-${WATCHER_DEAD_WARN_SECS:-1800}}"
    out="$("$(cd "$(dirname "$0")" && pwd)/watcher-check.sh" "$project" 2>/dev/null)" || true
    [ -n "$out" ] || { rm -f "$warned_file" 2>/dev/null; return 0; }
    warned="$(cat "$warned_file" 2>/dev/null || echo 0)"
    [[ "$warned" =~ ^[0-9]+$ ]] || warned=0
    [ $((now - warned)) -ge "$min_secs" ] || return 0
    printf '%s\n' "$now" > "$warned_file" 2>/dev/null || true
    log_event "coord.watcher_dead.warn"
    printf '%s' "$out" | tr '\n' ' '
}

# reply_text: the coordinator's last reply, from the hook input (last_assistant_message,
# else the last assistant text block of its transcript). A last_assistant_message that is
# present but empty is an intentionally empty reply: no fallback, so lint skips it rather
# than judging an older reply.
reply_text() {
    local text tp
    text="$(printf '%s' "$input" | jq -r '.last_assistant_message // empty' 2>/dev/null || true)"
    if [ -z "$text" ] && ! printf '%s' "$input" | jq -e 'has("last_assistant_message") and (.last_assistant_message != null)' >/dev/null 2>&1; then
        tp="$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null || true)"
        [ -n "$tp" ] && [ -r "$tp" ] && text="$(jq -rs '[.[] | select(.type == "assistant") | [.message.content[]? | select(.type == "text") | .text] | select(length > 0) | join("\n")] | last // empty' "$tp" 2>/dev/null || true)"
    fi
    printf '%s' "$text"
}

# operator_text: the operator's last typed message from the transcript (string content or text
# blocks; tool results are skipped), for the label-not-reused rule (issue #1074).
operator_text() {
    local tp
    tp="$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null || true)"
    [ -n "$tp" ] && [ -r "$tp" ] || return 0
    jq -rs '[.[] | select(.type == "user") | .message.content | if type == "string" then . else ([.[]? | select(.type == "text") | .text] | join("\n")) end | select(length > 0)] | last // empty' "$tp" 2>/dev/null || true
}

# reply_lint_message: prints the block reason when the last reply fails
# lint-coordinator-reply.sh (and logs the hit); nothing otherwise. The reply is
# the hook input's last_assistant_message, else the last assistant text block
# of its transcript.
reply_lint_message() {
    [ "${COORD_REPLY_LINT:-1}" = "0" ] && return 0
    local text hits rules
    [ "$active" = "true" ] || rm -f "$swarm/coord-lint-blocked" 2>/dev/null || true   # new reply chain
    text="$(reply_text)"
    [ -n "$text" ] || return 0
    local opfile="" opargs=()
    if [ "${COORD_REPLY_LINT_LABEL:-block}" != "off" ]; then
        opfile="$(mktemp "$swarm/.tmp.opmsg.XXXXXX" 2>/dev/null)" || opfile=""
        if [ -n "$opfile" ]; then operator_text > "$opfile"; opargs=(--operator-msg "$opfile"); fi
    fi
    hits="$(printf '%s\n' "$text" | "$(cd "$(dirname "$0")" && pwd)/lint-coordinator-reply.sh" --project "$project" "${opargs[@]}" 2>/dev/null)" && { [ -z "$opfile" ] || rm -f "$opfile"; return 0; }
    [ -z "$opfile" ] || rm -f "$opfile"
    [ -n "$hits" ] || return 0
    # label-not-reused (issue #1074) blocks by default; COORD_REPLY_LINT_LABEL=warn logs only, off drops it.
    if [ "${COORD_REPLY_LINT_LABEL:-block}" = "warn" ] && grep '^label-not-reused:' >/dev/null <<<"$hits"; then
        log_event "coord.reply_lint.hit rules=label-not-reused"
        hits="$(printf '%s\n' "$hits" | sed '/^label-not-reused:/d')"
    fi
    # lede-identifier (issue #979), repeat-item (issue #980) and offer-to-act (issue #981) are warn-only by default:
    # warn logs the hit but never blocks; block treats it like any rule; off drops it.
    # COORD_REPLY_LINT_LEDE / COORD_REPLY_LINT_REPEAT / COORD_REPLY_LINT_OFFER / COORD_REPLY_LINT_ASK (ask-not-listed, issue #1017). lede-action-trailing (issue #1085) is COORD_REPLY_LINT_ACTION.
    local rule mode
    for rule in lede-identifier:LEDE lede-action-trailing:ACTION repeat-item:REPEAT offer-to-act:OFFER ask-not-listed:ASK mixed-labels:MIXED; do
        mode="COORD_REPLY_LINT_${rule#*:}"; mode="${!mode:-warn}"; rule="${rule%%:*}"
        case "$mode" in
            block) ;;
            off) hits="$(printf '%s\n' "$hits" | sed "/^$rule:/d")" ;;
            *)  if grep "^$rule:" >/dev/null <<<"$hits"; then
                    log_event "coord.reply_lint.hit rules=$rule"
                    hits="$(printf '%s\n' "$hits" | sed "/^$rule:/d")"
                fi ;;
        esac
    done
    [ -n "$hits" ] || return 0
    rules="$(printf '%s\n' "$hits" | cut -d: -f1 | sort -u | paste -sd, -)"
    # Block at most once per reply chain: a continuation (stop_hook_active) is
    # still linted unless this chain's earlier block was itself a lint block.
    # A doorbell/arm block does not count, so the wake digest that follows it
    # gets linted (issue #798 review).
    local blocked_file="$swarm/coord-lint-blocked"
    if [ "$active" = "true" ] && [ -e "$blocked_file" ]; then
        log_event "coord.reply_lint.unfixed rules=$rules"
        return 0
    fi
    : > "$blocked_file" 2>/dev/null || true
    log_event "coord.reply_lint.hit rules=$rules"
    printf 'Reply lint failed (%s). The operator has already read your reply, so do NOT reprint it: answer with a short \"Correction:\" followed by only the fixed line(s) (if the screen changed wholesale, scripts/needs-you.sh render). Next time, check a draft first with scripts/lint-coordinator-reply.sh < draft. Rules: every operator action must carry its full command (fenced) or https URL plus click path in this reply; name the change itself (file, line, before and after), never "do it yourself" alone; never point at an earlier message, "above" or .swarm/needs-you.md; end with exactly one closing line. An issue never merges: write \"the fix PR for #N merges\" or \"#N closes\". Never use a bare \"1.\" list (the terminal renumbers it from 1): label every list A1, B1... Answers to labelled items from the operator reuse their label (M1.a); explanation bullets get no label. A label that is open in the standing Needs-you list (e.g. 1042a, N1) may be cited by itself; any other carried-over item (a label not in that list, a section number, \"from earlier\") must be restated on this screen: what it is, the options and your recommendation. Offending lines (fix only these): %s' \
        "$rules" "$(printf '%s' "$hits" | sed -n 1,3p | tr '\n' '|')"
}

# coord_notices: prints the hand-written-list and stale-prompt notices (nothing
# when both are fine); logs each. The prompt notice repeats only when the prompt
# changes again. COORD_REPLY_LINT=0 turns both off.
coord_notices() {
    [ "${COORD_REPLY_LINT:-1}" = "0" ] && return 0
    local here ny cur started nudged out=""
    here="$(cd "$(dirname "$0")" && pwd)"
    ny="$("$here/needs-you.sh" check --project "$project" 2>&1 >/dev/null)"; rc=$?
    if [ "$rc" = "3" ]; then
        log_event "coord.needs_you.handwritten"
        fwd=""
        backend="${NEEDS_YOU_BACKEND:-$(grep -hE '^[[:space:]]*(export[[:space:]]+)?NEEDS_YOU_BACKEND=' "$swarm/.env" 2>/dev/null | tail -1 | sed -E 's/^[^=]*=//; s/[[:space:]]+#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//; s/^"(.*)"$/\1/; s/^\x27(.*)\x27$/\1/')}"
        if [ "$backend" = "corpusminder" ]; then
            fwd=" This swarm files asks in corpusminder: a hand-written list never reaches the forum, so the operator sees nothing there."
        fi
        out="${ny}.${fwd} The operator treats .swarm/needs-you.md as the one cold-reader file: never write it by hand. Rebuild every open item with scripts/needs-you.sh add (--title, --background in plain words: what it is, why it is open, what each option changes; --do), close finished ones with done, and print scripts/needs-you.sh render. If nothing is open, run scripts/needs-you.sh render --write (it replaces the hand-written file with an empty list) or delete .swarm/needs-you.md."
    fi
    started="$(cat "$swarm/coord-prompt.sha" 2>/dev/null || true)"
    if [ -n "$started" ]; then
        cur="$(coord_prompt_hash "$here/..")"
        nudged="$(cat "$swarm/coord-prompt.nudged" 2>/dev/null || true)"
        if [ -n "$cur" ] && [ "$cur" != "$started" ] && [ "$cur" != "$nudged" ]; then
            printf '%s\n' "$cur" > "$swarm/coord-prompt.nudged" 2>/dev/null || true
            log_event "coord.prompt.stale"
            out="${out:+$out }Coordinator prompt changed since your session started: re-read prompts/coordinator.md (or coordinator-work.md / coordinator-shared.md), especially \"Standing list\", before your next Needs-you change."
        fi
    fi
    printf '%s' "$out"
}

case "$event" in
    UserPromptSubmit)
        [ "$hook_state" = "1" ] && write_state busy
        if [ "$split" = "1" ]; then
            # COORD_MODE=split (issue #767): this session is never woken, so the
            # operator's next message is where a changed Needs-you list reaches it.
            clear_window_flag coordinator "📥" "operator_prompt"
            tmux set-option -t "$SESSION_NAME" -u @swarm_signal 2>/dev/null || true   # #1083
            note="$(coord_needs_you_note "$swarm")"
            jobs_note="$(coord_jobs_note "$swarm")"   # issue #1189: watch-job.sh results
            [ -z "$jobs_note" ] || note="${note:+$note }$jobs_note"
            notices="$(coord_notices)"
            [ -z "$notices" ] || note="$notices${note:+ $note}"
            dead="$(watcher_dead_warning 0)"   # issue #779: a dead watcher must not stay silent in split mode
            [ -z "$dead" ] || note="$dead${note:+ $note}"
            [ -z "$note" ] || jq -n --arg c "$note" '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $c}}'
        fi
        ;;
    Notification)     [ "$hook_state" = "1" ] && write_state waiting ;;
    Stop)
        active="$(printf '%s' "$input" | jq -r '.stop_hook_active // false' 2>/dev/null || echo false)"
        lint="$(reply_lint_message)"
        reply_lint="$lint"
        if [ "$active" != "true" ]; then
            notices="$(coord_notices)"
            [ -z "$notices" ] || lint="${lint:+$lint }$notices"
        fi
        # Issue #863: a reply the reply lint accepts (hook notices do not count) that follows a doorbell is the
        # wake report; keep it for the corpusminder mirror. Local file write only, and the
        # helper does nothing unless NEEDS_YOU_BACKEND=corpusminder and CMINDER_EVENTS=1.
        # Runs before the ring below so that ring is not mistaken for this reply's own.
        if [ -z "$reply_lint" ] && [ -x "$here_dir/coord-report-record.sh" ]; then
            reply_text | "$here_dir/coord-report-record.sh" --project "$project" >/dev/null 2>&1 || true
        fi
        # Issue #1091: a lint-clean reply that opens "Woke for:" and runs at most 2 non-blank lines is a quiet
        # wake; log it so `swarm-scoreboard.sh --wakes` can count it. Its own event name keeps it out of the wake count.
        if [ -z "$reply_lint" ] && [ "$active" != "true" ]; then
            qtext="$(reply_text | grep '[^[:space:]]' || true)"   # non-blank lines only
            qfirst="${qtext%%$'\n'*}"
            if [ -n "$qtext" ] && [ "$(printf '%s\n' "$qtext" | wc -l)" -le 2 ] && [[ "${qfirst,,}" =~ ^[[:space:]*_\>-]*woke\ for: ]]; then
                log_event "coord.reply.quiet"
            fi
        fi
        # Split mode never rings: nothing is typed into or blocked on this session
        # (only the reply lint can block it). The same holds for a resident
        # coordinator with COORD_HOOK_STATE=0: lint only, no state, no doorbell.
        if [ "$split" = "1" ] || [ "$hook_state" = "0" ]; then
            if [ -n "$lint" ]; then
                [ "$hook_state" = "1" ] && write_state busy
                jq -n --arg r "$lint" '{decision: "block", reason: $r}'
            else
                [ "$hook_state" = "1" ] && write_state idle
            fi
            exit 0
        fi
        last_rang="$(coord_last_ring_at "$swarm")"
        # Same urgent-vs-batched gate as coord-inbox-wait.sh (issue #730).
        coord_inbox_scan "$inbox" "$last_rang"
        count="$CIB_TOTAL"
        dead=""
        [ "$active" != "true" ] && dead="$(watcher_dead_warning)"
        woke="$(coord_woke_for "$inbox" "$last_rang")"
        if [ "$active" != "true" ] && [ "$count" -gt 0 ] && [ $((CIB_URGENT + CIB_BATCHED)) -gt 0 ] \
                && ! watch_pause_active "$swarm" \
                && coord_should_ring "$last_rang" "$now"; then
            printf '%s %s\n' "$now" "$count" > "$rang_file" 2>/dev/null || true
            # Same debounce clock the watcher stamps when it rings.
            printf '%s\n' "$now" > "$swarm/coord-wake-last" 2>/dev/null || true
            write_state busy
            log_event "coord.wake.hook_rang items=$count urgent=$CIB_URGENT batched=$CIB_BATCHED"
            arm="$(waiter_arm_request)"
            jq -n --arg r "${template//%N/$count}${woke:+ Woke for: $woke.}${arm:+ $arm}${dead:+ $dead}${lint:+ $lint}" '{decision: "block", reason: $r}'
        elif [ -n "$lint" ]; then
            write_state busy
            arm="$(waiter_arm_request)"
            jq -n --arg r "$lint${arm:+ $arm}${dead:+ $dead}" '{decision: "block", reason: $r}'
        elif arm="$(waiter_arm_request)" && [ -n "$arm" ]; then
            write_state busy
            jq -n --arg r "$arm${dead:+ $dead}" '{decision: "block", reason: $r}'
        elif [ -n "$dead" ]; then
            write_state busy
            jq -n --arg r "$dead Tell the operator; do not restart it yourself unless asked." '{decision: "block", reason: $r}'
        else
            write_state idle
        fi
        ;;
esac
exit 0
