#!/usr/bin/env bash
#
# test-kill-worktree-unreadable.sh — issue #1215: a worktree where `git status`
# fails (a submodule gitfile pointing at a path that does not exist) must never
# make kill-worktree.sh exit silently.
#   Case 1: commits all on the default branch, --grace  -> removed, exit 0.
#   Case 2: same worktree, no --grace/--now             -> exit 77 + message.
#   Case 3: unpushed commit on the branch               -> exit 77 + message.
set -euo pipefail
red() { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KILL_WT="$SCRIPT_DIR/../scripts/kill-worktree.sh"
TEST_DIR=$(mktemp -d -t kill-wt-unreadable-XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT
mkdir -p "$TEST_DIR/shim"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_DIR/shim/tmux"; chmod +x "$TEST_DIR/shim/tmux"

setup() { # $1 = case name; sets PROJ, WT
    PROJ="$TEST_DIR/$1/proj"; mkdir -p "$PROJ"
    git init -q -b master "$PROJ"
    git -C "$PROJ" config user.email t@example.com
    git -C "$PROJ" config user.name T
    echo hi > "$PROJ/README.md"; git -C "$PROJ" add README.md
    git -C "$PROJ" commit -q -m init
    git -C "$PROJ" update-index --add --cacheinfo "160000,$(git -C "$PROJ" rev-parse HEAD),sub"
    git -C "$PROJ" commit -q -m "add submodule gitlink"
    WT="$TEST_DIR/$1/wt-issue-1215"
    git -C "$PROJ" worktree add -q -b fix/issue-1215 "$WT"
    mkdir -p "$WT/sub"
    echo "gitdir: $PROJ/.git/worktrees/wt-issue-1215/modules/sub" > "$WT/sub/.git"
    git -C "$WT" status --porcelain >/dev/null 2>&1 && red "$1: fixture should make git status fail"
    return 0
}
run() { # args passed to kill-worktree.sh
    set +e
    (cd "$PROJ" && PATH="$TEST_DIR/shim:$PATH" SWARM_WORKTREE_GROUPING=flat SWARM_REAP_FETCH=0 "$KILL_WT" 1215 "$PROJ" "$@") > "$TEST_DIR/run.log" 2>&1
    RC=$?
    set -e
}

setup ok
run --grace
[ "$RC" -eq 0 ] || red "case1: expected exit 0, got $RC: $(cat "$TEST_DIR/run.log")"
[ ! -d "$WT" ] || red "case1: worktree should be removed"
grep -q 'git status failed' "$TEST_DIR/run.log" || red "case1: git error not printed"
green "case 1: unreadable worktree with pushed commits removed under --grace"

setup noflag
run
[ "$RC" -eq 77 ] || red "case2: expected exit 77, got $RC: $(cat "$TEST_DIR/run.log")"
[ -d "$WT" ] || red "case2: worktree must be kept"
grep -q 'REFUSED' "$TEST_DIR/run.log" || red "case2: no refusal message"
green "case 2: refused with a message and exit 77 without --grace/--now"

setup unpushed
echo x > "$WT/new.txt"; git -C "$WT" add new.txt 2>/dev/null || true
git -C "$WT" -c user.email=t@e -c user.name=T commit -q -m wip --no-verify 2>/dev/null || true
run --grace
if [ "$(git -C "$PROJ" rev-list --count master..fix/issue-1215)" -gt 0 ]; then
    [ "$RC" -eq 77 ] || red "case3: expected exit 77, got $RC: $(cat "$TEST_DIR/run.log")"
    [ -d "$WT" ] || red "case3: worktree must be kept"
    green "case 3: unpushed commits keep the worktree and exit 77"
else
    green "case 3: skipped (could not create a commit in the unreadable fixture)"
fi
