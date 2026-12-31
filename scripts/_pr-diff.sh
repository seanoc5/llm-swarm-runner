#!/usr/bin/env bash
# shellcheck disable=SC2034  # PR_DIFF_* are read by the sourcing script
# _pr-diff.sh — source me. Read a PR's diff even when GitHub refuses it (#1221).
#
# GitHub answers HTTP 406 ("diff exceeded the maximum number of files (300)")
# for a big PR, so a bare `gh pr diff` can never succeed there. pr_diff tries
# `gh pr diff` first; only on that 406-style refusal does it build the same
# diff locally (fetch the PR head and the base branch, `git diff base...head`).
#
#   pr_diff <PR#>   prints the diff on stdout. Returns:
#       0  diff printed (PR_DIFF_SOURCE=gh|local)
#       1  failed for another reason (network, auth...); PR_DIFF_ERR names it
#       2  GitHub refused as too large AND the local fallback failed too;
#          PR_DIFF_ERR names why, PR_DIFF_TOO_LARGE=1
#   Run it in the current shell (not in $(...)) to read the PR_DIFF_* vars:
#       pr_diff "$PR" >"$tmp" || rc=$?
#   PR_DIFF_FETCH_TIMEOUT (default 60s) bounds each git fetch; never prompts.
PR_DIFF_SOURCE=""; PR_DIFF_ERR=""; PR_DIFF_TOO_LARGE=0

_pr_diff_local() {   # _pr_diff_local <PR#>: git diff base...head, or return 1
    local pr="$1" root head base base_sha t="${PR_DIFF_FETCH_TIMEOUT:-60}"
    root="$(git rev-parse --show-toplevel 2>/dev/null)" \
        || { PR_DIFF_ERR="not inside a git checkout, so no local diff"; return 1; }
    head="$(gh pr view "$pr" --json headRefOid --jq .headRefOid 2>/dev/null || true)"
    base="$(gh pr view "$pr" --json baseRefName --jq .baseRefName 2>/dev/null || true)"
    if [ -z "$head" ] || [ -z "$base" ]; then PR_DIFF_ERR="could not read the PR head/base from gh"; return 1; fi
    if ! git -C "$root" cat-file -e "$head^{commit}" 2>/dev/null; then
        GIT_TERMINAL_PROMPT=0 timeout "$t" git -C "$root" fetch --quiet origin "pull/$pr/head" >/dev/null 2>&1 \
            || { PR_DIFF_ERR="could not fetch the PR head ${head:0:7} from origin"; return 1; }
    fi
    GIT_TERMINAL_PROMPT=0 timeout "$t" git -C "$root" fetch --quiet origin "$base" >/dev/null 2>&1 \
        || { PR_DIFF_ERR="could not fetch base branch $base from origin"; return 1; }
    base_sha="$(git -C "$root" rev-parse --verify --quiet "FETCH_HEAD^{commit}" 2>/dev/null)" \
        || { PR_DIFF_ERR="base branch $base unreadable after fetch"; return 1; }
    git -C "$root" diff --no-color --no-ext-diff "$base_sha...$head" 2>/dev/null \
        || { PR_DIFF_ERR="git diff $base...${head:0:7} failed"; return 1; }
}

pr_diff() {
    local pr="$1" errf out outf
    PR_DIFF_SOURCE=""; PR_DIFF_ERR=""; PR_DIFF_TOO_LARGE=0
    errf="$(mktemp)"
    if out="$(gh pr diff "$pr" 2>"$errf")"; then
        rm -f "$errf"; PR_DIFF_SOURCE=gh; printf '%s\n' "$out"; return 0
    fi
    if grep -qE 'HTTP 406|diff exceeded the maximum|too_large' "$errf"; then
        PR_DIFF_TOO_LARGE=1
        outf="$(mktemp)"   # a file, not $(...): PR_DIFF_ERR must survive
        if _pr_diff_local "$pr" >"$outf" && [ -s "$outf" ]; then
            PR_DIFF_SOURCE=local; PR_DIFF_TOO_LARGE=0
            cat "$outf"; rm -f "$errf" "$outf"; return 0
        fi
        rm -f "$outf"
        [ -n "$PR_DIFF_ERR" ] || PR_DIFF_ERR="local diff came back empty"
        PR_DIFF_ERR="GitHub refused the diff as too large (HTTP 406) and the local fallback failed: $PR_DIFF_ERR"
        rm -f "$errf"; return 2
    fi
    PR_DIFF_ERR="$(grep -v '^[[:space:]]*$' "$errf" | sed -n 1p | cut -c1-200)"
    [ -n "$PR_DIFF_ERR" ] || PR_DIFF_ERR="gh pr diff failed"
    rm -f "$errf"; return 1
}
