#!/usr/bin/env bash
#
# pr-ready.sh — `gh pr ready` wrapper that posts the self-review verdict
# marker BEFORE readying, so a human merging straight from the GitHub web
# UI sees BLOCK/APPROVE_WITH_CAVEATS/APPROVE history without any
# coordinator involvement.
#
# issue #439 (ask 3): today only an explicit `self-review-pr.sh --post`
# posts the `<!-- SWARM_SELF_REVIEW: ... -->` marker comment — a worker
# that runs bare `gh pr ready` for a 🟡/🔴 PR never posts it, so
# swarm-merge.sh's BLOCK gate and a web-UI merger both see nothing (the
# SAMlytics wt-issue-296 incident: a PR with a self-review BLOCK -> fixed
# -> APPROVE_WITH_CAVEATS history was merged from the web UI with none of
# that visible on the PR itself).
#
# Usage:
#   pr-ready.sh [-y|--one-more-round] <PR#>
#
#   -y, --one-more-round  run exactly one self-review round past the cap
#                         (sets the cap to rounds-already-posted + 1). A
#                         human convenience in place of raising
#                         WORKER_SELF_REVIEW_MAX_ROUNDS by hand; it does not
#                         override WORKER_SELF_REVIEW=0 or a cap of 0, and
#                         every other gate (BLOCK, CI-green, hold) still
#                         applies.
#
# issue #731: for a 🟢 PR it first runs risk-floor.sh --apply — a diff above 🟢
# (migration, build/CI/auth config, large, disabled tests) gets the marker bumped
# and then takes the 🟡 path below; RISK_FLOOR=0 skips it. GREEN_REVIEW=1 sends a
# still-🟢 PR through the same review with GREEN_REVIEW_MODEL (default haiku).
# See docs/risk-floor.md.
#
# Reads the PR body's `<!-- BLIND_MERGE_RISK: low|medium|high -->` marker
# (prompts/worker.md § "PR risk assessment") to decide whether self-review
# applies at all, mirroring that doc's own rubric exactly:
#   low            self-review not required — readies immediately.
#   medium/high    checks WORKER_SELF_REVIEW itself (same kill switch
#                  self-review-pr.sh honors) BEFORE calling it, then runs
#                  `self-review-pr.sh <PR#> --post --force` (--force: see
#                  the code comment at the call site for why this is
#                  mandatory, not optional, once we've decided to run at
#                  all — WORKER_SELF_REVIEW=0 is handled here instead, so
#                  --force never bypasses that kill switch).
#                    WORKER_SELF_REVIEW=0    -> skips the call, proceeds anyway
#                    BLOCK                   -> refuses to ready, exit 2
#                    APPROVE / WITH_CAVEATS  -> proceeds to `gh pr ready`
#                    self-review-pr.sh exit 1 -> refuses to ready, exit 2
#                      (fail CLOSED, issue #446: self-review-pr.sh's own exit
#                      1 conflates a genuine gh/claude infra failure with an
#                      UNPARSEABLE VERDICT — a real BLOCK the review session
#                      failed to emit in the exact expected form. This
#                      script can't tell those two apart from the exit code
#                      alone, and a swallowed BLOCK is worse than an
#                      inconvenient refusal, so both now block readying the
#                      same as an explicit BLOCK — printed loudly, not
#                      swallowed, per worker.md's "never silently bypass the
#                      layer". Inspect the review output above, then either
#                      fix the real finding or re-run once the infra issue
#                      clears.)
#   missing/unparseable BLIND_MERGE_RISK marker: treated as medium (fail
#                      toward requiring review)
#
# issue #473: before calling self-review-pr.sh at all, counts the
# `SWARM_SELF_REVIEW` marker comments already posted on the PR (one per
# prior round — self-review-pr.sh --post --force always adds a fresh
# comment, never edits one in place). Once that count reaches
# the cap for the PR's effective rating (issue #1064: high =
# WORKER_SELF_REVIEW_MAX_ROUNDS default 3; medium =
# WORKER_SELF_REVIEW_MAX_ROUNDS_MEDIUM default 1; low, only reviewed under
# GREEN_REVIEW=1, = WORKER_SELF_REVIEW_MAX_ROUNDS_LOW default 1), this script stops calling
# self-review-pr.sh — the fand-etl PR #1063 incident (2026-09-25/26) ran ~15
# rounds over 2h15m for 23 mostly-cosmetic follow-up commits with no stop
# condition. The worker is expected to fold any remaining findings into the
# PR body's `## Follow-up suggestions` block instead of chasing them with
# more commits (prompts/worker.md § "Self-review before merge"). 0 disables
# self-review entirely, same effect as WORKER_SELF_REVIEW=0. Capping the
# round does NOT skip the gate: it still checks the latest already-posted
# verdict and refuses (exit 2, same as a fresh BLOCK) if that verdict is
# BLOCK — a PR capped right after a BLOCK round must not ready unreviewed
# (self-review finding on this script's first version of the cap).
#
# issue #601: the round COUNT only counts actor=worker marker comments (and
# any marker posted before self-review-pr.sh's --actor existed, which carries
# no actor= attribute at all — treated as a worker round for backward
# compatibility). The coordinator's own independent "Find ≠ fix" review
# (`self-review-pr.sh <N> --post --force --actor coordinator`,
# `prompts/coordinator.md` § "Find ≠ fix") posts its own marker on the SAME
# PR this script is about to ready, and prior to this fix that comment
# counted against THIS script's own cap even though the worker never ran
# it — PR #1176 hit "8/3 rounds" after exactly one round of its own work.
# The BLOCK/latest-verdict gate below is deliberately NOT actor-scoped the
# same way: it still reads every actor's latest marker, so a coordinator- or
# operator-found BLOCK still refuses readying. Only the per-worker budget is
# actor-scoped.
#
# issue #473: also requires CI to be observed green (or absent) on the PR's
# head commit immediately before `gh pr ready` runs — a single `gh pr
# checks` snapshot, taken here rather than trusted from anything the worker
# says earlier in its own transcript. The same fand-etl PR #1063 was marked
# ready with `lint-and-test` failing (4 ruff errors) while the PR body
# claimed "CI is green". Pending checks refuse readying (exit
# 4; exit 5 if CI status can't be read at all); failing or cancelled checks
# refuse it with exit 7 (issue #948); no checks configured at all is a
# pass-with-warning, consistent with
# ci-wait.sh's own exit 5 and swarm-merge.sh's Gate 2.
#
# issue #639: "no checks reported" with workflows configured is ALSO a
# pass-with-warning, not an endless ci-pending refusal, when every
# pull_request/push-triggered workflow's `paths`/`paths-ignore` filter
# excludes every one of this PR's changed files — a docs-only PR in a
# repo whose CI skips docs paths will never get a run to wait for
# (civicstrata#602/#603, 2026-10-15: ci-wait.sh ran its full timeout and
# the watcher's ready-sweep retried forever). See
# `ci_fallback_workflows_relevant_to_pr` in `_ci-fallback.sh` for the
# path-filter check itself; anything it can't confidently resolve still
# falls through to the ci-pending refusal below.
#
# issue #534: a PR the coordinator drafted as a hold (draft-as-hold,
# `prompts/coordinator.md` § "Draft-as-hold") carries a
# `> ⛔ **COORDINATOR HOLD**` banner in its body. Un-drafting that PR
# defeats the hold even when self-review comes back clean, so a held PR
# still gets its self-review posted (same rubric as above) but is never
# un-drafted here — only the coordinator lifts the hold.
#
# issue #612: DRAFT NO LONGER MEANS "HELD". Draft means only "the worker is
# still writing"; the merge lock is a `swarm-hold*` label (scripts/_hold-label.sh)
# that every merge path we own refuses. This script:
#   - on a refusal: writes the banner, applies swarm-hold:ci (CI, pre-ready
#     check) or swarm-hold:review (BLOCK), and un-drafts the PR. If the label
#     can't be applied the PR stays a draft, so it is never ready AND unlocked.
#   - on success: `gh pr ready`, then removes the two labels it owns.
#   - on a hold (banner, hold comment, or a coordinator/operator/bare label):
#     exit 3, and makes sure swarm-hold:coordinator is on the PR. A held PR
#     that is not a draft is no longer drafted again.
# PRs held the old way (draft + banner, no label) keep working: the banner
# still holds here, and this script upgrades them to the label on first sight.
# Raw `gh pr merge` and the web UI ignore labels (accepted gap, issue #612).
#
# issue #616: the banner alone is not enough. A worker's body rewrite drops
# it, and a hold can land while this script is mid-run (self-review and the
# CI snapshot take minutes) — seen on fand-etl and corpusminder-spring more
# than ten times in three weeks. So a PR is also held when its newest
# hold-vs-lift COMMENT is a hold (markers in HOLD_COMMENT_JQ below,
# prompts/coordinator.md § Draft-as-hold). On a comment-only hold this
# restores the banner, drafts the PR again if it was readied, and exits 3.
# The hold is re-read at the start, before the CI gate, immediately before
# `gh pr ready`, and whenever a refusal writes the body, so no gate runs on
# the start-of-script copy.
#
# issue #560: `gh pr checks` exit 1 for "Resource not accessible by
# personal access token" (a fine-grained PAT has Actions:read but no Checks
# permission) was previously indistinguishable from a genuine failing-CI
# exit 1, so a green PR behind such a token got refused as "failing CI
# checks" and stuck as a draft. That exact text is now recognized (shared
# detector in `_ci-fallback.sh`, also used by ci-wait.sh) and routed to the
# same `gh run list --commit` Actions-runs fallback ci-wait.sh already uses
# (#513/#540) instead of being read as red. If that fallback ALSO can't
# decide (`gh run list` itself fails), this refuses with a distinct exit
# code (5) and message ("can't read CI status") rather than reusing exit 4's
# "failing CI checks" wording — the two mean different things: one is a
# confirmed red, the other is "no token can tell you right now".
#
# Exit codes:
#   0  readied (gh pr ready ran)
#   2  refused — self-review returned BLOCK, or self-review-pr.sh exited 1
#      (infra failure or an unparseable verdict, indistinguishable from the
#      exit code alone — issue #446, treated as blocking either way)
#   3  held — a COORDINATOR HOLD banner is on the PR body, a hold-label, or an unlifted
#      hold comment is on the PR (issue #616); self-review ran (and posted)
#      as usual, but gh pr ready was deliberately skipped
#   4  refused — CI checks on the head commit are not confirmed green and
#      nothing is known to be wrong: pending, or an unexpected `gh pr checks`
#      error (also a still-pending result read via the Actions-runs fallback).
#      Expected right after a push; workers hand off.
#   5  refused — can't read CI status at all: the token lacks Checks
#      permission AND the Actions-runs fallback itself couldn't be read
#      either (`gh pr view` for the head SHA, or `gh run list`, failed).
#      Distinct from exit 4 on purpose — this means "unknown", not
#      "confirmed failing" (issue #560).
#   6  refused — WORKER_PR_READY_CHECK_CMD (issue #494; optional, unset =
#      skipped) exited non-zero or timed out
#      (WORKER_PR_READY_CHECK_TIMEOUT, default 1800s). Runs once, before
#      self-review and the CI gate, in the caller's cwd — and only when
#      that checkout's HEAD equals the PR head SHA; otherwise it is skipped
#      with one stderr line (never a refusal), so a coordinator running this
#      from its own checkout doesn't test unrelated code.
#   7  refused — CI on the head commit FAILED or was CANCELLED (also via the
#      Actions-runs fallback). Split from exit 4 (issue #948) so a worker
#      can tell a red PR from a merely pending one: fix and push, don't hand off.
#   1  usage / gh error resolving the PR body
#
# issue #602: every refusal (exits 2, 4, 5 and 7) also writes a marked
# "⏳ Held (label …)" banner at the top of the PR body: the reason, the
# head SHA and the time. Before that, the reason lived only in the
# worker's transcript, and the worker usually exited right after. A
# success strips the banner before `gh pr ready`. Exit 3 writes nothing,
# because the COORDINATOR HOLD banner already explains it. Reasons:
#   review-block  self-review BLOCK or failure; needs a fix
#   ci-pending    CI still running; ready-sweep.sh retries it
#   ci-unknown    CI status unreadable; ready-sweep.sh retries it
#   ci-failing    red CI; needs a fix push
# A ci-* banner whose sha= matches the current head means self-review
# already passed on that commit (review runs before the CI gate), so a
# re-run skips straight to the CI gate rather than spending another round.
#
# issue #635: the banner ends with one `**Next:** <who> — <action> —
# waiting on <trigger|nothing>` line, so a cold reader knows who acts. The
# worker is named iss-N from the fix/issue-N branch. On a held PR it defers
# to the COORDINATOR HOLD banner's own Next line instead of competing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_swarm-dir.sh
. "$SCRIPT_DIR/_swarm-dir.sh"; swarm_resolve_dir "$SCRIPT_DIR"   # #1201
# shellcheck source=_ci-fallback.sh
. "$SCRIPT_DIR/_ci-fallback.sh"
# shellcheck source=_hold-label.sh
. "$SCRIPT_DIR/_hold-label.sh"
# Overridable for testing (a stub in place of the real self-review-pr.sh,
# which shells out to `claude -p` and can't be exercised in CI/tests).
SELF_REVIEW="${SELF_REVIEW_SCRIPT:-$SCRIPT_DIR/self-review-pr.sh}"
MIGRATION_CHECK="${MIGRATION_CHECK_SCRIPT:-$SCRIPT_DIR/migration-collision-check.sh}"
RISK_FLOOR_SCRIPT="${RISK_FLOOR_SCRIPT:-$SCRIPT_DIR/risk-floor.sh}"

USAGE="usage: pr-ready.sh [-y|--one-more-round] <PR#>"
ONE_MORE_ROUND=0
while [[ "${1:-}" == -* ]]; do
    case "$1" in
        -y|--one-more-round) ONE_MORE_ROUND=1; shift ;;
        -h|--help) echo "$USAGE"; exit 0 ;;
        --) shift; break ;;
        *) echo "ERROR: unknown flag '$1' ($USAGE)" >&2; exit 1 ;;
    esac
done
PR="${1:?$USAGE}"
shift
# issue #674: flags go BEFORE the PR number. Anything left over (e.g.
# `pr-ready.sh 627 --one-more-round`) used to be dropped silently, so the
# round cap applied and the PR was readied unreviewed. Refuse instead.
if [ $# -gt 0 ]; then
    echo "ERROR: unexpected argument(s) after the PR number: $* (flags must come before the PR number; $USAGE)" >&2
    exit 1
fi
command -v gh >/dev/null 2>&1 || { echo "ERROR: gh required" >&2; exit 1; }

BODY="$(gh pr view "$PR" --json body --jq .body 2>/dev/null)" \
    || { echo "ERROR: gh pr view $PR failed" >&2; exit 1; }

RISK="$(grep -oE '<!-- BLIND_MERGE_RISK: (low|medium|high) -->' <<<"$BODY" \
    | sed -n 1p | sed -E 's/.*: (low|medium|high) -->/\1/' || true)"

# Matches the literal draft-as-hold banner (prompts/coordinator.md): a
# blockquote line starting with the banner, anchored to line-start so a
# PR body that merely QUOTES or discusses the banner in running prose
# (e.g. this PR's own appendix, or an inline code span) doesn't also
# match and self-hold — only the real banner, which the coordinator
# always prepends as its own leading "> " line, does.
HOLD_BANNER_RE='^> ⛔ \*\*COORDINATOR HOLD\*\*'

# issue #616: the second hold signal, one a worker's body rewrite can't
# erase. The newest hold-or-lift comment decides: a hold comment (only the
# marker `<!-- SWARM_COORDINATOR_HOLD -->` on a line of its own counts, issue #707: prose or a code span quoting it does not) newer than the last lift
# comment (marker `<!-- SWARM_COORDINATOR_HOLD_LIFTED -->` or a line starting
# "COORDINATOR HOLD lifted") means held.
# Legacy marker-less hold comments (the old prompt only said "comment what's
# pending") are deliberately NOT holds: their lifts were free text we can't
# match, so recognising the hold but not its lift would re-hold every PR that
# was held and lifted before this shipped. A live legacy hold is still covered
# by the body banner. Lifting stays the strict match: any comment author can
# write a stray "hold lifted" aside, and a missed lift only leaves the PR
# held (the coordinator can post the marker), while a false lift readies a
# held PR. "Newer" is comment order, which gh returns oldest-first. Comments
# carrying a SWARM_SELF_REVIEW marker are skipped:
# review prose may quote the banner and must not hold or lift.
# The jq text deliberately avoids the literal pair the test stub keys on for
# the self-review queries above.
HOLD_COMMENT_JQ='[.comments[].body // ""
  | select(contains("SWARM_SELF_REVIEW:") | not)
  | if test("(^|\\n)<!-- SWARM_COORDINATOR_HOLD -->\\s*$") then "held"
    elif (contains("<!-- SWARM_COORDINATOR_HOLD_LIFTED -->") or test("(^|\\n)(✅ )?(\\*\\*)?COORDINATOR HOLD lifted")) then "lifted"
    else empty end] | (.[-1] // "")'

HELD=0
HOLD_SOURCE=""   # banner | comment (comment = body banner missing)

# Reads hold state from the CURRENT $BODY plus a fresh comment lookup. A
# comment-lookup failure fails open (treated as no comment hold), same
# stance as the round count: the body banner is still honored.
classify_hold() {
    local state
    HELD=0; HOLD_SOURCE=""
    if grep -qE "$HOLD_BANNER_RE" <<<"$BODY"; then
        HELD=1; HOLD_SOURCE=banner
        return 0
    fi
    state="$(gh pr view "$PR" --json comments --jq "$HOLD_COMMENT_JQ" 2>/dev/null || true)"
    if [ "$state" = "held" ]; then
        HELD=1; HOLD_SOURCE=comment
        return 0
    fi
    # issue #612: a hold label this script does not own (coordinator, operator,
    # bare swarm-hold) is a hold too. swarm-hold:ci / :review are ours, written
    # by refuse() below, and must not hold the retry that clears them.
    if hold_label_manual_present "$PR"; then
        HELD=1; HOLD_SOURCE=label
    fi
}

# Re-reads body and comments. Self-review and the CI snapshot take minutes,
# and the coordinator can hold the PR at any point in that window (#616), so
# every gate re-checks instead of trusting the state from script start.
refresh_hold() {
    local fresh
    if fresh="$(gh pr view "$PR" --json body --jq .body 2>/dev/null)"; then
        BODY="$fresh"
    fi
    classify_hold
}

# issue #616: makes a hold visible again. A comment-only hold means the body
# lost its banner (a worker's body rewrite): put a banner back. A held PR
# that is no longer a draft is drafted again. Both best-effort.
enforce_hold() {
    [ "$HELD" = "1" ] || return 0
    if [ "$HOLD_SOURCE" = "comment" ]; then
        echo "pr-ready: PR #$PR has a COORDINATOR HOLD comment newer than any 'hold lifted' comment, but its body has no hold banner (a body rewrite dropped it, issue #616) — restoring the banner."
        BODY="$(printf '%s\n%s\n\n%s' \
            '> ⛔ **COORDINATOR HOLD** — restored by pr-ready.sh: the latest coordinator hold comment on this PR has not been lifted; a body rewrite had dropped this banner. Do not merge; the coordinator re-readies when the fix is verified.' \
            '> **Next:** coordinator — read the hold comment, then lift the hold or finish the queued fix round — waiting on the queued fix brief' \
            "$(body_without_reason)")"
        write_body "$BODY"
        HOLD_SOURCE=banner
    fi
    # issue #612: the label is the merge lock now, not draft. A banner or
    # comment hold with no hold label gets swarm-hold:coordinator (this also
    # upgrades a PR held the old way, as a draft, to the label lock). A held
    # PR that is no longer a draft is NOT drafted again: draft means only
    # "worker still writing".
    if [ "$HOLD_SOURCE" != "label" ]; then
        hold_label_add "$PR" "$HOLD_LABEL_COORDINATOR" || true
    fi
}

# Exits 3 (held) if the PR is held right now. Called before the CI gate and
# again immediately before `gh pr ready`.
hold_gate() {
    refresh_hold
    [ "$HELD" = "1" ] || return 0
    enforce_hold
    echo "pr-ready: PR #$PR carries a COORDINATOR HOLD ($HOLD_SOURCE) — not readying, the hold label stays on."
    echo "          Self-review above is posted, but only the coordinator lifts the hold and readies this PR."
    exit 3
}

classify_hold

# issue #602: the draft-reason banner (see header).
DRAFT_REASON_OPEN_RE='^<!-- SWARM_DRAFT_REASON: [a-z-]+ sha=[0-9a-f]* -->$'
DRAFT_REASON_CLOSE='<!-- /SWARM_DRAFT_REASON -->'
OLD_REASON_LINE="$(grep -m1 -E "$DRAFT_REASON_OPEN_RE" <<<"$BODY" || true)"
OLD_REASON="$(sed -E 's/^<!-- SWARM_DRAFT_REASON: ([a-z-]+) .*/\1/' <<<"$OLD_REASON_LINE")"
OLD_REASON_SHA="$(sed -E 's/.* sha=([0-9a-f]*) -->$/\1/' <<<"$OLD_REASON_LINE")"

HEAD_SHA=""
head_sha() {
    [ -n "$HEAD_SHA" ] || HEAD_SHA="$(gh pr view "$PR" --json headRefOid --jq .headRefOid 2>/dev/null || true)"
    printf '%s' "$HEAD_SHA"
}

body_without_reason() {
    sed -E "/$DRAFT_REASON_OPEN_RE/,\#^$DRAFT_REASON_CLOSE\$#d" <<<"$BODY"
}

# Best-effort: a failed body edit warns but never changes the exit code.
write_body() {
    gh pr edit "$PR" --body-file - <<<"$1" >/dev/null 2>&1 \
        || echo "pr-ready: WARN: couldn't update PR #$PR's body (banner)" >&2
}

# Held at script start: restore a dropped banner / re-draft before any
# self-review time passes (issue #616). No-op when not held.
enforce_hold

refuse() {
    local reason="$1" code="$2" sha ts text who next lbl other_lbl
    # issue #612: one auto label per refusal kind (see _hold-label.sh).
    case "$reason" in
        review-block) lbl="$HOLD_LABEL_REVIEW"; other_lbl="$HOLD_LABEL_CI" ;;
        *)            lbl="$HOLD_LABEL_CI";     other_lbl="$HOLD_LABEL_REVIEW" ;;
    esac
    # issue #616: self-review may have run for minutes; a hold placed since
    # must not be overwritten by a body built from the start-of-script copy.
    refresh_hold
    enforce_hold
    sha="$(head_sha)"
    # Same reason on the same commit: leave the body alone, so the
    # ready-sweep.sh retries don't rewrite it every pass.
    if [ "$reason" != "$OLD_REASON" ] || [ "$sha" != "$OLD_REASON_SHA" ]; then
        ts="$(date -u '+%Y-%m-%d %H:%MZ')"
        who="$(gh pr view "$PR" --json headRefName --jq .headRefName 2>/dev/null \
            | sed -nE 's#^.*issue-([0-9]+)$#worker iss-\1#p' || true)"
        [ -n "$who" ] || who="the PR's worker"
        case "$reason" in
            review-block) text="self-review returned BLOCK (or failed) at $ts."
                          next="$who — fix the finding, push, re-run pr-ready.sh $PR — waiting on nothing" ;;
            ci-pending)   text="CI was still running at $ts."
                          next="coordinator (watcher, automatic) — re-runs pr-ready.sh $PR — waiting on CI to finish on ${sha:0:7}" ;;
            ci-unknown)   text="CI status couldn't be read at $ts."
                          next="coordinator (watcher, automatic) — re-runs pr-ready.sh $PR — waiting on CI status becoming readable" ;;
            ci-cancelled) text="CI run was cancelled or timed out on ${sha:0:7} at $ts (no check ever ran to a result)."
                          next="coordinator — 'gh run rerun <run-id>', then re-run pr-ready.sh $PR — waiting on the re-run finishing" ;;
            check-failing) text="the project's pre-ready check (WORKER_PR_READY_CHECK_CMD) failed on ${sha:0:7} at $ts."
                          next="$who — fix the failure, push, re-run pr-ready.sh $PR — waiting on nothing" ;;
            lint-failing) text="a repo lint (PR_READY_LINTS) failed on ${sha:0:7} at $ts."
                          next="$who — fix the lint output (see the worker pane), push, re-run pr-ready.sh $PR — waiting on nothing" ;;
            ci-failing)   text="CI failed on ${sha:0:7} at $ts."
                          next="$who — push a CI fix, re-run pr-ready.sh $PR — waiting on nothing" ;;
        esac
        # issue #1315: ci-pending also covers "every check skipped" (nothing is
        # running). Same reason word, so ready-sweep.sh / the watcher still retry it.
        if [ "$reason" = "ci-pending" ] && [ "${CI_ALL_SKIPPED:-0}" = "1" ]; then
            text="every CI check was skipped on ${sha:0:7}, so no test has run on this commit (checked $ts)."
            [ -n "${CI_ALL_SKIPPED_HIDDEN:-}" ] && text="every visible CI check was skipped on ${sha:0:7}, and an earlier real run hidden behind them failed or is still running (state: $CI_ALL_SKIPPED_HIDDEN; checked $ts), so it is not green."
            [ "${CI_ALL_SKIPPED_HIDDEN:-}" = "rerun" ] && text="an earlier real CI run on ${sha:0:7} was cancelled or timed out (not a test failure), and a later run with every check skipped hides it (checked $ts). It needs a re-run."
            [ "${CI_ALL_SKIPPED_HIDDEN:-}" = "fail" ] && text="CI FAILED on ${sha:0:7}: an earlier real run failed, and a later run with every check skipped hides it (checked $ts). Fix the failing CI and push; do not just wait."
            next="coordinator (watcher, automatic) — re-runs pr-ready.sh $PR; this refusal takes the PR out of draft, which starts the ready_for_review run where the workflow has one, and if no run appears the coordinator re-triggers it — waiting on a real CI run on ${sha:0:7}"
        fi
        [ "$reason" = "ci-pending" ] && [ "${CI_ALL_SKIPPED_HIDDEN:-}" = "fail" ] \
            && next="$who — fix the failed CI run hidden behind the skipped run, push, re-run pr-ready.sh $PR — waiting on nothing"
        [ "$reason" = "ci-pending" ] && [ "${CI_ALL_SKIPPED_HIDDEN:-}" = "rerun" ] \
            && next="coordinator — 'gh run rerun <run-id>' for the cancelled or timed-out run, then re-run pr-ready.sh $PR — waiting on the re-run finishing"
        [ "$HELD" = "1" ] && next="coordinator — whatever the ⛔ COORDINATOR HOLD banner's Next line says (a held PR is the coordinator's) — waiting on that banner's trigger"
        write_body "$(printf '<!-- SWARM_DRAFT_REASON: %s sha=%s -->\n> ⏳ **Held (label %s):** %s\n> **Next:** %s\n%s\n%s' \
            "$reason" "$sha" "$lbl" "$text" "$next" "$DRAFT_REASON_CLOSE" "$(body_without_reason)")"
    fi
    # issue #612: the label is the merge lock; draft now means only "worker
    # still writing", so a refused PR is un-drafted once the label is on. If the
    # label can't be applied the PR stays a draft (the old lock) rather than
    # becoming a ready PR with no lock at all. A held PR already carries its
    # own coordinator/operator label (enforce_hold above), so it gets no
    # second one.
    if [ "$HELD" != "1" ]; then
        if hold_label_add "$PR" "$lbl"; then
            hold_label_remove "$PR" "$other_lbl" || true
            if [ "$(gh pr view "$PR" --json isDraft --jq .isDraft 2>/dev/null || true)" = "true" ]; then
                gh pr ready "$PR" >/dev/null 2>&1 \
                    || echo "pr-ready: WARN: couldn't un-draft PR #$PR after labelling it $lbl" >&2
            fi
        else
            echo "pr-ready: WARN: couldn't apply $lbl to PR #$PR — leaving it a draft so it stays locked" >&2
        fi
    fi
    exit "$code"
}

# Advisory (#633): warn while renumbering is still cheap if another open PR
# adds the same migration version. Never blocks — the first PR to merge
# legitimately keeps the number — and any other exit (clean, error, no gh
# data) prints nothing but those relayed WARN lines.
OPEN_PR_CLASH_RC=0
# Time-bounded: a hung gh/git call must not hold up readying. A timeout (124) logs
# one line and readying proceeds (#736). On any other exit the check's stderr WARN
# lines (truncated PR file lists) are still relayed below; only its stdout stays silent.
# Output goes to files, not $(...): a surviving grandchild (a stuck gh/git) would
# otherwise keep the pipe open and block the substitution past the timeout.
# stderr is captured too so the check's warnings (e.g. the >300-file truncation
# notice) reach the caller instead of /dev/null (#736).
OPEN_PR_CLASH_TMP="$(mktemp)"
OPEN_PR_CLASH_ERR="$(mktemp)"
MIGRATION_CHECK_TIMEOUT_S="${MIGRATION_CHECK_TIMEOUT:-60}"
timeout -k 5 "$MIGRATION_CHECK_TIMEOUT_S" "$MIGRATION_CHECK" --against-open-prs "$PR" >"$OPEN_PR_CLASH_TMP" 2>"$OPEN_PR_CLASH_ERR" || OPEN_PR_CLASH_RC=$?
OPEN_PR_CLASH_OUT="$(cat "$OPEN_PR_CLASH_TMP")"
OPEN_PR_CLASH_ERRS="$(grep -E '^WARN' "$OPEN_PR_CLASH_ERR" || true)"
rm -f "$OPEN_PR_CLASH_TMP" "$OPEN_PR_CLASH_ERR"
if [ -n "$OPEN_PR_CLASH_ERRS" ]; then
    printf '%s\n' "$OPEN_PR_CLASH_ERRS" | sed 's/^/pr-ready: migration check: /' >&2
fi
if [ "$OPEN_PR_CLASH_RC" = 124 ] || [ "$OPEN_PR_CLASH_RC" = 137 ]; then
    echo "pr-ready: WARN: open-PR migration check timed out after ${MIGRATION_CHECK_TIMEOUT_S}s (exit $OPEN_PR_CLASH_RC) — a migration clash with a sibling PR may be unseen; readying anyway" >&2
fi
if [ "$OPEN_PR_CLASH_RC" = 6 ]; then
    echo "pr-ready: WARN: another open PR adds the same migration version as PR #$PR (not blocking):" >&2
    printf '%s\n' "$OPEN_PR_CLASH_OUT" | sed 's/^/          /' >&2
fi

# issue #731: a 🟢 rating must match the diff. risk-floor.sh --apply prints the
# lowest colour the diff allows; when the body's marker is below it, it bumps
# the marker and comments with the rule that fired, and the PR then takes the
# 🟡 path below (self-review). Fails toward review: if the floor can't be
# computed, a 🟢 PR is treated as 🟡 for this run (marker untouched). Kill
# switch RISK_FLOOR=0 (documented in .env.example).
if [ "$RISK" = "low" ] && [ "${RISK_FLOOR:-1}" != "0" ]; then
    FLOOR_RC=0
    FLOOR_OUT="$("$RISK_FLOOR_SCRIPT" --apply "$PR" 2>&1)" || FLOOR_RC=$?
    case "$FLOOR_RC" in
        0) : ;;
        10)
            echo "pr-ready: risk-floor: PR #$PR's diff is above 🟢 — rating bumped:"
            sed 's/^/          /' <<<"$FLOOR_OUT"
            if fresh="$(gh pr view "$PR" --json body --jq .body 2>/dev/null)"; then BODY="$fresh"; fi
            RISK="$(grep -oE '<!-- BLIND_MERGE_RISK: (low|medium|high) -->' <<<"$BODY" \
                | sed -n 1p | sed -E 's/.*: (low|medium|high) -->/\1/' || true)"
            [ -n "$RISK" ] || RISK=medium
            ;;
        *)
            echo "pr-ready: WARN: risk-floor.sh failed (exit $FLOOR_RC) — treating PR #$PR as medium for this run (fail toward review):" >&2
            sed 's/^/          /' <<<"$FLOOR_OUT" >&2
            RISK=medium
            ;;
    esac
fi

# issue #731: GREEN_REVIEW=1 sends a (still) 🟢 PR through the same review
# path as 🟡, with GREEN_REVIEW_MODEL (default haiku). Off by default: with
# GREEN_REVIEW unset or 0 nothing below differs from before.
REVIEW_KIND="$RISK"
REVIEW_MODEL_ARGS=()
if [ "$RISK" = "low" ] && [ "${GREEN_REVIEW:-0}" = "1" ]; then
    REVIEW_KIND=green
    REVIEW_MODEL_ARGS=(--model "${GREEN_REVIEW_MODEL:-haiku}")
fi

# issue #976: sub-second repo-wide lints run against the caller's checkout
# before readying. Workers run only the suites their change touches, so three
# PRs in two days (#966, #968, #974) added `| head -n 1` / `| grep -q` pipes
# and failed tests/test-no-awk-exit-pipe.sh in CI, each costing a CI round plus
# a fix round. PR_READY_LINTS is a space-separated list of repo-relative
# scripts (default: that lint); a listed script the checkout lacks is skipped.
# Same cwd rule as the ready check below: only when the checkout's HEAD is the
# PR head (the coordinator runs this from its own checkout, where the lint
# would judge unrelated code). A failure refuses with exit 6 and the lint's
# output; PR_READY_LINTS="" turns it off.
LINTS="${PR_READY_LINTS-tests/test-no-awk-exit-pipe.sh}"
if [ -n "$LINTS" ]; then
    LINT_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    LINT_PR_HEAD="$(head_sha)"
    LINT_CWD_HEAD="$(git rev-parse HEAD 2>/dev/null || true)"
    if [ -z "$LINT_ROOT" ] || [ -z "$LINT_PR_HEAD" ] || [ "$LINT_CWD_HEAD" != "$LINT_PR_HEAD" ]; then
        echo "pr-ready: repo lints skipped: cwd is not at PR head ${LINT_PR_HEAD:0:7} (push first, or run them from the worker checkout)" >&2
    elif [ -n "$(git status --porcelain 2>/dev/null)" ]; then
        echo "pr-ready: repo lints skipped: working tree has uncommitted changes (they would be linted instead of PR head ${LINT_PR_HEAD:0:7})" >&2
    else
        for lint in $LINTS; do
            [ -f "$LINT_ROOT/$lint" ] || continue
            LINT_LOG="$(mktemp)"
            set +e
            timeout -k 10 120 bash "$LINT_ROOT/$lint" >"$LINT_LOG" 2>&1
            LINT_RC=$?
            set -e
            if [ "$LINT_RC" -ne 0 ]; then
                echo "pr-ready: REFUSED — repo lint $lint exited $LINT_RC (124 = timed out). Output tail:" >&2
                tail -n 20 "$LINT_LOG" | sed 's/^/    /' >&2
                rm -f "$LINT_LOG"
                refuse lint-failing 6
            fi
            rm -f "$LINT_LOG"
            echo "pr-ready: repo lint $lint passed"
        done
    fi
fi

# issue #494: optional full check, once, right before readying. Projects keep
# the per-session check (WORKER_CHECK_CMD) fast and put the slow suite here.
# Unset/empty = no change in behaviour. Runs in the caller's cwd, but only when
# that checkout's HEAD is the PR head: the coordinator also runs this script
# from its own checkout (coordinator-watch.sh parked_green / ci_failing notes),
# where the check would test unrelated code and give a false pass or fail. On a
# mismatch it is skipped with a stderr line, never refused. A last-refusal
# banner of ci-* on this same commit means this script already got past this
# gate on it (the check runs before self-review and the CI gate), so a
# ready-sweep retry doesn't re-run a slow suite.
# CORRECTION: that inference was unsound (the banner may come from a run that
# skipped the check), so the skip now needs an explicit pass record instead:
# `.git/.../swarm-ready-check-pass` holding `pass sha=<full head sha>`, written
# only after the check ran and exited 0.
READY_CHECK_CMD="${WORKER_PR_READY_CHECK_CMD:-}"
if [ -n "$READY_CHECK_CMD" ]; then
    READY_CHECK_PR_HEAD="$(head_sha)"
    READY_CHECK_CWD_HEAD="$(git rev-parse HEAD 2>/dev/null || true)"
    # Pass record keyed by full head SHA, inside the checkout's git dir (never
    # tracked, gone with the worktree). A ci-* refusal banner is NOT proof the
    # check ran: it can come from a run that skipped the check (cwd not at the
    # PR head) or before the knob was set.
    READY_CHECK_PASS_FILE="$(git rev-parse --git-path swarm-ready-check-pass 2>/dev/null || echo /nonexistent/swarm-ready-check-pass)"
    if [ -z "$READY_CHECK_PR_HEAD" ] || [ "$READY_CHECK_CWD_HEAD" != "$READY_CHECK_PR_HEAD" ]; then
        READY_CHECK_PR_SHORT="${READY_CHECK_PR_HEAD:0:7}"
        echo "pr-ready: pre-ready check skipped: cwd is not at PR head ${READY_CHECK_PR_SHORT:-(unknown)}" >&2
    elif [ -n "$(git status --porcelain 2>/dev/null)" ]; then
        # Uncommitted edits would be checked (and a pass recorded) as if they were the pushed head.
        echo "pr-ready: pre-ready check skipped: working tree has uncommitted changes (checked code would not be PR head ${READY_CHECK_PR_HEAD:0:7})" >&2
    elif [ -f "$READY_CHECK_PASS_FILE" ] && [ "$(cat "$READY_CHECK_PASS_FILE" 2>/dev/null)" = "pass sha=$READY_CHECK_PR_HEAD" ]; then
        echo "pr-ready: ready check already passed on ${READY_CHECK_PR_HEAD:0:7} (pass record found) — not re-running"
    else
        READY_CHECK_TIMEOUT="${WORKER_PR_READY_CHECK_TIMEOUT:-1800}"
        READY_CHECK_LOG="$(mktemp)"
        echo "pr-ready: running WORKER_PR_READY_CHECK_CMD (started $(date +%T), timeout ${READY_CHECK_TIMEOUT}s): $READY_CHECK_CMD"
        set +e
        timeout -k 10 "$READY_CHECK_TIMEOUT" bash -c "$READY_CHECK_CMD" >"$READY_CHECK_LOG" 2>&1
        READY_CHECK_RC=$?
        set -e
        if [ "$READY_CHECK_RC" -ne 0 ]; then
            echo "pr-ready: REFUSED — WORKER_PR_READY_CHECK_CMD exited $READY_CHECK_RC (124 = timed out after ${READY_CHECK_TIMEOUT}s). Output tail:" >&2
            tail -n 20 "$READY_CHECK_LOG" | sed 's/^/    /' >&2
            rm -f "$READY_CHECK_LOG"
            refuse check-failing 6
        fi
        rm -f "$READY_CHECK_LOG"
        # Explicit pass record, written only here (the check ran and exited 0).
        mkdir -p "$(dirname "$READY_CHECK_PASS_FILE")" 2>/dev/null || true
        printf 'pass sha=%s\n' "$READY_CHECK_PR_HEAD" > "$READY_CHECK_PASS_FILE" 2>/dev/null || true
        echo "pr-ready: ready check PASS (exit 0)."
    fi
fi

SKIP_REVIEW=0
if [[ "$OLD_REASON" == ci-* ]] && [ -n "$OLD_REASON_SHA" ] && [ "$OLD_REASON_SHA" = "$(head_sha)" ]; then
    SKIP_REVIEW=1
fi

# issue #984 (cost): ready-sweep.sh's lone-swarm-hold:ci retry sets
# PR_READY_REUSE_REVIEW=1. That path has no ci-* banner, so without this every
# retry of a 🟡/🔴 PR would start a full paid review (and a review that outlives
# the sweep's timeout posts nothing, so the next sweep would start another).
# If ANY SWARM_SELF_REVIEW marker (any actor) already names the current head,
# reuse its verdict: BLOCK refuses, anything else skips the review step.
if [ "$SKIP_REVIEW" = "0" ] && [ "${PR_READY_REUSE_REVIEW:-0}" = "1" ]; then
    REUSE_VERDICT="$(gh pr view "$PR" --json comments 2>/dev/null \
        | jq -r --arg h "$(head_sha)" '[.comments[].body // "" | capture("SWARM_SELF_REVIEW: (?<v>[A-Z_]+) actor=[A-Za-z0-9_-]+ head=(?<h>[0-9a-f]+)"; "g") | select(.h == $h) | .v] | last // empty' 2>/dev/null || true)"
    case "$REUSE_VERDICT" in
        BLOCK)
            echo "pr-ready: REFUSED — the existing self-review of PR #$PR's current head is BLOCK; fix and re-push." >&2
            refuse review-block 2
            ;;
        '') ;;
        *)
            SKIP_REVIEW=1
            OLD_REASON_SHA="$(head_sha)"
            OLD_REASON="existing $REUSE_VERDICT review"
            ;;
    esac
fi

if [ "$SKIP_REVIEW" = "1" ]; then
    echo "pr-ready: self-review already passed on ${OLD_REASON_SHA:0:7} (last refusal was $OLD_REASON on this same commit) — going straight to the CI gate"
else
case "$REVIEW_KIND" in
    low)
        echo "pr-ready: risk=low — self-review not required (worker.md rubric); readying"
        ;;
    medium|high|green|"")
        if [ -z "$RISK" ]; then
            echo "pr-ready: WARN: no BLIND_MERGE_RISK marker found on PR #$PR's body — treating as medium (fail toward requiring review)" >&2
            RISK="medium"
        fi
        # issue #1064: the cap follows the EFFECTIVE rating ($RISK, already
        # bumped by risk-floor.sh --apply): high keeps WORKER_SELF_REVIEW_MAX_ROUNDS
        # (3), medium and low (only reviewed under GREEN_REVIEW=1) default to 1.
        case "$RISK" in
            low)    CAP_VAR=WORKER_SELF_REVIEW_MAX_ROUNDS_LOW;    MAX_ROUNDS="${WORKER_SELF_REVIEW_MAX_ROUNDS_LOW:-1}" ;;
            medium) CAP_VAR=WORKER_SELF_REVIEW_MAX_ROUNDS_MEDIUM; MAX_ROUNDS="${WORKER_SELF_REVIEW_MAX_ROUNDS_MEDIUM:-1}" ;;
            *)      CAP_VAR=WORKER_SELF_REVIEW_MAX_ROUNDS;        MAX_ROUNDS="${WORKER_SELF_REVIEW_MAX_ROUNDS:-3}" ;;
        esac
        if [ "${WORKER_SELF_REVIEW:-1}" = "0" ]; then
            # Checked HERE, before ever invoking self-review-pr.sh, rather
            # than relying on its own exit-4 "skipped" path: --force below
            # is mandatory for the retry case (see that comment), and
            # self-review-pr.sh's --force also bypasses ITS OWN
            # WORKER_SELF_REVIEW=0 check (--force means "run even when
            # WORKER_SELF_REVIEW=0" by its own docs) — passing --force
            # unconditionally would silently defeat the kill switch worker.md
            # documents. Gating on the same env var here, before the call,
            # keeps the kill switch intact while still letting --force do
            # its actual job once we've already decided to run.
            echo "pr-ready: self-review skipped (WORKER_SELF_REVIEW=0) — readying anyway. Flag this in your handoff."
        elif [ "$MAX_ROUNDS" = "0" ]; then
            echo "pr-ready: self-review disabled ($CAP_VAR=0) — readying anyway. Flag this in your handoff."
        else
            # Round count is read from the PR itself (prior SWARM_SELF_REVIEW
            # marker comments), not from this process's own memory — each
            # pr-ready.sh invocation is a fresh call from a worker that may
            # have retried across many separate commands in the same
            # conversation. A lookup failure (gh hiccup, unparseable count)
            # fails OPEN here (treated as round 0): the cap is a cost/time
            # guard, not a correctness gate — that's CI-green and BLOCK
            # below, which fail closed.
            # issue #601: excludes actor=coordinator/actor=operator marker
            # comments (self-review-pr.sh's --actor, posted by the
            # coordinator's own independent "Find ≠ fix" review or a manual
            # operator re-review) from the WORKER's own round budget — see
            # this file's header comment above. A marker with no actor=
            # attribute at all (posted before --actor existed) still counts,
            # same as an actor=worker one.
            # capture() ties the actor to the marker tag itself (the text
            # immediately after "SWARM_SELF_REVIEW: <VERDICT>"), not a bare
            # contains() anywhere in the comment body — a worker's own
            # review prose that happens to quote/discuss "actor=coordinator"
            # (as this very PR's does) must not get misread as a
            # coordinator round and silently excluded from its own count
            # (self-review finding, issue #601).
            ROUNDS_DONE="$(gh pr view "$PR" --json comments \
                --jq '[.comments[].body // "" | select(contains("SWARM_SELF_REVIEW:")) | (capture("SWARM_SELF_REVIEW: [A-Za-z_]+(?: actor=(?<actor>[A-Za-z0-9_-]+))?").actor // "worker") | select(. != "coordinator" and . != "operator")] | length' \
                2>/dev/null || true)"
            case "$ROUNDS_DONE" in
                ''|*[!0-9]*) ROUNDS_DONE=0 ;;
            esac
            if [ "$ONE_MORE_ROUND" = "1" ] && [ "$ROUNDS_DONE" -ge "$MAX_ROUNDS" ]; then
                echo "pr-ready: --one-more-round: allowing round $((ROUNDS_DONE + 1)) past the cap of $MAX_ROUNDS"
                MAX_ROUNDS=$((ROUNDS_DONE + 1))
            fi
            if [ "$ROUNDS_DONE" -ge "$MAX_ROUNDS" ]; then
                echo "pr-ready: self-review round cap reached ($ROUNDS_DONE/$MAX_ROUNDS rounds already posted on PR #$PR, $CAP_VAR=$MAX_ROUNDS) — not running another round."
                echo "          Move any remaining findings into the PR body's ## Follow-up suggestions block instead of another commit."
                # Skipping the round must not also skip the gate: check the
                # LATEST posted verdict (same capture pattern as
                # review-scoreboard.sh) so a PR capped right after a BLOCK
                # round still refuses instead of readying unreviewed
                # (self-review finding on this script's first version).
                # Deliberately NOT actor-scoped like ROUNDS_DONE above
                # (issue #601): a coordinator- or operator-found BLOCK is a
                # real finding and must still refuse readying even though it
                # doesn't count against the worker's own round budget.
                LATEST_VERDICT="$(gh pr view "$PR" --json comments \
                    --jq '[.comments[].body // "" | select(contains("SWARM_SELF_REVIEW:")) | capture("SWARM_SELF_REVIEW: (?<v>APPROVE_WITH_CAVEATS|APPROVE|BLOCK)").v] | last // empty' \
                    2>/dev/null || true)"
                if [ "$LATEST_VERDICT" = "BLOCK" ]; then
                    echo "pr-ready: REFUSED — PR #$PR's latest self-review verdict is BLOCK and the round cap means no further round will run to clear it." >&2
                    echo "          Fix the finding, then either re-run with --one-more-round (pr-ready.sh -y $PR), or get a human to ready it." >&2
                    refuse review-block 2
                fi
            else
            echo "pr-ready: risk=$RISK — running self-review (round $((ROUNDS_DONE + 1))/$MAX_ROUNDS: $SELF_REVIEW $PR --post --force --actor worker ${REVIEW_MODEL_ARGS[*]:-})..."
            rc=0
            # --force is required, not optional (self-review's own
            # self-review finding on this script's first version):
            # self-review-pr.sh's --post skips posting whenever ANY
            # SWARM_SELF_REVIEW comment already exists, regardless of
            # verdict (see its own header comment). Without --force, a
            # worker's documented retry path (BLOCK -> fix -> re-run
            # pr-ready.sh) would get a fresh APPROVE here but post
            # nothing — the PR would ready with a stale BLOCK marker as
            # its latest verdict, which is exactly the gate this script
            # exists to keep accurate. --actor worker is self-review-pr.sh's
            # own default (issue #601) — passed explicitly here so this,
            # the one call site that actually represents the worker's own
            # round, never silently drifts if that default ever changes.
            "$SELF_REVIEW" "$PR" --post --force --actor worker ${REVIEW_MODEL_ARGS[@]+"${REVIEW_MODEL_ARGS[@]}"} || rc=$?
            case "$rc" in
                0|3)
                    : # APPROVE / APPROVE_WITH_CAVEATS — proceed
                    ;;
                2)
                    # issue #439 self-review (round 7): deliberately does
                    # NOT print a bypass command. worker.md tells workers
                    # to call this wrapper instead of bare `gh pr ready`
                    # specifically so a BLOCK can't be readied past —
                    # handing that exact bypass to the worker the gate
                    # exists to slow down would defeat the whole point.
                    # Fix the finding and re-run; an operator who
                    # genuinely wants to override already knows they can
                    # run gh directly.
                    echo "pr-ready: REFUSED — self-review returned BLOCK on PR #$PR." >&2
                    echo "          Fix the finding and re-push, then re-run pr-ready.sh." >&2
                    refuse review-block 2
                    ;;
                *)
                    # self-review-pr.sh's own exit 4 (skipped,
                    # WORKER_SELF_REVIEW=0) is unreachable here — we always
                    # pass --force once we've decided to call it at all, and
                    # the WORKER_SELF_REVIEW=0 case is handled above, before
                    # this call, instead. So anything landing here is exit 1:
                    # per self-review-pr.sh's own header, that's EITHER a
                    # genuine gh/claude infra failure OR an unparseable
                    # verdict — a real BLOCK the review session failed to
                    # emit in the exact expected form. issue #446
                    # self-review: fails CLOSED here instead of WARNing and
                    # readying anyway — an unparseable verdict could be
                    # hiding a real BLOCK, and this gate exists precisely
                    # for the ambiguous cases.
                    echo "pr-ready: REFUSED — self-review-pr.sh exited $rc for PR #$PR (infra failure or an unparseable verdict — can't tell which from the exit code, so treating it as blocking)." >&2
                    echo "          Inspect the review output above, then fix the finding or re-run once the infra issue has cleared." >&2
                    refuse review-block 2
                    ;;
            esac
            fi
        fi
        ;;
esac
fi

hold_gate

# issue #473: a single `gh pr checks` snapshot, taken fresh right here, so
# readying never relies on a CI status the worker merely remembers or
# assumed from earlier in its own session (fand-etl PR #1063: readied with
# `lint-and-test` failing while the PR body claimed CI was green).
echo "pr-ready: confirming CI status for PR #$PR before readying..."
# The swarm/worker liveness status is not CI (ci_pr_checks drops it, #536).
set +e
ci_pr_checks "$PR"
set -e
case "$CHECKS_RC" in
    0)
        # issue #793: gh pr checks exits 0 for a CANCELLED-only run while still
        # printing a `fail` row. Never read exit 0 as green over such a row.
        if ci_checks_output_has_bad_row "$CHECKS_OUT"; then
            if ci_rollup_cancelled_only "$PR"; then
                echo "pr-ready: REFUSED — PR #$PR's CI run was cancelled or timed out, not failed (gh pr checks exited 0 but shows a fail row):" >&2
                echo "$CHECKS_OUT" >&2
                echo "          Re-run it with 'gh run rerun <run-id>' (find the id via 'gh run list --branch <branch>'), then re-run pr-ready.sh." >&2
                refuse ci-cancelled 7
            fi
            echo "pr-ready: REFUSED — PR #$PR has failing CI checks (gh pr checks exited 0 but shows a fail row):" >&2
            echo "$CHECKS_OUT" >&2
            refuse ci-failing 7
        fi
        # issue #1315: every row skipping (e.g. a draft guard skipped each lane)
        # exits 0 too, yet no test ran on this commit. Hold as pending.
        # Ready anyway when an earlier run on this head really passed and a later
        # all-skipped run (label / ready_for_review event) hides it (issue #1075,
        # same lookup as ci-wait.sh). The extra gh call happens only here; a
        # failed or unreadable lookup holds.
        if ci_checks_output_all_skipping "$CHECKS_OUT"; then
            MASKED_PASS=0
            SKIP_SHA="$(gh pr view "$PR" --json headRefOid --jq .headRefOid 2>/dev/null)" || SKIP_SHA=""
            # The flag is 1 when ANY workflow has a hidden pass, so also require
            # the overall state to be pass: workflow A passed, B failed (or is
            # still running), both hidden by later skipped runs, is not green.
            CI_ALL_SKIPPED_HIDDEN=""
            # A single failed workflow hidden by a skipped run has no masked
            # success (flag 0) yet is still a failure: name it (issue #1330).
            if [ -n "$SKIP_SHA" ] && ci_fallback_run_state "$SKIP_SHA"; then
                if [ "$CI_FALLBACK_STATE" = "fail" ]; then
                    # Only a real failure is a bug to fix; cancelled/timed_out
                    # (and the like) need a re-run, as for ci-cancelled.
                    if [ "${CI_FALLBACK_REAL_FAILURE:-1}" = "1" ]; then
                        CI_ALL_SKIPPED_HIDDEN="fail"
                    else
                        CI_ALL_SKIPPED_HIDDEN="rerun"
                    fi
                elif [ "${CI_FALLBACK_MASKED_SUCCESS:-0}" = "1" ]; then
                    if [ "$CI_FALLBACK_STATE" = "pass" ]; then
                        MASKED_PASS=1
                    else
                        CI_ALL_SKIPPED_HIDDEN="$CI_FALLBACK_STATE"
                    fi
                fi
            fi
            if [ "$MASKED_PASS" = "1" ]; then
                echo "pr-ready: every row of gh pr checks is skipping, but an earlier run on ${SKIP_SHA:0:7} passed (a later all-skipped run hides it) — treating as green." >&2
            else
                if [ -n "$CI_ALL_SKIPPED_HIDDEN" ]; then
                    echo "pr-ready: REFUSED — PR #$PR: every visible CI check was skipped, and an earlier run on ${SKIP_SHA:0:7} that they hide is $CI_ALL_SKIPPED_HIDDEN (a workflow failed or is still running), so not green:" >&2
                else
                    echo "pr-ready: REFUSED — PR #$PR: every CI check was skipped, so no test ran on this commit (not tested yet, not green):" >&2
                fi
                echo "$CHECKS_OUT" >&2
                if [ "$CI_ALL_SKIPPED_HIDDEN" = "fail" ]; then
                    echo "          An earlier run on this commit FAILED: fix CI and push (find it via 'gh run list --commit $SKIP_SHA'); do not just post ci-handoff and end." >&2
                elif [ "$CI_ALL_SKIPPED_HIDDEN" = "rerun" ]; then
                    echo "          An earlier run on this commit was cancelled or timed out (not a test failure): re-run it with 'gh run rerun <run-id>' (find it via 'gh run list --commit $SKIP_SHA'), then re-run pr-ready.sh. Workers: post the ci-handoff fyi and end." >&2
                else
                    echo "          Re-trigger CI (gh pr ready $PR --undo && gh pr ready $PR, or push), then re-run pr-ready.sh." >&2
                    echo "          Workers: post the ci-handoff fyi and end; the coordinator readies once CI is green." >&2
                fi
                CI_ALL_SKIPPED=1
                refuse ci-pending 4
            fi
        fi
        echo "pr-ready: CI checks green on PR #$PR."
        ;;
    8)
        echo "pr-ready: REFUSED — PR #$PR's CI checks are still pending (gh pr checks exit 8)." >&2
        echo "          Expected right after a push. Workers: post the ci-handoff fyi and end; the coordinator readies once CI is green." >&2
        refuse ci-pending 4
        ;;
    1)
        if ci_fallback_is_token_error "$CHECKS_OUT"; then
            # Fine-grained PAT: `gh pr checks` can't read Checks at all, so
            # its exit 1 here is a permission error, not a CI result. Route
            # to the same `gh run list --commit` fallback ci-wait.sh uses
            # (#513/#540) instead of reading this as failing CI (#560).
            echo "pr-ready: gh pr checks is not readable by this token (fine-grained PATs have no Checks permission) — falling back to the Actions-runs check for PR #$PR." >&2
            SHA="$(gh pr view "$PR" --json headRefOid --jq .headRefOid 2>/dev/null)" || SHA=""
            if [ -z "$SHA" ]; then
                echo "pr-ready: REFUSED — can't read CI status for PR #$PR: gh pr view failed while resolving the head commit for the Actions-runs fallback." >&2
                refuse ci-unknown 5
            fi
            if ci_fallback_run_state "$SHA"; then
                case "$CI_FALLBACK_STATE" in
                    pass)
                        echo "pr-ready: CI checks green on PR #$PR (via Actions-runs fallback)."
                        ;;
                    fail)
                        echo "pr-ready: REFUSED — PR #$PR has failing CI checks (via Actions-runs fallback):" >&2
                        echo "$CI_FALLBACK_DETAIL" >&2
                        refuse ci-failing 7
                        ;;
                    pending)
                        echo "pr-ready: REFUSED — PR #$PR's CI checks are still pending (via Actions-runs fallback)." >&2
                        echo "          Expected right after a push. Workers: post the ci-handoff fyi and end; the coordinator readies once CI is green." >&2
                        refuse ci-pending 4
                        ;;
                    *)
                        # Self-review finding: ci_fallback_run_state is called
                        # as an `if` condition, so `set -e` is suspended for
                        # everything it runs — an unrecognized CI_FALLBACK_STATE
                        # (should be unreachable; ci_fallback_run_state's own
                        # jq query only ever produces pass/fail/pending on its
                        # success path) must still fail closed here instead of
                        # silently falling through this case and reaching
                        # `gh pr ready` with no CI verdict at all.
                        echo "pr-ready: REFUSED — can't read CI status for PR #$PR: the Actions-runs fallback returned an unrecognized state ('$CI_FALLBACK_STATE')." >&2
                        refuse ci-unknown 5
                        ;;
                esac
            else
                echo "pr-ready: REFUSED — can't read CI status for PR #$PR: this token can't read Checks, and the Actions-runs fallback also failed ($CI_FALLBACK_DETAIL)." >&2
                echo "          This means unknown, not failing — get a human (or a token with Checks or Actions read) to confirm CI before readying." >&2
                refuse ci-unknown 5
            fi
        elif grep -qi "no checks reported" <<<"$CHECKS_OUT"; then
            # issue #473 round-2 self-review: "no checks reported" also
            # covers the ordinary post-push race where CI IS configured but
            # this commit's run hasn't registered yet (ci-wait.sh's own
            # issue #452 comment) — trusting the message alone would let a
            # worker ready within seconds of pushing, before CI even
            # started, reopening the #1063 failure the CI gate exists to
            # close. Disambiguate the same way ci-wait.sh does: a workflow
            # count of 0 means there is really nothing to wait for; any
            # other count (including an unreadable one) means treat it as
            # still pending.
            WORKFLOW_COUNT="$(gh api 'repos/{owner}/{repo}/actions/workflows' --jq '.total_count' 2>/dev/null || true)"
            if [ "$WORKFLOW_COUNT" = "0" ]; then
                echo "pr-ready: WARN: PR #$PR has no CI checks configured on this repo at all (0 workflows) — proceeding." >&2
            else
                # issue #639: workflows exist, but may all `paths-ignore`
                # (or fail to match a `paths` allowlist) this PR's changed
                # files — a docs-only PR in a repo whose CI skips docs paths
                # would otherwise be read as "run not registered yet" and
                # refused forever (ready-sweep.sh retries it on an endless
                # loop, never resolving). ci_fallback_workflows_relevant_to_pr
                # (_ci-fallback.sh) checks the actual path filters; only its
                # "no" means confidently excluded — everything else
                # (including a parse failure) fails toward the pre-existing
                # pending refusal below.
                ci_fallback_workflows_relevant_to_pr "$PR"
                if [ "$CI_FALLBACK_RELEVANT" = "no" ] && [ "${CI_FALLBACK_RELEVANT_REASON:-}" = "path+base-branch" ]; then
                    echo "pr-ready: WARN: no CI applies to PR #$PR (path filter and base branch both exclude it): $CI_FALLBACK_RELEVANT_DETAIL — no check will ever register. Proceeding." >&2
                elif [ "$CI_FALLBACK_RELEVANT" = "no" ] && [ "${CI_FALLBACK_RELEVANT_REASON:-}" = "base-branch" ]; then
                    # issue #670: stacked PR, base branch excluded by every
                    # pull_request workflow's branches filter.
                    echo "pr-ready: WARN: no CI applies to PR #$PR (base branch excluded): $CI_FALLBACK_RELEVANT_DETAIL — no check will ever register. Proceeding." >&2
                elif [ "$CI_FALLBACK_RELEVANT" = "no" ]; then
                    echo "pr-ready: WARN: PR #$PR's changed files are excluded by every pull_request/push workflow's path filter ($CI_FALLBACK_RELEVANT_DETAIL) — no check will ever register. Proceeding." >&2
                else
                    echo "pr-ready: REFUSED — PR #$PR reports 'no checks reported' but this repo has CI configured for these files — this commit's run likely hasn't registered yet." >&2
                    echo "          Expected right after a push. Workers: post the ci-handoff fyi and end; the coordinator readies once CI is green." >&2
                    refuse ci-pending 4
                fi
            fi
        else
            echo "pr-ready: REFUSED — PR #$PR has failing CI checks:" >&2
            echo "$CHECKS_OUT" >&2
            refuse ci-failing 7
        fi
        ;;
    *)
        echo "pr-ready: REFUSED — gh pr checks $PR exited $CHECKS_RC (unexpected):" >&2
        echo "$CHECKS_OUT" >&2
        refuse ci-unknown 4
        ;;
esac

# issue #616: the CI snapshot above takes time too. Re-check the hold, which
# also refreshes $BODY so the banner strip below edits the live body rather
# than the start-of-script copy (which would drop a banner added meanwhile).
hold_gate
if [ -n "$OLD_REASON_LINE" ]; then
    echo "pr-ready: removing the draft-reason banner from PR #$PR"
    write_body "$(body_without_reason)"
    hold_gate   # last check, right before gh pr ready
fi

echo "pr-ready: gh pr ready $PR"
gh pr ready "$PR"

# issue #612: lift the labels this script owns. Ordered AFTER `gh pr ready`
# on purpose: if anything fails between the two the PR is ready but still
# locked, never unlocked but still a draft. A coordinator/operator label would
# have exited 3 above, so only swarm-hold:ci / :review can be on the PR here.
LABEL_RC=0
hold_label_remove "$PR" "$HOLD_LABEL_CI" || LABEL_RC=1
hold_label_remove "$PR" "$HOLD_LABEL_REVIEW" || LABEL_RC=1
if [ "$LABEL_RC" != 0 ]; then
    echo "pr-ready: PR #$PR is ready but a swarm-hold label could not be removed — it stays locked until someone runs: gh pr edit $PR --remove-label $HOLD_LABEL_CI --remove-label $HOLD_LABEL_REVIEW" >&2
    exit 1
fi
