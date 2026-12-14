#!/usr/bin/env bash
#
# test-shape-ci-handoff.sh — issue #572: workers do not wait on CI after their
# final push; they post a `ci-handoff:` outbox note and end terminal, and the
# coordinator checks once, never waits, and readies (pr-ready.sh). This pins both
# halves so a prompt edit cannot leave one side without the other.
set -euo pipefail

green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
P="$ROOT/prompts"
NOTE='ci-handoff: PR #'

for f in worker.md worker-bare.md; do
    grep -qF "$NOTE" "$P/$f" || red "$f lacks the 'ci-handoff:' note shape"
    grep -q 'never `blocked` for CI' "$P/$f" || red "$f lacks 'never blocked for CI'"
    grep -qF 'head=<full sha> risk=' "$P/$f" || red "$f ci-handoff lacks head SHA + risk"
    # No worker instruction to run ci-wait.sh remains (only prohibitions).
    if grep -n 'ci-wait\.sh' "$P/$f" | grep -vi 'no `ci-wait.sh`' >/dev/null; then
        red "$f still mentions ci-wait.sh outside a prohibition"
    fi
    green "$f: ci-handoff worker side present, no ci-wait instruction"
done

for mode in resident work; do
    _rendered="$("$ROOT/scripts/render-coordinator-prompt.sh" "$mode" "$ROOT")"
    grep -qF 'ci-handoff: PR #N head=<sha> risk=<r>' <<<"$_rendered" || red "rendered $mode prompt lacks ci-handoff handling"
    grep -q 'gh pr checks N' <<<"$_rendered" || red "rendered $mode prompt ci-handoff lacks the single gh pr checks"
    grep -q 'never wait' <<<"$_rendered" || red "rendered $mode prompt ci-handoff lost never-wait"
    grep -qE 'ci-wait(\.sh)? N' <<<"$_rendered" && red "rendered $mode prompt ci-handoff still runs ci-wait.sh"
    grep -q 'pr-ready\.sh N' <<<"$_rendered" || red "rendered $mode prompt ci-handoff does not run pr-ready.sh"
    grep -q 'BLOCK or review failure' <<<"$_rendered" || red "rendered $mode prompt lost the pr-ready exit-2 BLOCK-or-review-failure clause"
    grep -q 'Never ready on remembered CI' <<<"$_rendered" || red "rendered $mode prompt lost the #473 never-remembered-CI rule"
    green "rendered $mode prompt: coordinator checks CI once and readies with pr-ready.sh"
done

# Issue #945: the conflict brief and pr-ready.sh must not tell workers to wait
# on CI (ci-wait.sh ... until green); the old wording must not come back.
for f in scripts/_conflict-brief.sh scripts/pr-ready.sh; do
    # Issue #948: the pre-#947 pr-ready.sh wording ("Run 'scripts/ci-wait.sh $PR' to wait ...")
    # slipped past the until-green regex; assert it is gone too.
    if grep -qF "ci-wait.sh \$PR' to wait" "$ROOT/$f"; then
        red "$f still tells workers to run ci-wait.sh \$PR to wait"
    fi
    if grep -nE 'ci-wait\.sh.*until[^.]*green' "$ROOT/$f" >/dev/null; then
        red "$f tells workers to ci-wait.sh until green"
    fi
    green "$f: no 'ci-wait.sh ... until green' instruction"
done
# Every CI-pending refusal (checks pending, fallback pending, no-checks-yet) must
# carry the worker line, not just one of them.
n=$(grep -cF 'Workers: post the ci-handoff fyi and end' "$ROOT/scripts/pr-ready.sh" || true)
n_pending=$(grep -c 'refuse ci-pending 4' "$ROOT/scripts/pr-ready.sh" || true)
[ "$n" -ge 3 ] && [ "$n" -eq "$n_pending" ] \
    || red "pr-ready.sh: $n 'Workers:' lines for $n_pending ci-pending refusals (want all, >=3)"
green "pr-ready.sh: all $n CI-pending messages addressed to workers"

# Issue #948: exit 4 means pending/unreadable only; failing or cancelled CI is exit 7.
grep -qE 'refuse ci-(failing|cancelled) 4' "$ROOT/scripts/pr-ready.sh" \
    && red "pr-ready.sh gives failing/cancelled CI the pending exit code (4)"
for f in worker.md worker-bare.md; do
    grep -q 'exit 7' "$P/$f" || red "$f does not say exit 7 (CI failed/cancelled) is not a handoff"
done
grep -q 'exit 7' "$ROOT/scripts/_conflict-brief.sh" || red "conflict brief lacks exit 7"
green "exit 7 (failed/cancelled CI) split from exit 4 and named in worker prompts + conflict brief"
