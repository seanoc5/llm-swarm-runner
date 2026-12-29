#!/usr/bin/env bash
#
# test-shape-prompt-budget.sh — size budget for the always-loaded prompts.
#
# worker.md is every worker's system prompt and coordinator.md every
# coordinator's. Both were trimmed in 2026-07 (#207), regrew to ~52KB/~58KB
# by 2026-09 one incident paragraph at a time, and were trimmed again. This
# makes regrowth a visible decision: raise the budget here in the same PR,
# with a reason, or put the new text in a script, a docs/ page, or a
# one-clause rule instead of an incident narrative.
#
# 2026-09-29: worker budget 20000 -> 22000. The five days after #463 added
# 2.2KB (four rule-per-incident commits); bumped rather than trimmed so the
# regrowth question gets one deliberate answer (issue #509) instead of a
# 200-byte shave.
#
# 2026-10-05: coordinator budget 25000 -> 26000. coordinator.md had already
# drifted to 25427 bytes (over budget, pre-existing — unrelated to issue
# #467) before this change added one clause for #467's stuck-timeout-retry
# sweep; same "bump with a reason, don't shave a one-clause rule to fit"
# call as the worker bump above. coordinator.md's own regrowth still owes
# issue #509 a full answer; this bump is not that answer.
#
# 2026-10-05: worker budget 22000 -> 22300, then -> 22700. Repeated rounds
# of automated self-review on #467's "Stop after two timeouts" rule each
# caught a real correctness gap (a false-positive-prone example, pane
# output folding able to hide the marker, an exit-code-masking bug in the
# example itself, the rule's own decision-needed message being able to
# retrigger the watcher it was written to satisfy) — fixes, not incident
# narrative, but still didn't fit the headroom. (Exact round count lives
# in PR #545's own "Decisions made" section, not here — duplicating it as
# a number in two places is what caused that PR's own round-9 self-review
# to catch this file and the PR body disagreeing.)
#
# 2026-10-06: worker budget 22700 -> 23700. Issue #473 added two one-clause
# rules (self-review round cap, CI-green-before-ready) under "Self-review
# before merge" plus a one-clause draft-first-checklist pointer to them;
# trimmed first, still ~700 bytes over even after trimming twice.
#
# 2026-10-15: worker budget 23700 -> 24000, worker-bare 11000 -> 11300.
# Issue #635 adds the one-line **Next:** who-acts rule (plus trigger check)
# to both worker prompts and folds the routine "Your move: merge decision"
# example into it; ~400 bytes over, and the rule is the fix itself.
#
# 2026-10-17: worker budget 24000 -> 24100. Issue #634 adds one sentence
# saying a brief's "Issue comments" section can supersede the body and the
# issue author's latest comment wins on conflict — already near-minimal
# after trimming once; only ~50 bytes over even so.
#
# 2026-11-01: worker budget 24100 -> 24200. Issue #587 adds one sentence
# telling a worker with an empty $TASK_ID to read it from the brief's
# "[swarm] task_id=" header line; ~20 bytes over after shortening it twice.
#
# 2026-10-22: coordinator budget 26000 -> 26200. Issue #656 adds one
# sentence: re-check mergeable before listing a merge (the 2026-10-22
# corpusminder #1513 stale "merge" advice). #655 had already spent the
# last headroom on delta-only wake reports, trimming a paragraph to fit.
# coordinator.md's regrowth still owes issue #509 its answer.
# 2026-10-26: coordinator budget 26200 -> 26800. One paragraph for the
# opt-in SWARM_AUTOMERGE_MEDIUM path (operator-approved 🟡 automerge); its
# gates live in swarm-merge.sh --auto-medium, not in the prompt. Same
# PR: worker-bare 11300 -> 11400 for the add-only Flyway 🟡 carve-out.
# 2026-11-01: coordinator budget 26800 -> 28000. Operator-approved night
# queue: one short section (batch-approved `night-ok` issues dispatched
# overnight without asking; dispatch/filing is act-then-report; evening
# stale-`blocked` sweep; weekly epic-carve batch) after only 6 of 496 PRs
# landed 03:00-09:00 across four app swarms.
# 2026-11-01: coordinator budget 28000 -> 30000. Operator-approved stopgap
# (temporary headroom, not a new baseline): #694 and #696 together landed
# at 28036. The operator plans to revise and shrink coordinator.md; lower
# this back when that lands (issue #509).
# 2026-11-05: coordinator budget 30000 -> 30800. Issue #730 (quiet wakes):
# a "Woke for:" opening line, a standing .swarm/needs-you.md list and a
# quiet-reply rule beside the kept no-ceremony bullet (used when a wake has no
# "Woke for:"); ~680 bytes net after tightening twice. Further detail lives in docs/quiet-wakes.md. Still
# a stopgap until #509 shrinks the file.
#
# 2026-11-05: coordinator budget 30800 -> 31200. Issue #756 (dead watcher goes
# unnoticed): one sweep line plus one paragraph telling the coordinator what
# the WARN means; ~450 bytes. Still a stopgap until #509 shrinks the file.
#
# 2026-11-05: worker budget 24200 -> 24300. Issue #757 adds one line: a draft
# PR's handoff Action leads with "still draft, waiting on CI|pr-ready" (a
# green-looking handoff on a stalled civicstrata draft read as ready).
#
# 2026-11-05: worker-bare 11400 -> 11600. Issue #573 adds the two 🔴 merge
# safety rules worker.md already had (no coordinator-relayed approval; a
# push after approval voids it) to the bare prompt's 🔴 row, ~130 bytes.
#
# 2026-11-05: issue #767 adds the split-mode prompts (ADR 0006 section 6):
# coordinator-shared.md (rules both read), coordinator-work.md (the
# non-interactive run) and coordinator-chat.md (the conversation session).
# coordinator.md is untouched, so resident mode costs nothing new. Work was
# extracted from coordinator.md, so it starts near the old size; the budgets
# below hold the split files where they landed. Retiring coordinator.md once
# split is the default (and lowering its budget) is the issue #509 answer.
set -euo pipefail

green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 2026-11-11: coordinator-chat 5200 -> 5500. Issue #781 adds one sentence
# (~220 bytes): conversation sessions without a UserPromptSubmit hook run
# watcher-check.sh each turn. Stopgap until #509.
#
# 2026-11-10: coordinator budget 31200 -> 31400, coordinator-work 24000 ->
# 24200. Issue #802 adds one sentence (~160 bytes) to each: give every slice
# of a multi-slice issue its own issue and branch. Still a stopgap until #509.
#
# 2026-11-10: coordinator 31400 -> 31900, coordinator-work 24200 -> 24400,
# coordinator-chat 5000 -> 5200. Issue #798 replaces the "list unchanged,
# details in .swarm/needs-you.md" quiet-reply template (which told coordinators
# to point at a file instead of giving the action) with "paste needs-you.sh
# render"; ~450/180/170 bytes net. The check itself lives in
# lint-coordinator-reply.sh, not in prompt prose. Stopgap until #509.
#
# 2026-11-10: worker 24300 -> 24600, worker-bare 11600 -> 11900. Issue #801
# adds one sentence (~190 bytes) to each PR template: a self-merged PR that
# needed no human says so ("Needs you: none"), so a closed PR missing from
# corpusminder explains itself. Stopgap until #509.
#
# 2026-11-10 (on top of #801 above): worker 24600 -> 24800, coordinator 31900 -> 32500, worker-bare
# 11900 -> 12100. Issue #841: a worker on hold (no window) can't take the
# operator's 🔴 merge phrase, so the resident coordinator queues it with
# queue-merge-brief.sh and the worker accepts that brief's marker. One table
# cell each in the worker prompts, one paragraph in coordinator.md. The check
# for stale "type it in its window" items is lint-coordinator-reply.sh.
# 2026-11-10 (PR #852 fix round): coordinator 32500 -> 32800, worker-bare 11800 -> 12200.
# The operator-words check (queue-merge-brief.sh --check-brief) is a clause in each
# worker table; the split 🔴 report line (live window vs on hold) is one more line.
# 2026-11-11: coordinator 32800 -> 33400. Issue #642 adds one bullet (~480 bytes,
# also in coordinator-shared.md, 5600 -> 5800): briefs restate prior-session
# specifics inline.
# 2026-11-12: worker 24800 -> 25000, coordinator 33400 -> 33700, coordinator-shared
# 5800 -> 6000. Issue #533 adds one "action items stand alone" rule per file
# (~190-350 bytes each; the rule is the fix). Stopgap until #509.
#
# 2026-11-12 (#572, on top of #533): worker 25000 -> 25500, worker-bare 12200 -> 12400,
# coordinator 33700 -> 34200, coordinator-work 24400 -> 25100. Issue #572: workers stop
# waiting on CI after the final push (run pr-ready.sh once, post a ci-handoff
# outbox note, end terminal); the coordinator checks once, never waits, and readies. One CI bullet
# swapped in each worker prompt, one outbox sentence, and one clause in each
# coordinator's worker-outbox rule. The wording is pinned by
# tests/test-shape-ci-handoff.sh.
# 2026-11-14 (#680): coordinator 34200 -> 34500. One carry-over rule on the Standing-list
# bullet (~400 bytes: --claim, verify before a re-digest, name the change). The checking
# itself is code (lint pointer rule, needs-you.sh verify). Stopgap until #509.
# 2026-11-13 (#584, on top of #572): worker 25500 -> 26000, worker-bare 12400 -> 12800.
# Issue #584 adds two rules to both worker prompts (an unrunnable check ships as a
# draft marked "unverified"; a status answer re-queries the PR and leads with a
# one-line status).
# 2026-11-15 (#612): worker 26000 -> 26400, worker-bare 12800 -> 13100, coordinator
# 34200 -> 35200, shared 6000 -> 6100, work 25100 -> 25800. Draft stops meaning "held":
# the hold-label rules (label names, who lifts, old-style holds still honoured) replace
# the draft-as-hold text in the worker and coordinator prompts; net growth is the label
# vocabulary, ~300-800 bytes per file.
# 2026-11-19 (#1011): coordinator 35200 -> 36200, work 25800 -> 26700. One new
# "Auto-merge high-risk PRs" section (~950 bytes) in coordinator.md and
# coordinator-work.md: opt-in 🔴 auto-merge behind two-model review and protected
# paths. The gates live in swarm-merge.sh, not in the prose.
# 2026-11-23 (#1052): coordinator 36200 -> 36300. Needs-you items are labelled by
# PR/issue number plus letter (1042a): one sentence in the standing-list bullet.
# 2026-12-04 (#1085, merged with #1046 D/E): coordinator 36800 -> 37100, shared 6900 -> 7100. BLUF rule 1 now says
# line 1 answers the question the operator will act on (an action already taken, or what
# they must or need not do); one sentence per file. Check: lede-action-trailing lint.
# 2026-12-02 (#1082 merge CI gate): coordinator 36300 -> 36400, work 26700 -> 26800,
# chat 5500 -> 5600. One sentence each: every merge refuses a failed check
# (Gate 13). The gate lives in merge-ci-gate.sh.
# 2026-12-04 (#1046 D/E): coordinator 36400 -> 36800, work 26800 -> 27100. Two bullets:
# a wake with nothing for the operator gets no reply (coord-handled.sh), and replies
# cite standing-list items by label instead of re-pasting them. Net of the trimmed
# Quiet-reply sentence (work: +300, no trim).
# 2026-12-06 (#1131): coordinator 36800 -> 37000. One line: corpusminder Done/Snooze/Dismiss
# never merge, only an answer acts. The option and status mechanics live in
# needs-you.sh --help and docs/cminder-bridge.md, not the prompt.
# 2026-12-07 (#1135 merge with master): coordinator 37100 -> 37200; master's 37010 bytes + this PR's line = 37118.
# 2026-12-11 (#1189): chat 5600 -> 5900. One short section: util-pane jobs over a few
# minutes go through watch-job.sh, never "I'll tell you". The mechanism lives in the script.
# 2026-12-09 (#1156, merged with #1189): work 27100 -> 27900 (hold re-check + zero-dispatchable carve rules),
# chat 5900 -> 6200 (self-driving swarm + dispatch-never-asks), shared 7100 -> 7200 (dispatch is act-then-report).
# The fand-etl swarm sat idle 3.5 h with free slots; each rule is the fix for one observed failure.
# 2026-12-13 (#1156 merge with master #1162 + #1169): coordinator 37200 -> 37300 (+5 bytes from combining #1162 and #1156),
# shared 7500 -> 7600 (combining #1169's +400 and #1156's +100).
# 2026-12-29 (#1202 merge with master): worker 26400 -> 26500 (+94 bytes from combining #1202 merge-approval wording with master).
WORKER_MAX="${WORKER_MD_MAX_BYTES:-26500}"
COORD_MAX="${COORDINATOR_MD_MAX_BYTES:-37300}"
BARE_MAX="${WORKER_BARE_MD_MAX_BYTES:-13100}"   # issue #510 trial prompt; ~7.5KB is script-parsed contract
WORK_MAX="${COORD_WORK_MD_MAX_BYTES:-27900}"
SHARED_MAX="${COORD_SHARED_MD_MAX_BYTES:-7600}"   # 7100 -> 7500 for #1169, +100 for #1156; issue #767 split prompts; 6100 -> 6400 for #1017 Asks section; 6400 -> 6800 for #1055 (already-done asks, closing slot); 6800 -> 6900 for #1074 (one line: answer under the operator's labels)
CHAT_MAX="${COORD_CHAT_MD_MAX_BYTES:-6200}"

check() {
    local file="$1" max="$2" size
    size="$(wc -c < "$ROOT/$file")"
    [ "$size" -le "$max" ] \
        || red "$file is $size bytes, over its $max-byte budget (see header comment)"
    green "$file: $size / $max bytes"
}

check prompts/worker.md "$WORKER_MAX"
check prompts/coordinator.md "$COORD_MAX"
check prompts/worker-bare.md "$BARE_MAX"
check prompts/coordinator-shared.md "$SHARED_MAX"
check prompts/coordinator-work.md "$WORK_MAX"
check prompts/coordinator-chat.md "$CHAT_MAX"

# Issue #1202: a typed merge approval must be newer than the PR head. Desk
# clicks carry a sha instead, but a byte trim must not drop this rule silently.
for f in prompts/coordinator-chat.md prompts/coordinator.md; do
    grep -q 'newer than the PR head' "$ROOT/$f" \
        || red "$f lost the typed-merge rule 'newer than the PR head' (issue #1202)"
    green "$f keeps the 'newer than the PR head' rule"
done
