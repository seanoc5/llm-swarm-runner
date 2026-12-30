#!/usr/bin/env bash
#
# test-agy-trust.sh — issue #1249: entrypoint.sh writes the agy container
# settings with the worker's own worktree (and only it) in trustedWorkspaces,
# and leaves the file alone for non-agy workers. No docker needed.
set -euo pipefail

red() { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v jq >/dev/null || { echo "SKIP: jq not installed"; exit 0; }

T="$(mktemp -d -t agy-trust-XXXXXX)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/wt-issue-1249" "$T/odd \"dir\""

run_entry() { # <workdir> <worker_cmd> <home>
    (cd "$1" && HOME="$3" WORKER_CMD="$2" GEMINI_API_KEY=k SKIP_GRADLE_HOME_CHECK=1 \
        bash "$ROOT/entrypoint.sh" true)
}

for wd in "$T/wt-issue-1249" "$T/odd \"dir\""; do
    H="$T/home-$(basename "$wd" | tr -dc 'a-z0-9')"; mkdir -p "$H"
    wd_real="$(cd "$wd" && pwd)"
    run_entry "$wd" agy "$H"
    F="$H/.gemini/antigravity-cli/settings.json"
    [ "$(jq -r '.modelProvider' "$F")" = gemini ] || red "modelProvider lost: $(cat "$F")"
    [ "$(jq -c '.trustedWorkspaces' "$F")" = "$(jq -cn --arg p "$wd_real" '[$p]')" ] \
        || red "trustedWorkspaces is not exactly [$wd_real]: $(cat "$F")"
done
green "agy settings trust exactly the worktree path (incl. quote in path)"

H="$T/home-claude"; mkdir -p "$H"
run_entry "$T/wt-issue-1249" claude "$H"
[ ! -e "$H/.gemini" ] || red "non-agy worker got agy settings"
green "claude path unchanged (no agy settings written)"
