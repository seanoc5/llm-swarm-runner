#!/usr/bin/env bash
#
# migration-collision-check.sh — detect duplicate Flyway version numbers,
# out-of-order Flyway merges, and Alembic multi-head DAGs in the union of a
# PR head and its base branch.
#
# Parallel workers each compute "next free migration number/revision" against
# their own stale worktree base. A worker's own tests always pass — the
# collision only exists in the *union* of branches, so the only place it can
# be reliably caught is at merge time. This script is that gate; it does not
# fix the root cause (see #162, deferred) — detection-first per #294.
#
# Usage:
#   migration-collision-check.sh <PR#> [--post]
#   migration-collision-check.sh --ref <ref>
#   migration-collision-check.sh --against-open-prs [<PR#>]
#
#   --against-open-prs  open-PR-vs-open-PR mode (#633). The checks above only
#            see the default branch plus ONE PR head, so two open PRs that
#            both claim the next migration number each pass on their own and
#            the clash surfaces only after the first merges (fand-etl PRs
#            #1450/#1453 both took Alembic 0118; #1817/#1818 both took 0156).
#            This mode compares the NEW migration versions each open PR adds
#            (Flyway V<ver>, Alembic revision id; files already on the PR's
#            base are not new) against every other open PR's. With a PR# it
#            reports only clashes involving that PR (the worker view, run by
#            pr-ready.sh); without one it reports every pairwise clash (the
#            coordinator's per-wake sweep). Advisory: whichever PR merges
#            first legitimately keeps the number, so callers warn, never
#            block. Exit 0 no clash, 6 clash, 1 error. Not combinable with
#            --ref or --post. Heads are fetched via refs/pull/<N>/head
#            (fork PRs included); a PR whose head can't be fetched is skipped
#            with a note.
#
#   --ref    post-merge watchdog mode (#305): scan a SINGLE tree (e.g.
#            origin/master, HEAD) for the same collisions instead of a PR's
#            base+head union. The merge gate only fires for merges routed
#            through swarm-merge.sh — manual `gh pr merge`/UI merges bypass
#            it, and every real-world collision burst so far arrived that
#            way. Run this against the default branch on each coordinator
#            wake to catch those within minutes. Needs only git (no gh);
#            refs under origin/ are freshened with a best-effort fetch.
#            Not combinable with a PR# or --post. NOTE: this mode scans a
#            single tree, so it cannot see a base-vs-head split and never
#            detects the out-of-order verdict (#556) — that needs the PR
#            union and so is PR-mode only; --ref keeps catching duplicate
#            versions and Alembic multi-heads only, unchanged.
#   --post   also post the verdict as a PR comment with a
#            <!-- SWARM_MIGRATION_GATE: <clean|collision|out-of-order> -->
#            marker. Idempotent: skips posting when the latest marker
#            comment already carries the same verdict (same pattern as
#            scripts/stale-pr-nudges.sh's re-nudge suppression) — a
#            collision → collision re-run stays silent, but a
#            collision → clean transition (the fix landed) posts again.
#
# Detection:
#   Flyway   Union of migration-glob files (default
#            **/db/migration/**/V*__*.sql, override via MIGRATION_GLOB in
#            <project>/.swarm/.env) from the base tip and the PR head.
#            Files with the same version prefix (V106, V106.1 is a distinct
#            prefix from V106) but different filenames → collision. Catches
#            PR-vs-base dupes and PR-internal dupes (the union already
#            contains everything the PR head tree carries).
#   Out-of-order (Flyway, PR mode only, #556): a PR-side (head-only) file
#            whose full version (dotted sub-versions compared in full, e.g.
#            V5.1 vs V5.2 — not just the leading integer) is lower than the
#            max full version already on the base tip — a reserved-order
#            merge that landed out of sequence. No duplicate number, so it's
#            invisible to the collision check above: e.g. V254 merges first, then V250 and
#            V253 merge afterwards. Every DB that already ran V254 now fails
#            Flyway validation on next start (`FlywayValidateException:
#            Detected resolved migration not applied to database`) and needs
#            a one-time `spring.flyway.out-of-order=true` recovery start.
#            Skipped when the version is already part of a same-version
#            collision above (that's reported as a collision, unchanged).
#            Opt-out (#1069): a project that runs Flyway with
#            `outOfOrder=true` (e.g. timestamp versions V<yyyyMMddHHmm>,
#            where PRs legitimately merge in any order and only an exact
#            duplicate version is a real conflict) gets the verdict
#            downgraded to a one-line note and exit 0, with no renumber
#            recipe. MIGRATION_ALLOW_OUT_OF_ORDER (alias
#            MIGRATION_OUT_OF_ORDER_OK), from the shell or
#            <project>/.swarm/.env:
#              unset/auto  auto-detect from the BASE branch tree: any of
#                          src/main/resources/application*.{yml,yaml,properties},
#                          build.gradle(.kts), pom.xml, flyway.conf/.toml
#                          with an uncommented `out-of-order: true`,
#                          `spring.flyway.out-of-order=true`,
#                          `outOfOrder = true` or `<outOfOrder>true`
#              1           always allow
#              0           never allow (exit 3 even if the config says so)
#            Duplicate versions (exit 2) are never affected by this.
#   Timestamp versions (#1053): a project that versions migrations by
#            timestamp (V20261123094501__x.sql, so two PRs never fight over
#            "the next number") sets MIGRATION_ORDER=timestamp in
#            <project>/.swarm/.env. Duplicate detection is unchanged (an
#            identical timestamp is a real collision), but the out-of-order
#            verdict is never raised. Remediation hands out a fresh UTC
#            timestamp instead of max+1, also when the flag is unset and the
#            base tip's max version has 12+ digits.
#   Alembic  Revision files under a `versions/` directory in that same
#            union. Static parse of `revision = ...` / `down_revision = ...`
#            assignments — no project venv or DB required. The same
#            revision id claimed by more than one file → collision (#350).
#            A revision id never referenced as another file's down_revision
#            is a head; more than one head → collision. Alembic's own DAG
#            already orders revisions by down_revision chaining, so
#            out-of-order merges are out of scope for Alembic (#556).
#
# Remediation (Flyway, PR mode): a collision or out-of-order verdict carries
#            the exact fix — which file loses (the PR-side one; base-side
#            files are already applied downstream and never move), the next
#            free version (max across base ∪ head ∪ every other open PR's
#            changed files, so a merge burst doesn't hand out the next PR's
#            number), and the git mv / commit / push lines to paste on the
#            PR branch. A PR-internal duplicate (no base-side claimant) is
#            named as such with no mv line — which one loses is the worker's
#            call. Deliberately NOT auto-applied: ~1 collision/week across
#            swarms vs. a branch-mutating code path with its own refuse-list
#            (#162).
#
# Exit codes:
#   0  clean — no collision or out-of-order migration detected (or an
#      out-of-order verdict downgraded to a warning because the project
#      runs Flyway outOfOrder, auto-detected or MIGRATION_ALLOW_OUT_OF_ORDER=1;
#      the verdict then reads clean, plus one "Allowed: ..." line)
#   2  collision — duplicate Flyway version(s) and/or Alembic multi-head
#   3  out-of-order — a PR-side Flyway file numbered below the base tip's
#      max version (#556); PR mode only, see --ref note above; never
#      returned for a project that runs Flyway outOfOrder (see Opt-out)
#   4  skipped — no migration files found in the union (nothing to check)
#   6  open-PR clash — --against-open-prs only (#633): another open PR adds
#      the same migration version; advisory, never a merge refusal
#   1  error (gh/git failure, bad args)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

PR=""
POST=0
REF=""
OPEN_PRS=0
while [ $# -gt 0 ]; do
    case "$1" in
        --post) POST=1 ;;
        --against-open-prs) OPEN_PRS=1 ;;
        --ref)
            shift
            [ $# -gt 0 ] || { echo "ERROR: --ref needs a ref argument" >&2; exit 1; }
            REF="$1" ;;
        -h|--help) awk 'NR>1 && /^#/ {print; next} NR>1 {exit}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "ERROR: unknown flag '$1'" >&2; exit 1 ;;
        *)  [ -z "$PR" ] || { echo "ERROR: multiple PR numbers" >&2; exit 1; }
            PR="$1" ;;
    esac
    shift
done
if [ "$OPEN_PRS" = 1 ]; then
    [ -z "$REF" ] || { echo "ERROR: --against-open-prs and --ref are mutually exclusive" >&2; exit 1; }
    [ "$POST" = 0 ] || { echo "ERROR: --post is not valid with --against-open-prs" >&2; exit 1; }
    command -v gh >/dev/null 2>&1 || { echo "ERROR: gh required" >&2; exit 1; }
    command -v jq >/dev/null 2>&1 || { echo "ERROR: jq required" >&2; exit 1; }
elif [ -n "$REF" ]; then
    [ -z "$PR" ] || { echo "ERROR: --ref and a PR# are mutually exclusive" >&2; exit 1; }
    [ "$POST" = 0 ] || { echo "ERROR: --post needs a PR#; not valid with --ref" >&2; exit 1; }
else
    [ -n "$PR" ] || { echo "Usage: $0 <PR#> [--post]  |  $0 --ref <ref>  |  $0 --against-open-prs [<PR#>]" >&2; exit 1; }
    command -v gh >/dev/null 2>&1 || { echo "ERROR: gh required" >&2; exit 1; }
fi
command -v git >/dev/null 2>&1 || { echo "ERROR: git required" >&2; exit 1; }

PROJECT_DIR="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/_load-env.sh" "$PROJECT_DIR"
MIGRATION_GLOB="${MIGRATION_GLOB:-**/db/migration/**/V*__*.sql}"
MIGRATION_ALLOW_OUT_OF_ORDER="${MIGRATION_ALLOW_OUT_OF_ORDER:-${MIGRATION_OUT_OF_ORDER_OK:-auto}}"
MIGRATION_ORDER="${MIGRATION_ORDER:-sequential}"   # sequential | timestamp (#1053)

shopt -s extglob

matches_glob() {
    # $1 = path, $2 = glob pattern. bash [[ ]] matching gives a bare '*' no
    # special slash-boundary treatment (it already crosses '/'), but a
    # literal "**/ " segment needs to also match ZERO directories (e.g.
    # "**/db/migration/**/V*.sql" must match "db/migration/V1__x.sql" with
    # no subdirectory either side) — plain [[ ]] can't express that, so
    # translate each "**/ " into an extglob "optionally-present" group.
    local pattern="${2//\*\*\//?(*/)}"
    # glob matching is the intent, not literal == — disable SC2053.
    # shellcheck disable=SC2053
    [[ "$1" == $pattern ]]
}

ver_key() {
    # Comparable sort key for a dotted Flyway version string ("5", "5.2",
    # "107.1"): each segment zero-padded to a fixed width and padded out to
    # a fixed number of segments, so plain string comparison between two
    # keys matches Flyway's component-wise numeric ordering (V5 < V5.1 <
    # V5.2 < V6). Needed because out-of-order (#556) must compare the FULL
    # version, not just the leading integer — V5.1 landing after the base
    # already has V5.2 is out-of-order too, even though both share integer
    # prefix 5 (a self-review finding on this PR).
    local v="$1" seg out="" n=0 part
    local -a parts
    IFS='.' read -ra parts <<< "$v"
    for part in "${parts[@]}"; do
        printf -v seg '%018d' "$((10#$part))"
        out+="$seg."
        n=$((n + 1))
    done
    while [ "$n" -lt 8 ]; do
        out+='000000000000000000.'
        n=$((n + 1))
    done
    printf '%s' "$out"
}

# --- open-PR vs open-PR mode (#633) -------------------------------------------
#
# Everything below this block checks base ∪ ONE head. This mode instead asks
# "does any other OPEN PR add the same migration version?" — the clash that
# only appears after the first of two sibling PRs merges. Self-contained and
# exits before the base/head machinery. Advisory: exit 6 means "warn", the
# first PR to merge legitimately keeps the number.
if [ "$OPEN_PRS" = 1 ]; then
    OPEN_JSON="$(gh pr list --state open --limit 100 --json number,baseRefName,headRefName,files)" \
        || { echo "ERROR: gh pr list failed" >&2; exit 1; }
    if [ -n "$PR" ] && ! jq -e --argjson n "$PR" 'any(.[]; .number == $n)' <<< "$OPEN_JSON" >/dev/null 2>&1; then
        echo "ERROR: PR #$PR is not in the open-PR list" >&2; exit 1
    fi

    OPR_REFS=()
    opr_cleanup() { local r; for r in "${OPR_REFS[@]}"; do git update-ref -d "$r" >/dev/null 2>&1 || true; done; }
    trap opr_cleanup EXIT
    declare -A OPR_BASE_LOCAL=()   # base branch name -> fetched local ref ("" = fetch failed)
    declare -A KEY_CLAIMS=()       # "Flyway V118" -> newline list of "N<TAB>path"
    declare -A KEY_LABEL=()        # claim key -> first-seen display label ("Flyway V2")
    OPR_SKIPPED=()

    opr_base_ref() {
        local b="$1"
        if [ -z "${OPR_BASE_LOCAL[$b]+x}" ]; then
            local ref="refs/migration-collision-check/obase-$$-${#OPR_BASE_LOCAL[@]}"
            if git fetch -q origin "$b:$ref" 2>/dev/null; then
                OPR_REFS+=("$ref"); OPR_BASE_LOCAL["$b"]="$ref"
            else
                OPR_BASE_LOCAL["$b"]=""
            fi
        fi
        printf '%s' "${OPR_BASE_LOCAL[$b]}"
    }

    # Changed paths for open PR $1. `gh pr list --json files` truncates at ~100
    # files, so a PR at that cap is re-read via `gh pr diff --name-only`; if
    # that fails too, warn (the check is advisory) and use the truncated list.
    opr_pr_files() {
        local n="$1" cnt out cap="${MIGRATION_PR_FILES_CAP:-100}"
        cnt="$(jq -r --argjson n "$n" '.[] | select(.number == $n) | (.files | length)' <<< "$OPEN_JSON")"
        if [[ "$cnt" =~ ^[0-9]+$ ]] && [ "$cnt" -ge "$cap" ]; then
            if out="$(gh pr diff "$n" --name-only 2>/dev/null)" && [ -n "$out" ]; then
                printf '%s\n' "$out"; return 0
            fi
            echo "WARN: PR #$n lists >=$cap files and the full list could not be read; migrations past the first $cnt may be missed" >&2
        fi
        jq -r --argjson n "$n" '.[] | select(.number == $n) | .files[].path' <<< "$OPEN_JSON"
    }

    while IFS=$'\t' read -r n base head; do
        [ -n "$n" ] || continue
        # Candidate files: changed paths that look like a migration at all.
        cands="$(opr_pr_files "$n" \
            | while IFS= read -r f; do
                  if matches_glob "$f" "$MIGRATION_GLOB" || [[ "$f" =~ (^|/)versions/[^/]+\.py$ ]]; then echo "$f"; fi
              done)"
        [ -n "$cands" ] || continue
        base_local="$(opr_base_ref "$base")"
        head_local="refs/migration-collision-check/ohead-$$-$n"
        # pull/<N>/head covers fork PRs and can't be confused with a same-named
        # origin branch; the branch name is only a fallback for hosts without it.
        if [ -z "$base_local" ] || ! { git fetch -q origin "refs/pull/$n/head:$head_local" 2>/dev/null \
                                      || git fetch -q origin "$head:$head_local" 2>/dev/null; }; then
            OPR_SKIPPED+=("#$n")      # fork PR, deleted branch, or fetch failure
            continue
        fi
        OPR_REFS+=("$head_local")
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            git cat-file -e "$head_local:$f" 2>/dev/null || continue      # deleted by the PR
            git cat-file -e "$base_local:$f" 2>/dev/null && continue      # already on base: not new
            b="$(basename "$f")"
            key=""; label=""
            if matches_glob "$f" "$MIGRATION_GLOB" && [[ "$b" =~ ^V([0-9]+(\.[0-9]+)*)__ ]]; then
                # Key on ver_key so V2 / V2.0 / V02 collide (as the main check treats them);
                # the label shows the first spelling seen.
                key="Flyway $(ver_key "${BASH_REMATCH[1]}")"; label="Flyway V${BASH_REMATCH[1]}"
            elif [[ "$f" =~ (^|/)versions/[^/]+\.py$ ]]; then
                rev_line="$(git show "$head_local:$f" 2>/dev/null | grep -E '^[[:space:]]*revision[[:space:]]*(:[^=]*)?=' | sed -n 1p || true)"
                rev="$(printf '%s\n' "$rev_line" | grep -oE "['\"][A-Za-z0-9_]+['\"]" | sed -n 1p | tr -d "'\"" || true)"
                [ -n "$rev" ] && { key="Alembic revision $rev"; label="$key"; }
            fi
            [ -n "$key" ] || continue
            KEY_LABEL["$key"]="${KEY_LABEL[$key]:-$label}"
            KEY_CLAIMS["$key"]="${KEY_CLAIMS[$key]:-}$n"$'\t'"$f"$'\n'
        done <<< "$cands"
    done < <(jq -r '.[] | [.number, .baseRefName, .headRefName] | @tsv' <<< "$OPEN_JSON")

    OPR_BODY=()
    while IFS= read -r key; do
        [ -n "$key" ] || continue
        claims="${KEY_CLAIMS[$key]}"
        prs="$(printf '%s' "$claims" | cut -f1 | sort -un)"
        [ "$(printf '%s\n' "$prs" | grep -c .)" -gt 1 ] || continue       # one PR only (internal dupes belong to the main check)
        if [ -n "$PR" ] && ! grep -qxF "$PR" <<< "$prs"; then continue; fi
        line="- ${KEY_LABEL[$key]} is added by:"
        while IFS=$'\t' read -r cn cf; do
            [ -n "$cn" ] && line+=" PR #$cn ($cf);"
        done <<< "$claims"
        OPR_BODY+=("${line%;}")
    done < <(printf '%s\n' "${!KEY_CLAIMS[@]}" | sort)

    SCOPE_OPR="${PR:+PR #$PR vs }every other open PR"
    [ -n "$PR" ] || SCOPE_OPR="all open PRs, pairwise"
    if [ "${#OPR_BODY[@]}" -gt 0 ]; then
        echo "${PR:+PR #$PR }migration-collision-check --against-open-prs verdict: open-pr-clash ($SCOPE_OPR)"
        echo "---"
        printf '%s\n' "${OPR_BODY[@]}"
        echo "Whichever of these PRs merges first keeps the number; every other one must renumber (rebase, then pick the next free version) after it lands. Advisory only — this does not block a merge. Pick a different number now to save a round."
        [ "${#OPR_SKIPPED[@]}" -eq 0 ] || echo "Not compared (head could not be fetched): ${OPR_SKIPPED[*]}"
        echo "---"
        exit 6
    fi
    echo "${PR:+PR #$PR }migration-collision-check --against-open-prs verdict: clean ($SCOPE_OPR)"
    echo "---"
    if [ "${#OPR_SKIPPED[@]}" -gt 0 ]; then
        echo "No clash found among the PRs that could be compared."
    else
        echo "No other open PR adds the same Flyway version or Alembic revision id."
    fi
    [ "${#OPR_SKIPPED[@]}" -eq 0 ] || echo "Not compared (head could not be fetched): ${OPR_SKIPPED[*]}"
    echo "---"
    exit 0
fi

# --- resolve refs to scan ----------------------------------------------------
#
# SCAN_REFS holds the tree(s) whose UNION is checked. PR mode: base + head
# (later entries win when the same path must be read, so head stays
# preferred for Alembic content). --ref mode: just the one tree.

SCAN_REFS=()
if [ -n "$REF" ]; then
    # Freshen origin/* refs so "watchdog against origin/master" sees the
    # remote's current tip, not a stale local mirror; best-effort only.
    case "$REF" in
        origin/*) git fetch -q origin "${REF#origin/}" 2>/dev/null || true ;;
    esac
    git rev-parse --verify --quiet "$REF^{tree}" >/dev/null \
        || { echo "ERROR: ref '$REF' does not resolve to a tree" >&2; exit 1; }
    SCAN_REFS=("$REF")
    SCOPE_DESC="ref $REF"
else
    PR_JSON="$(gh pr view "$PR" --json baseRefName,headRefName)" \
        || { echo "ERROR: gh pr view $PR failed" >&2; exit 1; }
    BASE_REF="$(printf '%s' "$PR_JSON" | jq -r .baseRefName)"
    HEAD_REF="$(printf '%s' "$PR_JSON" | jq -r .headRefName)"
    [ -n "$BASE_REF" ] && [ "$BASE_REF" != "null" ] || { echo "ERROR: could not resolve base ref for PR #$PR" >&2; exit 1; }
    [ -n "$HEAD_REF" ] && [ "$HEAD_REF" != "null" ] || { echo "ERROR: could not resolve head ref for PR #$PR" >&2; exit 1; }

    BASE_LOCAL="refs/migration-collision-check/base-$$"
    HEAD_LOCAL="refs/migration-collision-check/head-$$"
    cleanup() {
        git update-ref -d "$BASE_LOCAL" >/dev/null 2>&1 || true
        git update-ref -d "$HEAD_LOCAL" >/dev/null 2>&1 || true
    }
    trap cleanup EXIT

    git fetch -q origin "$BASE_REF:$BASE_LOCAL" "$HEAD_REF:$HEAD_LOCAL" \
        || { echo "ERROR: git fetch of $BASE_REF/$HEAD_REF failed" >&2; exit 1; }
    SCAN_REFS=("$BASE_LOCAL" "$HEAD_LOCAL")
    SCOPE_DESC="the union of $BASE_REF/$HEAD_REF"
fi

# --- helpers -----------------------------------------------------------------

list_tree_files() {
    # $1 = ref; lists every path in that tree (one per line).
    git ls-tree -r --name-only "$1" 2>/dev/null || true
}

list_scan_files() {
    # Union of every SCAN_REFS tree's paths, de-duplicated.
    local r
    for r in "${SCAN_REFS[@]}"; do list_tree_files "$r"; done | sort -u
}

show_scan_file() {
    # $1 = path. Print the file's content from the LAST SCAN_REFS tree that
    # has it (PR mode: head preferred over base; --ref mode: the one tree).
    local f="$1" i
    for (( i=${#SCAN_REFS[@]}-1; i>=0; i-- )); do
        if git cat-file -e "${SCAN_REFS[$i]}:$f" 2>/dev/null; then
            git show "${SCAN_REFS[$i]}:$f" 2>/dev/null || true
            return
        fi
    done
}

ver_lt() {
    # $1 < $2, comparing dotted versions via ver_key.
    [[ "$(ver_key "$1")" < "$(ver_key "$2")" ]]
}

# --- Flyway: duplicate version prefixes -------------------------------------

FLYWAY_FILES="$(list_scan_files | while IFS= read -r f; do
        if matches_glob "$f" "$MIGRATION_GLOB"; then
            echo "$f"
        fi
    done )"

declare -A VERSION_FILES=()
if [ -n "$FLYWAY_FILES" ]; then
    while IFS= read -r f; do
        base="$(basename "$f")"
        if [[ "$base" =~ ^V([0-9]+(\.[0-9]+)*)__ ]]; then
            ver="${BASH_REMATCH[1]}"
            VERSION_FILES["$ver"]="${VERSION_FILES[$ver]:-}$f"$'\n'
        fi
    done <<< "$FLYWAY_FILES"
fi

FLYWAY_COLLISIONS=()
declare -A COLLIDED_VERSIONS=()   # full "ver" string (dots included) -> 1
for ver in "${!VERSION_FILES[@]}"; do
    files="${VERSION_FILES[$ver]}"
    count="$(printf '%s' "$files" | grep -c .)"
    if [ "$count" -gt 1 ]; then
        names="$(printf '%s' "$files" | tr '\n' ' ' | sed 's/ $//')"
        FLYWAY_COLLISIONS+=("V$ver claimed by: $names")
        COLLIDED_VERSIONS["$ver"]=1
    fi
done

# --- Flyway: base/head split + shared next-free calculation (PR mode) ------
#
# Both the collision recipe and the out-of-order check below need the
# base-only file list (to tell a base-side claimant from a PR-side one, and
# to know the base tip's own max version) and the next-free-version
# calculation (max integer version across base ∪ head ∪ every OTHER open
# PR's changed files, so a merge burst doesn't hand out the next PR's
# number). Computed once, lazily, only when there's something to report —
# --ref mode has no base/head split and skips this entirely.
BASE_FLYWAY=""
BASE_TIP_MAX_VER=""     # full dotted version (e.g. "5.2"), not just the integer prefix
in_base() {
    # A piped "printf | grep -q" races under `set -o pipefail`: grep -q
    # exits on its first match while printf may still be writing the rest
    # of a several-hundred-line BASE_FLYWAY, so printf can get SIGPIPE
    # (141) and, since pipefail reports the rightmost NON-ZERO exit status
    # across the whole pipeline (not simply the last command's), that 141
    # outranks grep's own exit 0 — a real match then reads back as "not in
    # base" at random (#648). A here-string has no second process and no
    # pipe to race.
    grep -qxF -- "$1" <<< "$BASE_FLYWAY"
}
NEXT_FREE_COMPUTED=0
NEXT_FREE_WARN=()   # degraded-input notes; shown next to "next free version" in the verdict (#752)
OTHER_PR_COUNT=0
next_ver=0
compute_next_free() {
    [ "$NEXT_FREE_COMPUTED" = 1 ] && return 0
    NEXT_FREE_COMPUTED=1
    # Migration files on every other open PR's head — same glob, same
    # version-prefix parse. gh failures (offline, stubbed, rate-limited)
    # degrade to "no other PRs considered", noted in the output.
    local OTHER_PR_FILES
    OTHER_PR_FILES="$(gh pr list --state open --limit 100 --json number,files \
        --jq ".[] | select(.number != $PR) | .files[].path" 2>/dev/null || true )"
    OTHER_PR_COUNT="$(gh pr list --state open --limit 100 --json number \
        --jq "[.[] | select(.number != $PR)] | length" 2>/dev/null || echo 0)"
    [[ "$OTHER_PR_COUNT" =~ ^[0-9]+$ ]] || OTHER_PR_COUNT=0
    # `--json files` truncates at ~100 files per PR (same cap opr_pr_files
    # handles); re-read any PR at the cap via `gh pr diff --name-only` so a
    # migration past the cut can't hide the true highest version (#736).
    local cap="${MIGRATION_PR_FILES_CAP:-100}" capped m extra
    capped="$(gh pr list --state open --limit 100 --json number,files \
        --jq ".[] | select(.number != $PR and (.files | length) >= $cap) | .number" 2>/dev/null || true)"
    for m in $capped; do
        [[ "$m" =~ ^[0-9]+$ ]] || continue
        if extra="$(gh pr diff "$m" --name-only 2>/dev/null)" && [ -n "$extra" ]; then
            OTHER_PR_FILES="$(printf '%s\n%s' "$OTHER_PR_FILES" "$extra")"
        else
            NEXT_FREE_WARN+=("WARNING: PR #$m lists >=$cap files and the full list could not be read; the next free version may be too low")
            echo "WARN: PR #$m lists >=$cap files and the full list could not be read; next free version may be too low" >&2
        fi
    done

    local max_ver=0 f b n
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        matches_glob "$f" "$MIGRATION_GLOB" || continue
        b="$(basename "$f")"
        if [[ "$b" =~ ^V([0-9]+) ]]; then
            n="${BASH_REMATCH[1]}"; n=$((10#$n))
            [ "$n" -gt "$max_ver" ] && max_ver="$n"
        fi
    done < <(printf '%s\n%s\n' "$FLYWAY_FILES" "$OTHER_PR_FILES")
    next_ver=$((max_ver + 1))
    if stamp_versions; then
        # Timestamp projects: hand out a fresh UTC stamp, never max+1 (which
        # would be a sequential number below every existing timestamp).
        # Same width as the project's own stamps: 14 digits (seconds) only if
        # the highest existing version already has 14+, else 12 (yyyyMMddHHmm,
        # corpusminder-spring). A wider stamp would outrank every later one.
        local now_ts fmt='%Y%m%d%H%M'
        [ "${#max_ver}" -ge 14 ] && fmt='%Y%m%d%H%M%S'
        now_ts="$(date -u +"$fmt")"
        if [ "$now_ts" -gt "$next_ver" ]; then next_ver="$now_ts"; fi
    fi
}

if [ -z "$REF" ] && [ -n "$FLYWAY_FILES" ]; then
    BASE_FLYWAY="$(list_tree_files "$BASE_LOCAL" | while IFS= read -r f; do
            matches_glob "$f" "$MIGRATION_GLOB" && echo "$f"
        done; true )"
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        b="$(basename "$f")"
        if [[ "$b" =~ ^V([0-9]+(\.[0-9]+)*)__ ]]; then
            bver="${BASH_REMATCH[1]}"
            if [ -z "$BASE_TIP_MAX_VER" ] || ver_lt "$BASE_TIP_MAX_VER" "$bver"; then
                BASE_TIP_MAX_VER="$bver"
            fi
        fi
    done <<< "$BASE_FLYWAY"
fi

# timestamp_mode (#1053): the project versions migrations by timestamp, so
# "below the base tip's max" carries no meaning. Explicit only
# (MIGRATION_ORDER=timestamp); #1069's outOfOrder auto-detect covers the
# rest and keeps its "Allowed:" note.
timestamp_mode() { [ "$MIGRATION_ORDER" = "timestamp" ]; }
# stamp_versions: remediation hands out a UTC stamp, not max+1, when the flag
# is set or the base tip's max version already has 12+ digits.
stamp_versions() {
    timestamp_mode || [[ "${BASE_TIP_MAX_VER%%.*}" =~ ^[0-9]{12,}$ ]]
}

# --- Flyway: concrete remediation recipe for a collision (PR mode only) ----
#
# The gate used to say "rename the losing file(s) to the next free version"
# and leave the operator to work out which file loses and what "next free"
# is. Both are mechanical, so compute them:
#   loser     = the claimant that exists ONLY in the PR head. Base-side files
#               are already applied to every DB tracking the base branch;
#               renaming one of those forces a `flyway repair` everywhere.
#   next free = see compute_next_free above.
# Multiple losers get consecutive numbers. A collision with no base-side
# claimant is PR-internal (the worker shipped two files at one version) —
# that's a worker bug, so the recipe just says so. --ref mode has no
# base/head split and keeps the generic line.
FLYWAY_RECIPE=()
if [ -z "$REF" ] && [ "${#FLYWAY_COLLISIONS[@]}" -gt 0 ]; then
    compute_next_free

    FLYWAY_RECIPE+=("Remediation — rename the PR-side file(s) on branch $HEAD_REF; base-side ($BASE_REF) files are already applied downstream, never move those.")
    FLYWAY_RECIPE+=("  next free version: V$next_ver (max across $BASE_REF, $HEAD_REF, and $OTHER_PR_COUNT other open PR(s))")
    for c in "${NEXT_FREE_WARN[@]}"; do FLYWAY_RECIPE+=("  $c"); done
    for c in "${FLYWAY_COLLISIONS[@]}"; do
        ver="${c%% claimed by:*}"                    # "V187"
        claimants="${c#* claimed by: }"              # space-joined paths
        base_side=(); head_side=()
        for f in $claimants; do
            if in_base "$f"; then base_side+=("$f"); else head_side+=("$f"); fi
        done
        if [ "${#base_side[@]}" -eq 0 ]; then
            FLYWAY_RECIPE+=("  $ver: every claimant is PR-side (PR-internal duplicate — the branch shipped two files at one version); renumber one of them to V$next_ver")
            next_ver=$((next_ver + 1))
            continue
        fi
        FLYWAY_RECIPE+=("  $ver: $BASE_REF owns $(basename "${base_side[0]}")")
        for f in "${head_side[@]}"; do
            # V<old>__rest → V<next>__rest; non-greedy on the FIRST "__" so a
            # description containing "__" survives intact.
            fb="$(basename "$f")"
            if [[ "$fb" =~ ^V[0-9.]+__(.*)$ ]]; then rest="${BASH_REMATCH[1]}"; else rest="$fb"; fi
            newf="$(dirname "$f")/V${next_ver}__${rest}"
            case "$f" in
                *.sql) ;;
                *) FLYWAY_RECIPE+=("    (Java/Kotlin-based migration — the class name must be renamed to match as well)") ;;
            esac
            FLYWAY_RECIPE+=("    git mv $f $newf")
            FLYWAY_RECIPE+=("    git commit -m \"fix(migration): renumber $ver → V$next_ver, $ver taken on $BASE_REF\"")
            FLYWAY_RECIPE+=("    git push origin $HEAD_REF")
            next_ver=$((next_ver + 1))
        done
    done
    FLYWAY_RECIPE+=("  then re-run: scripts/migration-collision-check.sh $PR")
fi

# --- Flyway: out-of-order merge detection (PR mode only, #556) --------------
#
# A PR-side (head-only) file numbered below the base tip's own max version —
# no duplicate number, so the collision check above never sees it, but a DB
# that already ran the higher base-side migration fails Flyway validation
# the next time it starts. A version already flagged as a same-version
# collision above is skipped here (reported as a collision instead, so it
# isn't double-counted).
OUT_OF_ORDER=()
OOO_RECIPE=()
if [ -z "$REF" ] && [ -n "$BASE_TIP_MAX_VER" ] && ! timestamp_mode; then
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        matches_glob "$f" "$MIGRATION_GLOB" || continue
        in_base "$f" && continue                       # base-side: never the offender
        b="$(basename "$f")"
        [[ "$b" =~ ^V([0-9]+(\.[0-9]+)*)__ ]] || continue
        fullver="${BASH_REMATCH[1]}"
        [ -z "${COLLIDED_VERSIONS[$fullver]:-}" ] || continue   # reported as a collision instead
        ver_lt "$fullver" "$BASE_TIP_MAX_VER" || continue       # full dotted compare — not just the integer prefix
        OUT_OF_ORDER+=("$f (V$fullver)")
    done <<< "$FLYWAY_FILES"
fi

flyway_out_of_order_source() {
    # $1 = ref. Print the first config file in that tree that turns on
    # Flyway outOfOrder (see the header's Opt-out list); print nothing and
    # return 1 when none does. Comment-only lines (# or //) don't count.
    local ref="$1" f content
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        # Capture first: `git show | grep -q` would SIGPIPE git show under
        # pipefail when grep exits early, turning a match into a miss.
        content="$(git show "$ref:$f" 2>/dev/null || true)"
        if printf '%s\n' "$content" \
            | grep -iE "^[^#/]*(out-of-order|outOfOrder|out_of_order)[\"']?[[:space:]]*[:=][[:space:]]*[\"']?true|<outOfOrder>[[:space:]]*true" >/dev/null; then
            echo "$f"
            return 0
        fi
    done < <(list_tree_files "$ref" | grep -E '(^|/)(src/main/resources/application[^/]*\.(ya?ml|properties)|build\.gradle(\.kts)?|pom\.xml|flyway\.(conf|toml))$' || true)
    return 1
}

OOO_ALLOWED_NOTE=""
if [ "${#OUT_OF_ORDER[@]}" -gt 0 ]; then
    case "$MIGRATION_ALLOW_OUT_OF_ORDER" in
        1) OOO_ALLOWED_NOTE="Allowed: MIGRATION_ALLOW_OUT_OF_ORDER=1 (project runs Flyway outOfOrder) — downgraded to a warning, exit 0." ;;
        0) ;;
        *)
            if ooo_src="$(flyway_out_of_order_source "$BASE_LOCAL")"; then
                OOO_ALLOWED_NOTE="Allowed: the project runs Flyway outOfOrder ($ooo_src on $BASE_REF), so a lower version merging later is fine — downgraded to a warning, exit 0."
            fi ;;
    esac
fi

if [ "${#OUT_OF_ORDER[@]}" -gt 0 ] && [ -z "$OOO_ALLOWED_NOTE" ]; then
    compute_next_free
    OOO_RECIPE+=("Remediation — renumber the PR-side file(s) on branch $HEAD_REF to the next free version; base-side ($BASE_REF, max V$BASE_TIP_MAX_VER) files are already applied downstream and never move.")
    OOO_RECIPE+=("  next free version: V$next_ver (max across $BASE_REF, $HEAD_REF, and $OTHER_PR_COUNT other open PR(s))")
    for c in "${NEXT_FREE_WARN[@]}"; do OOO_RECIPE+=("  $c"); done
    for o in "${OUT_OF_ORDER[@]}"; do
        f="${o% (V*}"
        fb="$(basename "$f")"
        if [[ "$fb" =~ ^V[0-9.]+__(.*)$ ]]; then rest="${BASH_REMATCH[1]}"; else rest="$fb"; fi
        newf="$(dirname "$f")/V${next_ver}__${rest}"
        case "$f" in
            *.sql) ;;
            *) OOO_RECIPE+=("    (Java/Kotlin-based migration — the class name must be renamed to match as well)") ;;
        esac
        OOO_RECIPE+=("  $o is below base tip max V$BASE_TIP_MAX_VER ($BASE_REF):")
        OOO_RECIPE+=("    git mv $f $newf")
        OOO_RECIPE+=("    git commit -m \"fix(migration): renumber to V$next_ver, below base tip max V$BASE_TIP_MAX_VER on $BASE_REF\"")
        OOO_RECIPE+=("    git push origin $HEAD_REF")
        next_ver=$((next_ver + 1))
    done
    OOO_RECIPE+=("  then re-run: scripts/migration-collision-check.sh $PR")
fi

# --- Alembic: multi-head DAG -------------------------------------------------

ALEMBIC_FILES="$(list_scan_files | grep -E '(^|/)versions/[^/]+\.py$' || true )"

declare -A REVISION_FILES=()  # revision id -> newline-joined list of files claiming it
declare -A REFERENCED=()      # revision id referenced as someone's down_revision

if [ -n "$ALEMBIC_FILES" ]; then
    while IFS= read -r f; do
        content="$(show_scan_file "$f")"
        # `grep | head` under pipefail still propagates grep's exit 1 on no
        # match even though head itself succeeds — pipefail reports the
        # rightmost NON-ZERO stage, not just the last stage's status. A
        # revision-less file (e.g. versions/__init__.py) would otherwise
        # kill the whole script via set -e. Each pipeline feeding an
        # assignment here needs its own `|| true`.
        rev_line="$(printf '%s\n' "$content" | grep -E '^[[:space:]]*revision[[:space:]]*(:[^=]*)?=' | sed -n 1p || true)"
        rev="$(printf '%s\n' "$rev_line" | grep -oE "['\"][A-Za-z0-9_]+['\"]" | sed -n 1p | tr -d "'\"" || true)"
        [ -n "$rev" ] || continue
        # Keep every file claiming this id (not just the last one seen) so a
        # duplicate revision id — e.g. three files with revision="0075" —
        # is counted rather than silently overwritten in the map, same
        # pattern as VERSION_FILES above (#350).
        REVISION_FILES["$rev"]="${REVISION_FILES[$rev]:-}$f"$'\n'
        down_line="$(printf '%s\n' "$content" | grep -E '^[[:space:]]*down_revision[[:space:]]*(:[^=]*)?=' | sed -n 1p || true)"
        while IFS= read -r d; do
            if [ -n "$d" ]; then
                REFERENCED["$d"]=1
            fi
        done < <(printf '%s\n' "$down_line" | grep -oE "['\"][A-Za-z0-9_]+['\"]" | tr -d "'\"")
    done <<< "$ALEMBIC_FILES"
fi

ALEMBIC_DUP_REVISIONS=()
for rev in "${!REVISION_FILES[@]}"; do
    files="${REVISION_FILES[$rev]}"
    count="$(printf '%s' "$files" | grep -c .)"
    if [ "$count" -gt 1 ]; then
        names="$(printf '%s' "$files" | tr '\n' ' ' | sed 's/ $//')"
        ALEMBIC_DUP_REVISIONS+=("$rev claimed by: $names")
    fi
done

ALEMBIC_HEADS=()
for rev in "${!REVISION_FILES[@]}"; do
    if [ -z "${REFERENCED[$rev]:-}" ]; then
        first_file="$(printf '%s' "${REVISION_FILES[$rev]}" | sed -n 1p)"
        ALEMBIC_HEADS+=("$rev ($first_file)")
    fi
done

# --- verdict -----------------------------------------------------------------

if [ -z "$FLYWAY_FILES" ] && [ -z "$ALEMBIC_FILES" ]; then
    echo "migration-collision-check: no migration files found in $SCOPE_DESC — skipped"
    exit 4
fi

COLLISION=0
BODY_LINES=()
if [ "${#FLYWAY_COLLISIONS[@]}" -gt 0 ]; then
    COLLISION=1
    BODY_LINES+=("Duplicate Flyway version(s):")
    for c in "${FLYWAY_COLLISIONS[@]}"; do BODY_LINES+=("- $c"); done
    if [ "${#FLYWAY_RECIPE[@]}" -gt 0 ]; then
        for c in "${FLYWAY_RECIPE[@]}"; do BODY_LINES+=("$c"); done
    else
        BODY_LINES+=("Remediation: rename the losing file(s) to the next free version.")
    fi
fi
if [ "${#ALEMBIC_DUP_REVISIONS[@]}" -gt 0 ]; then
    COLLISION=1
    BODY_LINES+=("Duplicate Alembic revision id(s):")
    for c in "${ALEMBIC_DUP_REVISIONS[@]}"; do BODY_LINES+=("- $c"); done
    BODY_LINES+=("Remediation: renumber the losing file(s) to a unique revision id.")
fi
if [ "${#ALEMBIC_HEADS[@]}" -gt 1 ]; then
    COLLISION=1
    BODY_LINES+=("Alembic multi-head DAG (${#ALEMBIC_HEADS[@]} heads):")
    for h in "${ALEMBIC_HEADS[@]}"; do BODY_LINES+=("- $h"); done
    BODY_LINES+=("Remediation: add an \`alembic merge\` revision joining the heads.")
fi

OUT_OF_ORDER_VERDICT=0
if [ "${#OUT_OF_ORDER[@]}" -gt 0 ] && [ -n "$OOO_ALLOWED_NOTE" ]; then
    # #1069: the project runs Flyway outOfOrder, so a PR-side version below
    # the base max is expected (timestamp versions merging in any order).
    # One line, no renumber recipe; the verdict stays whatever else decides.
    OOO_NAMES="$(printf '%s, ' "${OUT_OF_ORDER[@]}")"
    BODY_LINES+=("${OOO_ALLOWED_NOTE} Below base max V$BASE_TIP_MAX_VER: ${OOO_NAMES%, }")
elif [ "${#OUT_OF_ORDER[@]}" -gt 0 ]; then
    OUT_OF_ORDER_VERDICT=1
    BODY_LINES+=("Out-of-order Flyway merge — PR-side file(s) below the base tip's max version (V$BASE_TIP_MAX_VER on $BASE_REF):")
    for o in "${OUT_OF_ORDER[@]}"; do BODY_LINES+=("- $o"); done
    if [ "${#OOO_RECIPE[@]}" -gt 0 ]; then
        for c in "${OOO_RECIPE[@]}"; do BODY_LINES+=("$c"); done
    else
        BODY_LINES+=("Remediation: renumber the offending file(s) to the next free version.")
    fi
fi

if [ "$COLLISION" = "1" ]; then
    VERDICT="collision"
    EXIT=2
elif [ "$OUT_OF_ORDER_VERDICT" = "1" ]; then
    VERDICT="out-of-order"
    EXIT=3
else
    VERDICT="clean"
    EXIT=0
    if [ -n "$OOO_ALLOWED_NOTE" ]; then
        BODY_LINES+=("No duplicate Flyway versions or Alembic multi-heads in $SCOPE_DESC.")
    else
        BODY_LINES+=("No duplicate Flyway versions, out-of-order merges, or Alembic multi-heads in $SCOPE_DESC.")
    fi
fi

if [ -n "$REF" ]; then
    echo "$SCOPE_DESC migration-collision-check verdict: $VERDICT"
else
    echo "PR #$PR migration-collision-check verdict: $VERDICT"
fi
echo "---"
printf '%s\n' "${BODY_LINES[@]}"
echo "---"

# --- optionally post as a PR comment ----------------------------------------

if [ "$POST" = "1" ]; then
    LAST_VERDICT="$(gh pr view "$PR" --json comments --jq \
        '[.comments[] | select(.body | test("SWARM_MIGRATION_GATE:"))] | last | .body // empty' 2>/dev/null \
        | grep -oE 'SWARM_MIGRATION_GATE: (clean|collision|out-of-order)' | sed 's/^SWARM_MIGRATION_GATE: //' || true)"
    if [ "$LAST_VERDICT" = "$VERDICT" ]; then
        echo "post: skipped — PR #$PR already has a SWARM_MIGRATION_GATE: $VERDICT comment as the latest word"
    else
        COMMENT="$(printf '<!-- SWARM_MIGRATION_GATE: %s -->\n## Migration collision check\n\n%s\n\n<sub>scripts/migration-collision-check.sh — static detection of duplicate Flyway versions, out-of-order Flyway merges, and Alembic multi-heads in the union of base and head branches (#294, #556).</sub>\n' \
            "$VERDICT" "$(printf '%s\n' "${BODY_LINES[@]}")")"
        gh pr comment "$PR" --body "$COMMENT" \
            || { echo "ERROR: gh pr comment failed" >&2; exit 1; }
        echo "post: verdict comment added to PR #$PR"
    fi
fi

exit "$EXIT"
