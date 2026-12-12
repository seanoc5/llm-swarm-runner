#!/usr/bin/env bash
#
# test-shape-next-line-rule.sh — issue #635: the prompts carry the single
# "**Next:** <who> — <action> — waiting on <trigger>" rule and its trigger
# check. Deliberately minimal greps; the behaviour is tested in
# test-pr-ready.sh, test-ready-sweep.sh and test-shape-stale-wait-note.sh.
set -euo pipefail

green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

for f in worker.md worker-bare.md; do
    grep -q 'single who-acts line' "$ROOT/prompts/$f" || red "$f: missing the Next-line rule"
    grep -q 'gh pr view N --json state,mergedAt\|gh pr view N$' "$ROOT/prompts/$f" || red "$f: missing the trigger check"
    grep -q '^\*\*Next:\*\* <who> — <action> — waiting on' "$ROOT/prompts/$f" || red "$f: handoff template lacks a Next line"
    green "$f carries the Next rule, trigger check and handoff line"
done

C="$(mktemp -t next-line-coord-XXXXXX.md)"
trap 'rm -f "$C"' EXIT
LLM_SWARM_DIR="$ROOT" "$ROOT/scripts/render-coordinator-prompt.sh" resident > "$C"
grep -q '^   > \*\*Next:\*\* <worker iss-N | coordinator | operator>' "$C" || red "coordinator prompt: HOLD banner lacks a Next line"
grep -q 'run `gh pr view N --json state,mergedAt`: if N already merged' "$C" || red "coordinator prompt: missing the trigger check"
grep -qi "quote the PR's \*\*Next:\*\* line" "$C" || red "coordinator prompt: digest doesn't quote the Next line"
green "coordinator resident render: HOLD Next line, trigger check, digest quoting"

green "ALL TESTS PASSED"
