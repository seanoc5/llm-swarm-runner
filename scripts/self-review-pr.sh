#!/usr/bin/env bash
#
# self-review-pr.sh — Run the fresh-context adversarial self-review on an
# open PR and (optionally) post the verdict as a machine-parseable PR comment.
#
# This turns the worker-side self-review *convention* (prompts/worker.md
# § "Self-review before merge") into *machinery*: a script any party can run
# — worker, coordinator, watcher, CI — whose verdict is parseable from the
# exit code and from a marker comment on the PR. "Review as harness
# machinery, not prompt convention" is a concept adopted from Nate B.
# Jones's ringer (original implementation, no code copied — attribution in
# docs/ringer-adoptions.md #2).
#
# The review itself is the existing skill prompt
# (prompts/skill-self-review.md) fed to a fresh Claude or Codex session together
# with the PR title/body and full diff — zero shared context with whoever
# wrote the code; that's the point.
#
# Usage:
#   self-review-pr.sh <PR#> [--post] [--force] [--rerun] [--model <id>] [--actor <name>]
#   self-review-pr.sh <PR#> --caveats-nonblocking <issue#> --actor coordinator|operator
#
#   --post    also post the verdict as a PR comment with a
#             <!-- SWARM_SELF_REVIEW: <VERDICT> actor=<name> head=<sha> -->
#             marker (head= is the PR head commit that was reviewed).
#             Idempotent: skips posting if a marker comment already exists
#             (--force re-posts).
#   --force   run even when WORKER_SELF_REVIEW=0, and re-post over an
#             existing marker comment when the head is unreadable. It does
#             NOT re-review a head this actor already reviewed (issue #599:
#             pr-ready.sh always passes --force, and must still dedupe).
#   --rerun   re-review a head this actor already reviewed (the once-per-
#             (head, actor) no-op is skipped). Use for a deliberate second
#             opinion, e.g. the coordinator's different-model re-review.
#   --model   model for the review session (default: $SELF_REVIEW_MODEL,
#             else $WORKER_MODEL for Codex, else the CLI's default).
#             The marker also records `model=<id>` (last attribute; `default`
#             when no model was named): swarm-merge.sh --auto-high needs two
#             bare APPROVEs from two different named models (issue #1011).
#   --actor   who is running this round — "worker" (default), "coordinator",
#             or "operator". Recorded in the posted marker's actor=<name>
#             attribute (issue #601): scripts/pr-ready.sh's round cap
#             (WORKER_SELF_REVIEW_MAX_ROUNDS) counts only actor=worker
#             rounds against the worker, so an independent "Find ≠ fix"
#             review the coordinator or operator runs on top of the
#             worker's own rounds never eats into the worker's budget. The
#             BLOCK/latest-verdict gate itself still looks at EVERY actor's
#             marker — a coordinator- or operator-found BLOCK blocks
#             readying same as a worker-found one; only the round COUNT is
#             actor-scoped. Pass --actor coordinator from
#             prompts/coordinator.md's "Find ≠ fix" dispatch, and --actor
#             operator for a manual re-review from a shell.
#   --caveats-nonblocking <issue#>
#             runs NO review: records that the latest coordinator/operator
#             APPROVE_WITH_CAVEATS on the current head has only non-blocking
#             caveats, tracked in follow-up <issue#>, by posting
#             `<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=<name>
#             head=<sha> caveats=nonblocking followup=<issue#> -->`.
#             swarm-merge.sh --auto-medium Gate 9 accepts that marker.
#             Refuses (exit 1) unless the actor is coordinator/operator, the
#             issue exists, and that review is APPROVE_WITH_CAVEATS on the
#             current head. Exit 0 once posted.
#   SELF_REVIEW_MAX_FILE_BYTES  (default 200000) a file whose diff section is
#             larger than this is left out of the review prompt (issue #789:
#             a 2.8 MB CSV pushed a PR past the model's context limit).
#             0 disables the size threshold.
#   SELF_REVIEW_MAX_DELETED_LINES  (default 500) a deleted data file (non-code
#             extension) with more removed lines than this, or any deleted file
#             over SELF_REVIEW_MAX_FILE_BYTES, collapses to one stat line
#             "path: deleted, N lines (content omitted)" (issue #828). 0 = off.
#   SELF_REVIEW_EXCLUDE  space- or comma-separated globs (e.g. "data/*.csv
#             *.lock"); matching files are always left out. `*` matches `/`.
#             A bare name like "*.csv" matches in any directory.
#   SELF_REVIEW_MAX_PROMPT_BYTES  (default 1500000) if the prompt is still
#             larger after exclusion, exit 1 with the next step instead of
#             sending it to a model that will refuse it.
#             Every excluded file is named (path, bytes, lines) in the
#             review prompt and in the printed/posted verdict. Nothing is
#             truncated: a file is either in the prompt whole or listed.
#   SELF_REVIEW_CMD selects claude, codex, or agy; defaults to WORKER_CMD when
#             it is codex or agy, otherwise claude for compatibility.
#   SELF_REVIEW_UNSET_API_KEY=1  run `claude -p` under `env -u
#             ANTHROPIC_API_KEY`, so the review uses the claude.ai login
#             instead of an exhausted/unrelated API key a project .envrc
#             exported (issue #673).
#
#   Later rounds (issue #611): when the PR already has owner/member/
#             collaborator-authored SWARM_SELF_REVIEW comments, the prompt also
#             carries the last SELF_REVIEW_PRIOR_ROUNDS (default 4) of them
#             (each cut to SELF_REVIEW_PRIOR_ROUND_BYTES, default 4000) and the
#             diff from the last reviewed head to the current head, plus
#             prompts/skill-self-review-followup.md: BLOCK only for an
#             unresolved prior BLOCK or a new BLOCK in the new commits.
#             SELF_REVIEW_CONVERGE=0 disables this; SELF_REVIEW_SINCE_MAX_BYTES
#             (default 200000) caps the since-last-review diff.
# Exit codes (gate-friendly — swarm-merge.sh consumes the marker comment):
#   0  APPROVE
#   3  APPROVE_WITH_CAVEATS
#   2  BLOCK
#   4  skipped (WORKER_SELF_REVIEW=0 and no --force)
#   1  error (gh/agent failure, unparseable verdict, bad args)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL="${LLM_SWARM_DIR:-$SCRIPT_DIR/..}/prompts/skill-self-review.md"

PR=""
POST=0
FORCE=0
RERUN=0
ACTOR="worker"
NONBLOCKING_FOLLOWUP=""
MODEL="${SELF_REVIEW_MODEL:-}"
REVIEW_CMD="${SELF_REVIEW_CMD:-claude}"
if [ -z "${SELF_REVIEW_CMD:-}" ]; then
    case "${WORKER_CMD:-}" in
        codex|agy) REVIEW_CMD="$WORKER_CMD" ;;
    esac
fi
if [ "$REVIEW_CMD" = "codex" ] || [ "$REVIEW_CMD" = "agy" ]; then
    MODEL="${SELF_REVIEW_MODEL:-${WORKER_MODEL:-}}"
fi
while [ $# -gt 0 ]; do
    case "$1" in
        --post)  POST=1 ;;
        --force) FORCE=1 ;;
        --rerun) RERUN=1 ;;
        --model) shift; MODEL="${1:-}" ;;
        --actor) shift; ACTOR="${1:-}" ;;
        --caveats-nonblocking) shift; NONBLOCKING_FOLLOWUP="${1:-}"
            [[ "$NONBLOCKING_FOLLOWUP" =~ ^[0-9]+$ ]] \
                || { echo "ERROR: --caveats-nonblocking needs a follow-up issue number" >&2; exit 1; } ;;
        -h|--help) sed -n '2,102p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "ERROR: unknown flag '$1'" >&2; exit 1 ;;
        *)  [ -z "$PR" ] || { echo "ERROR: multiple PR numbers" >&2; exit 1; }
            PR="$1" ;;
    esac
    shift
done
[ -n "$PR" ] || { echo "Usage: $0 <PR#> [--post] [--force] [--model <id>] [--actor <name>]" >&2; exit 1; }
case "$ACTOR" in
    worker|coordinator|operator) ;;
    *) echo "ERROR: --actor must be worker, coordinator, or operator (got '$ACTOR')" >&2; exit 1 ;;
esac

# --- record non-blocking caveats (no review run) ----------------------------
if [ -n "$NONBLOCKING_FOLLOWUP" ]; then
    command -v gh >/dev/null 2>&1 || { echo "ERROR: gh required" >&2; exit 1; }
    [ "$ACTOR" != worker ] \
        || { echo "ERROR: --caveats-nonblocking needs --actor coordinator or operator (the author never judges its own caveats)" >&2; exit 1; }
    # The follow-up must be a real, OPEN issue that mentions this PR, so an
    # old/closed/unrelated issue can't stand in for it (issue #687).
    FOLLOWUP_JSON="$(gh issue view "$NONBLOCKING_FOLLOWUP" --json url,state,title,body,labels 2>/dev/null || true)"
    FOLLOWUP_URL="$(jq -r '.url // ""' <<<"$FOLLOWUP_JSON" 2>/dev/null || true)"
    [[ "$FOLLOWUP_URL" == */issues/"$NONBLOCKING_FOLLOWUP" ]] \
        || { echo "ERROR: follow-up #$NONBLOCKING_FOLLOWUP is not an issue in this repo — file it first" >&2; exit 1; }
    [ "$(jq -r '.state // ""' <<<"$FOLLOWUP_JSON")" = OPEN ] \
        || { echo "ERROR: follow-up #$NONBLOCKING_FOLLOWUP is not OPEN — file a new open follow-up for PR #$PR" >&2; exit 1; }
    jq -e --arg re "#$PR([^0-9]|\$)" --arg lb "from-pr-$PR" '(((.title // "") + "\n" + (.body // "")) | test($re)) or any(.labels[]?; .name == $lb)' <<<"$FOLLOWUP_JSON" >/dev/null 2>&1 \
        || { echo "ERROR: follow-up #$NONBLOCKING_FOLLOWUP does not mention #$PR in its title or body and lacks label from-pr-$PR — it must reference the PR whose caveats it tracks" >&2; exit 1; }
    PR_JSON="$(gh pr view "$PR" --json comments,headRefOid)" \
        || { echo "ERROR: gh pr view $PR failed" >&2; exit 1; }
    HEAD_SHA="$(jq -r '.headRefOid // ""' <<<"$PR_JSON")"
    # Same selection as swarm-merge.sh Gate 9: latest independent marker.
    LAST="$(jq -r '.comments[] | select(.authorAssociation as $a | ["OWNER","MEMBER","COLLABORATOR"] | index($a)) | .body // ""' <<<"$PR_JSON" \
        | grep -oE 'SWARM_SELF_REVIEW: [A-Z_]+ actor=(coordinator|operator)( head=[0-9a-f]+)?( excluded=[0-9]+)?' | tail -1 || true)"
    LAST_VERDICT="$(sed -E 's/^SWARM_SELF_REVIEW: ([A-Z_]+).*/\1/' <<<"$LAST")"
    LAST_HEAD="$(grep -oE 'head=[0-9a-f]+' <<<"$LAST" | cut -d= -f2 || true)"
    LAST_EXCLUDED="$(grep -oE 'excluded=[0-9]+' <<<"$LAST" | cut -d= -f2 || true)"
    if [ -z "$HEAD_SHA" ] || [ "$LAST_VERDICT" != APPROVE_WITH_CAVEATS ] || [ "$LAST_HEAD" != "$HEAD_SHA" ]; then
        echo "ERROR: latest coordinator/operator review on PR #$PR is '${LAST:-<none>}', not APPROVE_WITH_CAVEATS on head ${HEAD_SHA:-<unreadable>}." >&2
        echo "       Run self-review-pr.sh $PR --post --force --actor $ACTOR first." >&2
        exit 1
    fi
    COMMENT="$(printf '<!-- SWARM_SELF_REVIEW: APPROVE_WITH_CAVEATS actor=%s head=%s caveats=nonblocking followup=%s%s -->\n## Caveats recorded as non-blocking\n\nThe %s judged the caveats in the review of %s not about correctness, security, data loss, or schema/migrations. Follow-up: #%s.\n' \
        "$ACTOR" "$HEAD_SHA" "$NONBLOCKING_FOLLOWUP" "${LAST_EXCLUDED:+ excluded=$LAST_EXCLUDED}" "$ACTOR" "${HEAD_SHA:0:7}" "$NONBLOCKING_FOLLOWUP")"
    gh pr comment "$PR" --body "$COMMENT" || { echo "ERROR: gh pr comment failed" >&2; exit 1; }
    echo "PR #$PR: caveats recorded as non-blocking (follow-up #$NONBLOCKING_FOLLOWUP, head $HEAD_SHA)"
    exit 0
fi

[ -r "$SKILL" ] || { echo "ERROR: skill prompt not readable: $SKILL" >&2; exit 1; }
command -v gh >/dev/null 2>&1 || { echo "ERROR: gh required" >&2; exit 1; }
case "$REVIEW_CMD" in
    claude|codex|agy) ;;
    *) echo "ERROR: unsupported SELF_REVIEW_CMD: $REVIEW_CMD" >&2; exit 1 ;;
esac
command -v "$REVIEW_CMD" >/dev/null 2>&1 || { echo "ERROR: $REVIEW_CMD CLI required" >&2; exit 1; }

if [ "${WORKER_SELF_REVIEW:-1}" = "0" ] && [ "$FORCE" = "0" ]; then
    echo "self-review: skipped — WORKER_SELF_REVIEW=0 (use --force to run anyway)"
    exit 4
fi

# --- gather PR content ------------------------------------------------------
# Head SHA read BEFORE the diff and recorded in the marker as head=<sha>, so
# swarm-merge.sh --auto-medium can require an APPROVE on the exact commit it
# merges. A push landing between these two reads makes the recorded head
# older than the reviewed diff, which the gate sees as a mismatch and
# refuses: fail closed.
HEAD_SHA="$(gh pr view "$PR" --json headRefOid --jq .headRefOid 2>/dev/null || true)"

# Once per (head, actor) (issue #599): a --post run is a no-op when an
# owner/member/collaborator-authored marker for THIS head by THIS actor
# already exists; the prior verdict is replayed as the exit code. A worker
# round plus the coordinator's independent "Find ≠ fix" round on one head
# are still two reviews (different actors); only a same-actor repeat is
# skipped. Markers without head= (pre-#601) never match. --rerun re-runs; --force
# does not (it only bypasses the WORKER_SELF_REVIEW=0 kill switch).
if [ "$POST" = "1" ] && [ "$RERUN" = "0" ] && [ -n "$HEAD_SHA" ]; then
    PRIOR="$(gh pr view "$PR" --json comments 2>/dev/null | jq -r --arg a "$ACTOR" --arg h "$HEAD_SHA" '
        [.comments[]? | select(.authorAssociation as $x | ["OWNER","MEMBER","COLLABORATOR"] | index($x))
         | (.body // "") | capture("SWARM_SELF_REVIEW: (?<v>[A-Z_]+) actor=(?<a>[A-Za-z0-9_-]+) head=(?<h>[0-9a-f]+)"; "g")
         | select(.a == $a and .h == $h) | .v]
        | last // ""' 2>/dev/null || true)"
    case "$PRIOR" in
        APPROVE|APPROVE_WITH_CAVEATS|BLOCK)
            echo "self-review: skipped — PR #$PR head ${HEAD_SHA:0:7} already has an actor=$ACTOR review ($PRIOR); --rerun to re-run"
            case "$PRIOR" in APPROVE) exit 0 ;; BLOCK) exit 2 ;; *) exit 3 ;; esac ;;
    esac
fi

DIFF="$(gh pr diff "$PR")" || { echo "ERROR: gh pr diff $PR failed" >&2; exit 1; }

# --- leave oversized / excluded files out of the diff (issue #789) ----------
# Split the diff per file; a file over SELF_REVIEW_MAX_FILE_BYTES or matching
# SELF_REVIEW_EXCLUDE is replaced by a one-line stub, and listed (path, bytes,
# lines) in EXCLUDED_NOTE, which goes into the prompt and the posted verdict.
MAX_FILE_BYTES="${SELF_REVIEW_MAX_FILE_BYTES:-200000}"
MAX_DELETED_LINES="${SELF_REVIEW_MAX_DELETED_LINES:-500}"
MAX_PROMPT_BYTES="${SELF_REVIEW_MAX_PROMPT_BYTES:-1500000}"
EXCLUDE_GLOBS="${SELF_REVIEW_EXCLUDE:-}"
EXCLUDED_NOTE=""
EXCLUDED_COUNT=0
# Non-code = data extensions, dump/lock/generated files, or git-marked binary.
is_noncode_file() {   # is_noncode_file <path> <diff-section-file>
    case "${1,,}" in
        *.csv|*.tsv|*.json|*.jsonl|*.ndjson|*.parquet|*.avro|*.orc|*.xlsx|*.xls|*.geojson) return 0 ;;
        *dump*.sql|*.sql.gz|*.lock|*.min.js|*.min.css|*.map|*.snap|*.svg) return 0 ;;
    esac
    grep -qE '^(Binary files .* differ|GIT binary patch)' "$2"
}
filter_diff() {
    local secdir sec hdr path bytes lines glob hit del_lines out="" list="" GLOBS=()
    # Split without letting bash expand the globs against the cwd.
    set -f; read -ra GLOBS <<<"${EXCLUDE_GLOBS//,/ }"; set +f
    secdir="$(mktemp -d -t swarm-review-split-XXXXXX)"
    printf '%s\n' "$DIFF" | awk -v d="$secdir" '
        /^diff --git / { n++ }
        { f = sprintf("%s/sec.%06d", d, n)
          if (f != prev) { if (prev != "") close(prev); prev = f }
          print > f }
        END { if (prev != "") close(prev) }'
    for sec in "$secdir"/sec.*; do
        [ -e "$sec" ] || continue
        hdr="$(head -n1 "$sec")"
        bytes="$(wc -c < "$sec")"; lines="$(wc -l < "$sec")"
        path="${hdr##* b/}"
        hit=""; del_lines=""
        if [[ "$hdr" == "diff --git "* ]]; then
            # Size alone only excludes NON-code (data/generated/binary). A big
            # source file stays in the prompt, so an APPROVE never silently
            # skipped code; if it makes the prompt too big, the prompt cap
            # below fails the run with the next step instead.
            if [ "$MAX_FILE_BYTES" -gt 0 ] && [ "$bytes" -gt "$MAX_FILE_BYTES" ] && is_noncode_file "$path" "$sec"; then
                hit="over ${MAX_FILE_BYTES} bytes, non-code"
            fi
            # Pure deletion (issue #828): the removed content is not code to
            # review, so a deleted data file of >MAX_DELETED_LINES lines, or a
            # deleted file of any kind over MAX_FILE_BYTES, collapses to a
            # stat line (a 73,706-row CSV deletion blew the prompt past 1.5M tokens).
            if [ -z "$hit" ] && grep -q '^deleted file mode' "$sec"; then
                local dl; dl="$(grep -c '^-[^-]' "$sec" || true)"
                if { [ "$MAX_DELETED_LINES" -gt 0 ] && [ "$dl" -gt "$MAX_DELETED_LINES" ] && is_noncode_file "$path" "$sec"; } ||
                   { [ "$MAX_FILE_BYTES" -gt 0 ] && [ "$bytes" -gt "$MAX_FILE_BYTES" ]; }; then
                    del_lines="$(printf "%'d" "$dl")"
                    hit="deleted file, content omitted"
                fi
            fi
            for glob in "${GLOBS[@]}"; do
                # shellcheck disable=SC2053
                if [[ "$path" == $glob || "$path" == */$glob ]]; then hit="matches SELF_REVIEW_EXCLUDE '$glob'"; break; fi
            done
        fi
        if [ -n "$del_lines" ]; then
            list+="- ${path}: deleted, ${del_lines} lines (content omitted) — ${bytes} bytes, ${lines} diff lines (${hit})"$'\n'
            out+="${hdr}"$'\n'"[${path}: deleted, ${del_lines} lines (content omitted)]"$'\n'
        elif [ -n "$hit" ]; then
            list+="- ${path} — ${bytes} bytes, ${lines} diff lines (${hit})"$'\n'
            out+="${hdr}"$'\n'"[FILE EXCLUDED FROM REVIEW: ${bytes} bytes, ${lines} diff lines — not shown]"$'\n'
        else
            out+="$(cat "$sec")"$'\n'
        fi
    done
    rm -rf "$secdir"
    DIFF="${out%$'\n'}"
    EXCLUDED_NOTE="$list"
    EXCLUDED_COUNT="$(printf '%s' "$list" | grep -c '^- ' || true)"
}
filter_diff
if [ -n "$EXCLUDED_NOTE" ]; then
    EXCLUDED_NOTE="Files left out of this review (too large or excluded by project setting) — their content was NOT reviewed:
${EXCLUDED_NOTE}"
    echo "self-review: ${EXCLUDED_NOTE}" >&2
fi
BODY="$(gh pr view "$PR" --json title,body --jq '"\(.title)\n\n\(.body)"')" \
    || { echo "ERROR: gh pr view $PR failed" >&2; exit 1; }

# --- check out the PR head for the reviewer (issue #930) ----------------------
# The reviewer verifies claims by reading files. Those must be the PR head, not
# whatever the caller's cwd has checked out (a coordinator's main checkout can
# lag origin by many commits and produced false "doesn't exist" caveats). So
# materialise HEAD_SHA in a throwaway detached worktree and point the reviewer
# at it. If that fails, fall back to the caller's checkout but say so in the
# prompt, so the reviewer treats on-disk files as possibly stale.
HEAD_WT=""
HEAD_NOTE=""
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cleanup_review() {
    [ -z "${REVIEW_FILE:-}" ] || rm -f "$REVIEW_FILE"
    [ -z "${SCRATCH:-}" ] || rm -rf "$SCRATCH"
    if [ -n "$HEAD_WT" ]; then
        git -C "$REPO_ROOT" worktree remove --force "$HEAD_WT" >/dev/null 2>&1 || rm -rf "$HEAD_WT"
        git -C "$REPO_ROOT" worktree prune >/dev/null 2>&1 || true
    fi
}
trap cleanup_review EXIT
if [ -n "$HEAD_SHA" ]; then
    _cur_head="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || true)"
    if [ "$_cur_head" = "$HEAD_SHA" ] && git -C "$REPO_ROOT" diff-index --quiet HEAD -- 2>/dev/null; then
        # Already cleanly checked out at the exact PR head (normal case inside a
        # worker container whose parent .git is read-only; diff-index ignores
        # untracked .swarm/ state). Skip creating a throwaway worktree so
        # `git worktree add` never fails on ro .git.
        HEAD_NOTE="Repository files: $REPO_ROOT is already a clean checkout of PR #$PR at head $HEAD_SHA. Read files there."
    else
        if ! git -C "$REPO_ROOT" cat-file -e "$HEAD_SHA^{commit}" 2>/dev/null; then
            # Unattended: never prompt for credentials, and bound the wait so a
            # slow network cannot hang the review. Failure falls through to the
            # existing worktree-add fallback below, which warns again if it fails.
            if ! GIT_TERMINAL_PROMPT=0 timeout "${SELF_REVIEW_FETCH_TIMEOUT:-60}" \
                git -C "$REPO_ROOT" fetch --quiet origin "pull/$PR/head" >/dev/null 2>&1; then
                echo "self-review: WARNING — could not fetch PR #$PR head ${HEAD_SHA:0:7} from origin (failed or timed out after ${SELF_REVIEW_FETCH_TIMEOUT:-60}s); using local objects only" >&2
            fi
        fi
        _wt="$(mktemp -d -t swarm-review-head-XXXXXX)"
        if git -C "$REPO_ROOT" worktree add --quiet --detach "$_wt" "$HEAD_SHA" >/dev/null 2>&1; then
            HEAD_WT="$_wt"
            HEAD_NOTE="Repository files: a checkout of PR #$PR at head $HEAD_SHA is at $HEAD_WT. Read files there. Do not read any other checkout of this repository: it may not be at the PR head."
        else
            rm -rf "$_wt"
            echo "self-review: WARNING — could not check out PR head ${HEAD_SHA:0:7}; reviewing against $REPO_ROOT, which may not be at the PR head" >&2
            HEAD_NOTE="Repository files: the PR head ${HEAD_SHA:-<unknown>} could NOT be checked out. Files under $REPO_ROOT may be stale and may not match the PR. Rely on the diff, and say so in the review for any claim you could not verify at the head."
        fi
    fi
else
    echo "self-review: WARNING — PR head unreadable; reviewing against $REPO_ROOT, which may not be at the PR head" >&2
    HEAD_NOTE="Repository files: the PR head could NOT be determined. Files under $REPO_ROOT may be stale; rely on the diff and say so for any claim you could not verify."
fi

# --- CI status of the head (issue #1041) --------------------------------------
# The reviewer cannot run `gh pr checks` (read-only allowlist), so without this
# it answered "CI was red on <old sha>; get a green run" even after CI went
# green, and a medium PR never reached a bare APPROVE. Hand it the check-run
# summary for the CURRENT head instead. Unreadable -> say so, never guess.
CI_NOTE=""
if [ -n "$HEAD_SHA" ]; then
    CI_ROLLUP="$(gh pr view "$PR" --json statusCheckRollup 2>/dev/null || true)"
    # Keep only the latest run per check name (by startedAt; issue #1084): a
    # CANCELLED run superseded by a later run of the same name on the same head
    # (per-ref cancel-in-progress CI) is not a CI gap.
    CI_LINES="$(jq -r '
        [.statusCheckRollup[]? | {n: (.name // .context // "check"), t: (.startedAt // ""),
            s: ((if (.conclusion // .state // "") == "" then (.status // "PENDING") else (.conclusion // .state) end)) }]
        | sort_by(.t) | group_by(.n) | map(last)
        | if length == 0 then "no check runs reported for this head yet"
          else (group_by(.s) | map("\(.[0].s): \(length) (\([.[].n] | unique | .[0:6] | join(", ")))") | join("\n")) end' \
        <<<"$CI_ROLLUP" 2>/dev/null || true)"
    if [ -n "$CI_LINES" ]; then
        CI_NOTE="Check runs for the current head ${HEAD_SHA:0:7}, read just now by the review script. This is authoritative. Results on earlier heads are stale and superseded; do not caveat on them. A check shown as pending or absent is not a failure and not a reason to caveat; only a failing state here (FAILURE, ERROR, TIMED_OUT, CANCELLED, STARTUP_FAILURE, ACTION_REQUIRED) is.
${CI_LINES}"
    else
        CI_NOTE="Check runs for the current head ${HEAD_SHA:0:7} could not be read (the review has no network access to checks). State that CI is unverified; do not infer CI results."
    fi
fi

# --- earlier rounds (issue #611: converging review) -------------------------
# Later rounds get the findings of earlier rounds plus the diff since the last
# reviewed head, and are told to BLOCK only on an unresolved prior BLOCK or a
# new BLOCK-level problem in the new commits (prompts/skill-self-review-followup.md).
# Only owner/member/collaborator-authored markers count, same as the gates.
# SELF_REVIEW_CONVERGE=0 turns this off (every round is then a from-scratch review).
# since_delta (issue #920): the PR's OWN changes since the last reviewed head.
# A raw LAST_REVIEWED...HEAD_SHA diff after a rebase also contains every commit
# that landed on the base branch meanwhile, and the reviewer may BLOCK on those.
# `git range-diff` compares the two PR commit series, each relative to its own
# merge-base, so a pure rebase yields all-"=" pairs (empty delta) and a changed
# commit shows only the diff of its patches. Returns 1 (caller falls back to the
# GitHub compare API) when the base or either head is not available locally.
since_delta() {
    local base_ref base_tip old_mb new_mb out
    base_ref="$(gh pr view "$PR" --json baseRefName --jq .baseRefName 2>/dev/null || true)"
    [ -n "$base_ref" ] || return 1
    base_tip=""
    for r in "refs/remotes/origin/$base_ref" "refs/heads/$base_ref"; do
        git -C "$REPO_ROOT" rev-parse --verify --quiet "$r^{commit}" >/dev/null 2>&1 && { base_tip="$r"; break; }
    done
    [ -n "$base_tip" ] || return 1
    git -C "$REPO_ROOT" cat-file -e "$LAST_REVIEWED^{commit}" 2>/dev/null || return 1
    git -C "$REPO_ROOT" cat-file -e "$HEAD_SHA^{commit}" 2>/dev/null || return 1
    old_mb="$(git -C "$REPO_ROOT" merge-base "$LAST_REVIEWED" "$base_tip" 2>/dev/null)" || return 1
    new_mb="$(git -C "$REPO_ROOT" merge-base "$HEAD_SHA" "$base_tip" 2>/dev/null)" || return 1
    out="$(git -C "$REPO_ROOT" range-diff --no-color "$old_mb..$LAST_REVIEWED" "$new_mb..$HEAD_SHA" 2>/dev/null)" || return 1
    # Every pair unchanged ("=") means the PR's own patches are identical.
    if ! grep -qvE '^ *[0-9-]+: +[0-9a-f-]+ = [0-9-]+: +[0-9a-f-]+ ' <<<"$out"; then
        SINCE_DIFF=""
        SINCE_NOTE="the PR's own changes are identical to the last reviewed head ${LAST_REVIEWED:0:7} (rebase only); nothing new to review since then"
    else
        SINCE_DIFF="PR commits compared with git range-diff against the last reviewed head ${LAST_REVIEWED:0:7}, each series relative to its own merge-base ('=' unchanged, '!' changed with the diff of the two patches, '>' new, '<' dropped). Default-branch commits are not included."$'\n\n'"$out"
    fi
    return 0
}

FOLLOWUP_SKILL="${LLM_SWARM_DIR:-$SCRIPT_DIR/..}/prompts/skill-self-review-followup.md"
PRIOR_ROUNDS=""        # text of earlier rounds (newest last); empty = first round
SINCE_DIFF=""          # diff between the last reviewed head and HEAD_SHA
SINCE_NOTE=""          # why SINCE_DIFF is empty, when it is
PRIOR_MAX_ROUNDS="${SELF_REVIEW_PRIOR_ROUNDS:-4}"
PRIOR_MAX_BYTES="${SELF_REVIEW_PRIOR_ROUND_BYTES:-4000}"
SINCE_MAX_BYTES="${SELF_REVIEW_SINCE_MAX_BYTES:-200000}"
if [ "${SELF_REVIEW_CONVERGE:-1}" != "0" ] && [ -r "$FOLLOWUP_SKILL" ]; then
    PRIOR_JSON="$(gh pr view "$PR" --json comments 2>/dev/null | jq -c --argjson n "$PRIOR_MAX_ROUNDS" --argjson cap "$PRIOR_MAX_BYTES" '
        [.comments[]? | select(.authorAssociation as $x | ["OWNER","MEMBER","COLLABORATOR"] | index($x))
         | (.body // "") | select(test("SWARM_SELF_REVIEW: [A-Z_]+ actor="))
         | {head: (capture("head=(?<h>[0-9a-f]+)").h // ""),
            marker: (capture("SWARM_SELF_REVIEW: (?<v>[A-Z_]+) actor=(?<a>[A-Za-z0-9_-]+)") | "\(.v) actor=\(.a)"),
            text: (sub("^<!--[^\n]*-->\n"; "") | split("<sub>")[0] | .[0:$cap])}]
        | .[-$n:]' 2>/dev/null || true)"
    if [ -n "$PRIOR_JSON" ] && [ "$(jq 'length' <<<"$PRIOR_JSON" 2>/dev/null || echo 0)" -gt 0 ]; then
        PRIOR_ROUNDS="$(jq -r 'to_entries[] | "### Round \(.key + 1): \(.value.marker) on head \(.value.head[0:7])\n\(.value.text)\n"' <<<"$PRIOR_JSON")"
        # Latest earlier round on a head other than the current one.
        LAST_REVIEWED="$(jq -r --arg h "${HEAD_SHA:-}" '[.[] | select(.head != "" and .head != $h) | .head] | last // ""' <<<"$PRIOR_JSON")"
        if [ -z "$LAST_REVIEWED" ] || [ -z "$HEAD_SHA" ]; then
            SINCE_NOTE="no earlier round reviewed a different head, so there is no 'since last review' diff"
        elif since_delta; then
            :  # SINCE_DIFF / SINCE_NOTE set by since_delta (issue #920)
        elif SINCE_DIFF="$(gh api "repos/{owner}/{repo}/compare/${LAST_REVIEWED}...${HEAD_SHA}" -H 'Accept: application/vnd.github.diff' 2>/dev/null)" && [ -n "$SINCE_DIFF" ]; then
            if [ "${#SINCE_DIFF}" -gt "$SINCE_MAX_BYTES" ]; then
                SINCE_DIFF="${SINCE_DIFF:0:$SINCE_MAX_BYTES}"$'\n'"[since-last-review diff cut at ${SINCE_MAX_BYTES} bytes; the full diff below is complete]"
            fi
        else
            SINCE_DIFF=""
            SINCE_NOTE="could not fetch the diff from ${LAST_REVIEWED:0:7} to ${HEAD_SHA:0:7} (force-push or API error); judge the prior findings against the full diff"
        fi
    fi
fi

# --- run the fresh-context review ------------------------------------------
MODEL_OPTS=()
[ -n "$MODEL" ] && MODEL_OPTS=(--model "$MODEL")
review_payload() {
    printf '%s\n\n' "$(cat "$SKILL")"
    if [ -n "$PRIOR_ROUNDS" ]; then
        printf '%s\n\n' "$(cat "$FOLLOWUP_SKILL")"
    fi
    printf -- '--- PR ---\n%s\n\n' "$BODY"
    [ -z "$HEAD_NOTE" ] || printf -- '--- CHECKOUT ---\n%s\n\n' "$HEAD_NOTE"
    [ -z "$CI_NOTE" ] || printf -- '--- CI STATUS ---\n%s\n\n' "$CI_NOTE"
    if [ -n "$PRIOR_ROUNDS" ]; then
        printf -- '--- PRIOR ROUNDS ---\n%s\n' "$PRIOR_ROUNDS"
        if [ -n "$SINCE_DIFF" ]; then
            printf -- '--- CHANGES SINCE LAST REVIEW ---\n%s\n\n' "$SINCE_DIFF"
        else
            printf -- '--- CHANGES SINCE LAST REVIEW ---\n(not available: %s)\n\n' "$SINCE_NOTE"
        fi
    fi
    [ -z "$EXCLUDED_NOTE" ] || printf -- '--- NOT REVIEWED ---\n%s\nState in your review that these files were not examined.\n\n' "$EXCLUDED_NOTE"
    printf -- '--- DIFF ---\n%s\n' "$DIFF"
}
PAYLOAD_BYTES="$(review_payload | wc -c)"
if [ "$PAYLOAD_BYTES" -gt "$MAX_PROMPT_BYTES" ]; then
    echo "ERROR: review prompt is ${PAYLOAD_BYTES} bytes, over SELF_REVIEW_MAX_PROMPT_BYTES=${MAX_PROMPT_BYTES}, even after excluding large files." >&2
    echo "       Next step: split the PR, or add the bulky paths to SELF_REVIEW_EXCLUDE (e.g. SELF_REVIEW_EXCLUDE='data/*'), or lower SELF_REVIEW_MAX_FILE_BYTES (now ${MAX_FILE_BYTES})." >&2
    exit 1
fi
if [ "$REVIEW_CMD" = "codex" ]; then
    # Capture only the final answer: progress/tool output must not be parsed
    # as a verdict. A review has no reason to write to the project checkout.
    REVIEW_FILE="$(mktemp -t swarm-review-XXXXXX)"
    if ! review_payload | codex exec "${MODEL_OPTS[@]}" ${HEAD_WT:+-C "$HEAD_WT"} --sandbox read-only \
            -c 'approval_policy="never"' --output-last-message "$REVIEW_FILE" - >&2; then
        echo "ERROR: codex exec review invocation failed" >&2
        exit 1
    fi
    REVIEW="$(cat "$REVIEW_FILE")"
elif [ "$REVIEW_CMD" = "agy" ]; then
    # Stream the payload over stdin (stream-json) so large PR diffs never hit
    # Linux's 128 KB per-argv limit. Run from a scratch dir with read-only
    # --settings (no --dangerously-skip-permissions; writes denied, read-only
    # inspection commands allowed). Note: in agy headless mode, any unallowed
    # run_command aborts the turn with response="" and denied_actions — so
    # allow common read-only git/file commands and instruct the reviewer to
    # prefer built-in file tools (view_file, grep_search, find_by_name, list_dir).
    command -v jq >/dev/null 2>&1 || { echo "ERROR: jq required for agy self-review" >&2; exit 1; }
    SCRATCH="$(mktemp -d -t swarm-review-scratch-XXXXXX)"
    REVIEW_FILE="$(mktemp -t swarm-review-XXXXXX.jsonl)"
    : "${GH_REPO:=$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || true)}"
    [ -z "$GH_REPO" ] || export GH_REPO
    AGY_REVIEW_SETTINGS='{"permissions":{"allow":["command(gh pr diff)","command(git log)","command(git show)","command(git diff)","command(git status)","command(ls)","command(rg)","command(grep)","command(wc)","command(head)","command(tail)","command(cat)","command(nl)","command(find)"],"deny":["write_file","edit_file","write_to_file","replace_file_content","multi_replace_file_content","sed_file"]}}'
    if ! { review_payload; printf '\n--- TOOL NOTE ---\nPrefer built-in read tools (view_file, grep_search, find_by_name, list_dir) over shell commands; unallowed shell commands abort headless agy with empty output.\n'; } \
            | jq -Rsc '{event:"user", message:{content:.}}' \
            | (cd "$SCRATCH" && agy "${MODEL_OPTS[@]}" --disable-slash-commands \
                --settings "$AGY_REVIEW_SETTINGS" --add-dir "${HEAD_WT:-$REPO_ROOT}" \
                --input-format stream-json --output-format stream-json) > "$REVIEW_FILE"; then
        echo "--- agy review output (last 20 lines) ---" >&2
        tail -n 20 "$REVIEW_FILE" >&2
        echo "---" >&2
        echo "ERROR: agy review invocation failed" >&2
        exit 1
    fi
    AGY_RESULT_LINE="$(grep -F '"event":"result"' "$REVIEW_FILE" 2>/dev/null | tail -n 1 || true)"
    AGY_STATUS="$(printf '%s' "$AGY_RESULT_LINE" | jq -r '.result.status // ""' 2>/dev/null || true)"
    if [ "$AGY_STATUS" != "SUCCESS" ]; then
        echo "--- agy review result ---" >&2
        printf '%s\n' "${AGY_RESULT_LINE:-<no result event>}" >&2
        echo "---" >&2
        echo "ERROR: agy review did not succeed (status=${AGY_STATUS:-missing})" >&2
        exit 1
    fi
    REVIEW="$(printf '%s' "$AGY_RESULT_LINE" | jq -r '.result.response // ""')"
    if [ -z "$REVIEW" ]; then
        AGY_DENIED="$(printf '%s' "$AGY_RESULT_LINE" | jq -c '.result.denied_actions // empty' 2>/dev/null || true)"
        [ -z "$AGY_DENIED" ] || echo "ERROR: agy review produced empty response due to denied_actions: $AGY_DENIED" >&2
    fi
else
    # ANTHROPIC_API_KEY, when set, outranks the claude.ai login. Optionally
    # drop it for this call (#673).
    CLAUDE_ENV=()
    [ "${SELF_REVIEW_UNSET_API_KEY:-0}" = "1" ] && CLAUDE_ENV=(env -u ANTHROPIC_API_KEY)
    # `claude -p` reports API errors on stdout, so keep REVIEW on failure and
    # show it instead of discarding it (#673).
    #
    # Read-only (issue #599): the review gets only Read/Grep/Glob plus three
    # git/gh read prefixes, and `dontAsk` denies everything else instead of
    # prompting, so it can neither write files nor run a test suite (46 of
    # 356 fand-etl reviews ran suites; one wrote a probe test into the
    # worker's worktree). It runs from a scratch dir so stray output cannot
    # land in a worktree; the repo is readable via --add-dir. GH_REPO keeps
    # `gh pr diff` working from there.
    SCRATCH="$(mktemp -d -t swarm-review-scratch-XXXXXX)"
    : "${GH_REPO:=$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || true)}"
    [ -z "$GH_REPO" ] || export GH_REPO
    READONLY_OPTS=(--tools "Read,Grep,Glob,Bash"
        --allowedTools "Read" "Grep" "Glob" "Bash(gh pr diff:*)" "Bash(git log:*)" "Bash(git show:*)"
        --permission-mode dontAsk --add-dir "${HEAD_WT:-$REPO_ROOT}")
    if REVIEW="$(review_payload \
            | (cd "$SCRATCH" && "${CLAUDE_ENV[@]}" claude -p "${MODEL_OPTS[@]}" --no-chrome "${READONLY_OPTS[@]}"))"; then
        :
    else
        echo "--- claude -p output (last 20 lines) ---" >&2
        printf '%s\n' "$REVIEW" | tail -n 20 >&2
        echo "---" >&2
        if [ -n "${ANTHROPIC_API_KEY:-}" ] && [ "${SELF_REVIEW_UNSET_API_KEY:-0}" != "1" ]; then
            echo "NOTE: ANTHROPIC_API_KEY is set, so the review ran on API-key auth, not the claude.ai login. Retry with: env -u ANTHROPIC_API_KEY (or SELF_REVIEW_UNSET_API_KEY=1)." >&2
        fi
        echo "ERROR: claude -p review invocation failed" >&2
        exit 1
    fi
fi

# The review session sometimes wraps the verdict token in markdown
# (backticks, bold, a code fence) despite the skill prompt's "no markdown"
# instruction — strip leading wrapping before matching so a good verdict
# isn't misread as unparseable (#213). Trailing wrapping is harmless: the
# case patterns below match with arbitrary suffixes.
VERDICT_LINE="$(printf '%s\n' "$REVIEW" \
    | sed 's/^[[:space:]`*]*//' \
    | awk '/^(APPROVE|APPROVE_WITH_CAVEATS:|BLOCK:)/ && !d {print; d=1}' || true)"
case "$VERDICT_LINE" in
    APPROVE*CAVEATS:*) VERDICT="APPROVE_WITH_CAVEATS"; EXIT=3 ;;
    APPROVE*)          VERDICT="APPROVE";              EXIT=0 ;;
    BLOCK:*)           VERDICT="BLOCK";                EXIT=2 ;;
    *)
        echo "ERROR: no verdict token in review output:" >&2
        printf '%s\n' "$REVIEW" >&2
        exit 1
        ;;
esac

echo "PR #$PR self-review verdict: $VERDICT"
echo "---"
printf '%s\n' "$REVIEW"
[ -z "$EXCLUDED_NOTE" ] || printf '\n%s' "$EXCLUDED_NOTE"
echo "---"

# --- optionally post as a PR comment ---------------------------------------
if [ "$POST" = "1" ]; then
    # With a known head, the (head, actor) no-op above already decided; only an
    # unreadable head falls back to "any marker blocks the post" (issue #599:
    # otherwise a worker marker would stop the coordinator's first post).
    if [ "$FORCE" = "0" ] && [ -z "$HEAD_SHA" ] && gh pr view "$PR" --json comments \
            --jq '.comments[].body' 2>/dev/null | grep 'SWARM_SELF_REVIEW:' >/dev/null; then
        echo "post: skipped — PR #$PR already has a SWARM_SELF_REVIEW comment (--force to re-post)"
    else
        # actor=<ACTOR> (issue #601): scripts/pr-ready.sh's round cap reads
        # this attribute to exclude coordinator-/operator-run rounds from
        # the WORKER's own budget — see this script's --actor header
        # comment. Always present (not just when non-default) so a
        # consumer never has to treat a missing attribute as implicitly
        # "worker"; the one exception is every marker posted before this
        # change, which pr-ready.sh's own query still treats as a worker
        # round for the same reason.
        # excluded=N (issue #789) only when files were left out: the merge
        # gates read the marker, not the body, and refuse unattended merge.
        # model=<id> (issue #1011) goes LAST, after excluded=, so every parser
        # that stops at head=/excluded= still reads the marker; swarm-merge.sh
        # --auto-high needs it to tell two reviews by different models apart.
        # `default` = no --model/SELF_REVIEW_MODEL, i.e. the CLI's own default.
        MODEL_TAG="$(printf '%s' "${MODEL:-default}" | tr -c 'A-Za-z0-9._:/-' '_')"
        COMMENT="$(printf '<!-- SWARM_SELF_REVIEW: %s actor=%s head=%s%s model=%s -->\n## Fresh-context self-review\n\n%s\n%s\n\n<sub>Adversarial review by a fresh %s session against prompts/skill-self-review.md — no shared context with the PR author. Machinery: scripts/self-review-pr.sh (docs/ringer-adoptions.md #2).</sub>\n' \
            "$VERDICT" "$ACTOR" "${HEAD_SHA:-unknown}" "$([ "$EXCLUDED_COUNT" -gt 0 ] && printf ' excluded=%s' "$EXCLUDED_COUNT")" "$MODEL_TAG" "$REVIEW" "${EXCLUDED_NOTE:+$'\n'$EXCLUDED_NOTE}" "$REVIEW_CMD")"
        gh pr comment "$PR" --body "$COMMENT" \
            || { echo "ERROR: gh pr comment failed" >&2; exit 1; }
        echo "post: verdict comment added to PR #$PR"
    fi
fi

exit "$EXIT"
