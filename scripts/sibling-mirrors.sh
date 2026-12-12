#!/usr/bin/env bash
#
# sibling-mirrors.sh — keep clean, read-only, current snapshots of sibling
# repos (issue #1168) so a worker can read other apps' code at /siblings/<repo>
# without mounting a live working checkout.
#
# Why not EXTRA_MOUNTS=/opt/work/<sibling>:ro? That mounts the live checkout:
# whatever branch a session has out, uncommitted edits, and gitignored secrets
# (.env, .env.old). A mirror is a detached `git worktree` of the sibling's
# EXISTING host checkout, at origin's default branch, so it holds tracked
# files only and shares the sibling's object store (no second history).
#
# Usage:
#   sibling-mirrors.sh ensure   refresh stale mirrors, then print them
#   sibling-mirrors.sh list     print existing mirrors, no fetch
#
# Output (both modes), one tab-separated line per usable mirror:
#   <repo> <TAB> <short-sha> <TAB> <host-mirror-path>
# Problems go to stderr as "sibling-mirrors: ..." and never abort: a stale or
# missing mirror must not make workers unlaunchable.
#
# CONFIG  (project .swarm/.env, shell env wins)
#   SIBLING_REPOS         comma list of owner/repo, optionally owner/repo=/host/checkout
#   SWARM_MIRROR_DIR      /opt/work/.swarm-mirrors   mirror worktrees live here
#   SIBLING_REFRESH_SECS  900                         min gap between fetches per repo
#   SIBLING_SEARCH_DIRS   /opt/work                   colon list searched (depth 3)
#                                                     for a checkout whose origin
#                                                     remote is owner/repo
#   SIBLING_GEN_KEEP_SECS 86400                       how long a superseded snapshot
#                                                     directory is kept for running
#                                                     workers, counted from when it
#                                                     was superseded (not created)
#
# LAYOUT  <SWARM_MIRROR_DIR>/<owner>/swarm-mirror-<repo> is a SYMLINK to the
# current snapshot directory swarm-mirror-<repo>.g<epoch>-<pid> (a detached git
# worktree). A refresh builds the next snapshot in a NEW sibling directory, scrubs
# and checks it there, then flips the symlink with an atomic rename. The path
# workers mount never holds a secret file, even briefly. Docker resolves the
# symlink when a container starts, so a running worker keeps its old snapshot
# directory (still valid, still clean) until it is deleted after
# SIBLING_GEN_KEEP_SECS; new workers get the new one.
#
# One mount name per repo: /siblings/<repo> uses the bare repo name, so a second
# SIBLING_REPOS entry with the same repo name (a/foo and b/foo) is refused with a
# stderr message and the first entry wins.
#
# SAFETY
#   - `git fetch` runs against the sibling's own checkout; a fetch never
#     touches its working tree or checked-out branch.
#   - Mirror dirs are named swarm-mirror-<repo>, so `git worktree list` in the
#     sibling says what they are. Swarm reapers only act on wt-issue-N dirs.
#   - Callers mount ONLY the mirror dir. Its .git is a pointer file, so the
#     sibling's .git/config (whose remote URL could embed a token) stays out.
#   - After every checkout (in the staging directory, before it is swapped in), secret-named files (.env, .env.*, .envrc,
#     auth*.json; not *.example/*.sample/*.template/*.dist) are removed from
#     the mirror and the tree is asserted free of them.
#   - A per-repo flock serialises concurrent provisions and the watcher sweep.
set -uo pipefail

MODE="${1:-ensure}"
case "$MODE" in
    ensure|list) ;;
    -h|--help) sed -n '2,55p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "usage: sibling-mirrors.sh ensure|list" >&2; exit 2 ;;
esac

REPOS="${SIBLING_REPOS:-}"
[ -n "$REPOS" ] || exit 0

MIRROR_DIR="${SWARM_MIRROR_DIR:-/opt/work/.swarm-mirrors}"
REFRESH_SECS="${SIBLING_REFRESH_SECS:-900}"
[[ "$REFRESH_SECS" =~ ^[0-9]+$ ]] || REFRESH_SECS=900
SEARCH_DIRS="${SIBLING_SEARCH_DIRS:-/opt/work}"
FETCH_TIMEOUT=120
GEN_KEEP_SECS="${SIBLING_GEN_KEEP_SECS:-86400}"
[[ "$GEN_KEEP_SECS" =~ ^[0-9]+$ ]] || GEN_KEEP_SECS=86400

warn() { echo "sibling-mirrors: $*" >&2; }

# Secret-named files that must never reach a container.
is_secret_name() {
    case "$1" in
        .env.example|.env.sample|.env.template|.env.dist) return 1 ;;
        .env|.env.*|.envrc|auth*.json) return 0 ;;
    esac
    return 1
}

# scrub_secrets <mirror> — delete secret-named files (outside .git), then
# assert none remain. Returns 1 if the assertion fails.
scrub_secrets() {
    local m="$1" f base
    while IFS= read -r -d '' f; do
        base="$(basename "$f")"
        if is_secret_name "$base"; then
            warn "removing tracked secret-named file from mirror: ${f#"$m"/}"
            rm -f -- "$f"
        fi
    done < <(find -H "$m" -path "$m/.git" -prune -o -type f -print0 2>/dev/null)
    secrets_present "$m" && return 1
    return 0
}

# secrets_present <mirror> — check only: warn and return 0 if any secret-named
# file exists outside .git, else return 1. Also the guard on every listing.
secrets_present() {
    local m="$1" f
    while IFS= read -r -d '' f; do
        if is_secret_name "$(basename "$f")"; then
            warn "ASSERTION FAILED: $f present in mirror"
            return 0
        fi
    done < <(find -H "$m" -path "$m/.git" -prune -o -type f -print0 2>/dev/null)
    return 1
}

# find_checkout <owner/repo> — main checkout (a .git DIRECTORY, not a worktree
# pointer file) whose origin remote is that repo.
find_checkout() {
    local slug="$1" d gd url root
    local IFS=':'
    for root in $SEARCH_DIRS; do
        [ -d "$root" ] || continue
        while IFS= read -r gd; do
            d="$(dirname "$gd")"
            url="$(git -C "$d" config --get remote.origin.url 2>/dev/null)" || continue   # raw URL: get-url applies insteadOf
            url="${url%.git}"; url="${url%/}"
            case "$url" in
                *"/$slug"|*":$slug") echo "$d"; return 0 ;;
            esac
        done < <(find "$root" -maxdepth 3 -name .git -type d 2>/dev/null)
    done
    return 1
}

default_ref() {
    local root="$1" ref c
    ref="$(git -C "$root" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)" && [ -n "$ref" ] && { echo "$ref"; return 0; }
    for c in main master; do
        git -C "$root" show-ref --verify --quiet "refs/remotes/origin/$c" && { echo "origin/$c"; return 0; }
    done
    return 1
}

# refresh_one <owner> <repo> <explicit-root-or-empty>
# Returns 0 ok; 1 refresh failed (the last good mirror may still be served, since
# every listing re-scans it); 3 secret check failed (mirror must not be listed).
refresh_one() {
    local owner="$1" repo="$2" explicit="$3"
    local m="$MIRROR_DIR/$owner/swarm-mirror-$repo"
    local state="$MIRROR_DIR/.state" key="${owner}__${repo}"
    local stamp="$state/$key.stamp" rootf="$state/$key.root"
    local now age root ref

    now="$(date +%s)"
    age=$((REFRESH_SECS + 1))
    [ -f "$stamp" ] && [ -f "$m/.git" ] && age=$((now - $(cat "$stamp" 2>/dev/null || echo 0)))
    [ "$age" -le "$REFRESH_SECS" ] && [ "$age" -ge 0 ] && return 0   # fresh: rate-limited

    mkdir -p "$state" "$MIRROR_DIR/$owner" 2>/dev/null || { warn "cannot create $MIRROR_DIR"; return 1; }
    exec {lockfd}>"$state/$key.lock" || return 1
    if ! flock -w 300 "$lockfd"; then
        warn "$owner/$repo: lock timeout"; exec {lockfd}>&-; return 1
    fi
    # Re-check under the lock: a concurrent provision may have just refreshed.
    now="$(date +%s)"
    if [ -f "$stamp" ] && [ -f "$m/.git" ]; then
        age=$((now - $(cat "$stamp" 2>/dev/null || echo 0)))
        if [ "$age" -le "$REFRESH_SECS" ] && [ "$age" -ge 0 ]; then exec {lockfd}>&-; return 0; fi
    fi

    root="$explicit"
    [ -n "$root" ] || { [ -f "$rootf" ] && root="$(cat "$rootf")"; }
    if [ -z "$root" ] || ! [ -d "$root/.git" ]; then
        root="$(find_checkout "$owner/$repo")" || { warn "$owner/$repo: no host checkout found under $SEARCH_DIRS (use owner/repo=/path)"; exec {lockfd}>&-; return 1; }
    fi
    echo "$root" > "$rootf"

    if ! timeout "$FETCH_TIMEOUT" git -C "$root" fetch --quiet origin 2>/dev/null; then
        warn "$owner/$repo: git fetch failed in $root (keeping existing mirror, if any)"
        exec {lockfd}>&-; return 1
    fi
    ref="$(default_ref "$root")" || { warn "$owner/$repo: cannot resolve origin default branch"; exec {lockfd}>&-; return 1; }

    # Build the next snapshot in a fresh directory; the mounted path $m (a symlink
    # to the current snapshot) is not touched until the new one is scrubbed+checked.
    local want cur="" tainted=0 gen
    want="$(git -C "$root" rev-parse --verify --quiet "$ref^{commit}")" || { warn "$owner/$repo: cannot resolve $ref"; exec {lockfd}>&-; return 1; }
    if [ -f "$m/.git" ]; then
        cur="$(git -C "$m" rev-parse HEAD 2>/dev/null)" || cur=""
        secrets_present "$m" && tainted=1
    fi
    if [ -n "$cur" ] && [ "$cur" = "$want" ] && [ "$tainted" = 0 ] && [ -L "$m" ]; then
        echo "$now" > "$stamp"; exec {lockfd}>&-; return 0   # already current and clean
    fi
    gen="$MIRROR_DIR/$owner/swarm-mirror-$repo.g$now-$$"
    if ! git -C "$root" worktree add --detach --force "$gen" "$want" >/dev/null 2>&1; then
        warn "$owner/$repo: git worktree add failed for $gen"
        discard_gen "$root" "$gen"; exec {lockfd}>&-; return 1
    fi
    # Only clean a directory that really is this snapshot's own toplevel.
    if [ "$(git -C "$gen" rev-parse --show-toplevel 2>/dev/null)" = "$(cd "$gen" && pwd -P)" ]; then
        git -C "$gen" clean -fdxq 2>/dev/null || true
    fi
    if ! scrub_secrets "$gen"; then
        discard_gen "$root" "$gen"
        exec {lockfd}>&-
        if [ "$tainted" = 1 ] || [ -z "$cur" ]; then return 3; fi   # nothing clean to serve
        warn "$owner/$repo: refreshed tree failed the secret check and was discarded; keeping previous snapshot"
        return 1
    fi
    # Swap in with an atomic rename of a symlink. A pre-symlink (legacy) mirror
    # directory is moved aside first (running containers keep their mount of it).
    local tmp="$m.new.$$" prev=""
    [ -L "$m" ] && prev="$(readlink -f "$m")"
    ln -s "$(basename "$gen")" "$tmp" || { discard_gen "$root" "$gen"; exec {lockfd}>&-; return 1; }
    if [ -e "$m" ] && [ ! -L "$m" ]; then
        mv -T "$m" "$m.legacy.$now-$$" || { rm -f "$tmp"; discard_gen "$root" "$gen"; exec {lockfd}>&-; return 1; }
        touch -- "$m.legacy.$now-$$.superseded" 2>/dev/null || true
        git -C "$root" worktree prune 2>/dev/null || true
    fi
    if ! mv -T "$tmp" "$m"; then
        rm -f "$tmp"; discard_gen "$root" "$gen"; exec {lockfd}>&-; return 1
    fi
    # The swap just superseded the previous snapshot: start its keep-window clock now.
    [ -n "$prev" ] && [ -d "$prev" ] && { touch -- "$prev.superseded" 2>/dev/null || true; }
    gc_gens "$root" "$owner" "$repo" "$now" "$(readlink -f "$m")"
    echo "$now" > "$stamp"
    exec {lockfd}>&-
    return 0
}

# discard_gen <host-checkout> <dir> — remove a snapshot directory and its worktree entry.
discard_gen() {
    git -C "$1" worktree remove --force "$2" >/dev/null 2>&1 || rm -rf -- "$2"
    [ -e "$2" ] && rm -rf -- "$2"
    rm -f -- "$2.superseded"
    git -C "$1" worktree prune 2>/dev/null || true
}

# gc_gens <root> <owner> <repo> <now> <current-dir> — delete superseded snapshot
# (and moved-aside legacy) directories whose SUPERSEDED time is older than
# GEN_KEEP_SECS. Age runs from the swap that replaced a snapshot (mtime of its
# sibling "<dir>.superseded" marker), not from its creation: a day-old snapshot
# that was current until a moment ago still has running workers mounted on it.
# The current snapshot is never deleted. A non-current directory with no marker
# (older layout) gets one now, so its window starts at this GC rather than expiring.
gc_gens() {
    local root="$1" owner="$2" repo="$3" now="$4" current="$5" g mk sup
    for g in "$MIRROR_DIR/$owner/swarm-mirror-$repo".g* "$MIRROR_DIR/$owner/swarm-mirror-$repo".legacy.*; do
        [[ "$g" == *.superseded ]] && continue
        [ -d "$g" ] && [ ! -L "$g" ] || continue
        [ "$(readlink -f "$g")" = "$current" ] && continue
        mk="$g.superseded"
        [ -f "$mk" ] || { touch -- "$mk" 2>/dev/null || true; continue; }
        sup="$(stat -c %Y -- "$mk" 2>/dev/null)" || continue
        [[ "$sup" =~ ^[0-9]+$ ]] || continue
        [ $((now - sup)) -gt "$GEN_KEEP_SECS" ] && discard_gen "$root" "$g"
    done
}

declare -A SEEN_NAMES=()
IFS=',' read -ra ENTRIES <<< "$REPOS"
for entry in "${ENTRIES[@]}"; do
    entry="${entry#"${entry%%[![:space:]]*}"}"; entry="${entry%"${entry##*[![:space:]]}"}"
    [ -n "$entry" ] || continue
    slug="${entry%%=*}"; explicit=""
    [[ "$entry" == *=* ]] && explicit="${entry#*=}"
    if ! [[ "$slug" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || [[ "$slug" == *..* ]]; then
        warn "ignoring invalid SIBLING_REPOS entry '$entry' (want owner/repo)"
        continue
    fi
    owner="${slug%%/*}"; repo="${slug##*/}"
    # /siblings/<repo> is keyed by the bare repo name: two entries with the same
    # name (a/foo, b/foo) would be a duplicate Docker mount point and stop every
    # worker launching. Refuse the later one; the first entry wins.
    if [ -n "${SEEN_NAMES[$repo]:-}" ]; then
        warn "refusing SIBLING_REPOS entry '$slug': repo name '$repo' is already mounted from '${SEEN_NAMES[$repo]}' at /siblings/$repo (two siblings cannot share a name; rename one checkout or drop an entry)"
        continue
    fi
    SEEN_NAMES[$repo]="$slug"
    m="$MIRROR_DIR/$owner/swarm-mirror-$repo"
    if [ "$MODE" = "ensure" ]; then
        rc=0; refresh_one "$owner" "$repo" "$explicit" || rc=$?
        if [ "$rc" -eq 3 ]; then
            warn "$owner/$repo: secret check failed; mirror NOT listed or mounted"
            continue
        fi
    fi
    [ -f "$m/.git" ] || continue
    # Fail closed on every listing (also list mode, and a failed refresh that left
    # an earlier tainted mirror in place): never print a mirror holding secrets.
    if secrets_present "$m"; then
        warn "$owner/$repo: secret-named file in mirror; NOT listed or mounted"
        continue
    fi
    sha="$(git -C "$m" rev-parse --short=12 HEAD 2>/dev/null)" || continue
    printf '%s\t%s\t%s\n' "$repo" "$sha" "$m"
done
exit 0
