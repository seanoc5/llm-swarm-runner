#!/usr/bin/env bash
#
# test-kill-worktree-unreadable.sh — issue #1215: a worktree where `git status`
# fails (a submodule gitfile pointing at a path that does not exist) must never
# make kill-worktree.sh exit silently.
#   Case 1: commits all on the default branch, --grace  -> removed, exit 0.
#   Case 2: same worktree, no --grace/--now             -> exit 77 + message.
#   Case 3: unpushed commit on the branch               -> exit 77 + message.
#   Case 4: locked worktree                             -> exit 77, kept.
#   Case 5: worktree path containing a space            -> removed, exit 0.
#   Case 6: lock probe (git worktree list) fails        -> exit 77, kept.
#   Case 7: commit count unknown (rev-list fails)       -> exit 77, kept.
#   Case 8: uncommitted tracked edit                    -> saved patch, removed.
#   Case 9: edit cannot be saved                        -> --grace refuses, --now removes.
#   Case 10: untracked files cannot be listed           -> --grace refuses, --now removes.
#   Case 11: untracked file over the size cap           -> --grace refuses (names size+cap), --now removes.
#   Case 12: unreadable submodule dir holds files       -> --grace refuses + warns, --now removes.
#   Case 13: healthy dirty submodule beside a broken one -> --grace refuses naming it.
#   Case 14: healthy clean submodule beside a broken one -> reaps.
#   Case 15: find fails                                  -> --grace refuses.
#   Case 16: non-ASCII submodule path holding a file     -> --grace refuses.
#   Cases 17-20 (#1264): submodule stash, unpushed side branch, unpushed HEAD, emptied submodule with real .git dir -> --grace refuses.
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/scrub-coord-env.sh"   # issue #1282
red() { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KILL_WT="$SCRIPT_DIR/../scripts/kill-worktree.sh"
TEST_DIR=$(mktemp -d -t kill-wt-unreadable-XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT
mkdir -p "$TEST_DIR/shim"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_DIR/shim/tmux"; chmod +x "$TEST_DIR/shim/tmux"

# git shim: SHIM_FAIL=probe fails `worktree list` once `status` has run (the
# lock probe comes after it; the earlier path lookups come before);
# SHIM_FAIL=revlist fails `rev-list --count`; SHIM_FAIL=save fails the
# `--ignore-submodules=all` diff used to save edits.
REAL_GIT="$(command -v git)"
cat > "$TEST_DIR/shim/git" <<SHIMEOF
#!/usr/bin/env bash
args=" \$* "
case "\$args" in *" status "*) touch "$TEST_DIR/seen-status" ;; esac
case "\${SHIM_FAIL:-}" in
  probe) case "\$args" in *" worktree list "*) [ -e "$TEST_DIR/seen-status" ] && exit 1 ;; esac ;;
  revlist) case "\$args" in *" rev-list --count HEAD "*) exit 1 ;; esac ;;
  save) case "\$args" in *"--ignore-submodules=all"*) exit 1 ;; esac ;;
  lsfiles) case "\$args" in *" ls-files -z --others "*) exit 1 ;; esac ;;
esac
exec "$REAL_GIT" "\$@"
SHIMEOF
chmod +x "$TEST_DIR/shim/git"

setup() { # $1 = case name; sets PROJ, WT
    PROJ="$TEST_DIR/$1/proj"; mkdir -p "$PROJ"
    git init -q -b master "$PROJ"
    git -C "$PROJ" config user.email t@example.com
    git -C "$PROJ" config user.name T
    echo hi > "$PROJ/README.md"; git -C "$PROJ" add README.md
    git -C "$PROJ" commit -q -m init
    git -C "$PROJ" update-index --add --cacheinfo "160000,$(git -C "$PROJ" rev-parse HEAD),sub"
    git -C "$PROJ" update-index --add --cacheinfo "160000,$(git -C "$PROJ" rev-parse HEAD),sub2"
    git -C "$PROJ" update-index --add --cacheinfo "160000,$(git -C "$PROJ" rev-parse HEAD),süb"
    git -C "$PROJ" commit -q -m "add submodule gitlink"
    WT="$TEST_DIR/$1/${WT_PARENT:+$WT_PARENT/}wt-issue-1215"
    mkdir -p "$(dirname "$WT")"
    git -C "$PROJ" worktree add -q -b fix/issue-1215 "$WT"
    rm -f "$TEST_DIR/seen-status"
    mkdir -p "$WT/sub"
    echo "gitdir: $PROJ/.git/worktrees/wt-issue-1215/modules/sub" > "$WT/sub/.git"
    git -C "$WT" status --porcelain >/dev/null 2>&1 && red "$1: fixture should make git status fail"
    return 0
}
run() { # args passed to kill-worktree.sh
    set +e
    (cd "$PROJ" && PATH="$TEST_DIR/shim:$PATH" SWARM_WORKTREE_GROUPING=flat SWARM_REAP_FETCH=0 SWARM_REAP_GRACE_SECS="${SWARM_REAP_GRACE_SECS:-14400}" "$KILL_WT" 1215 "$PROJ" "$@") > "$TEST_DIR/run.log" 2>&1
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
    red "case 3: fixture failed to create an unpushed commit"
fi

setup locked
git -C "$PROJ" worktree lock "$WT"
run --grace
[ "$RC" -eq 77 ] || red "case4: expected exit 77, got $RC: $(cat "$TEST_DIR/run.log")"
[ -d "$WT" ] || red "case4: locked worktree must be kept"
grep -q 'worktree unlock' "$TEST_DIR/run.log" || red "case4: no next step printed"
green "case 4: a locked unreadable worktree is refused, not force-removed"

WT_PARENT="with space" setup spaced
run --grace
[ "$RC" -eq 0 ] || red "case5: expected exit 0, got $RC: $(cat "$TEST_DIR/run.log")"
[ ! -d "$WT" ] || red "case5: worktree with a space in its path should be removed"
green "case 5: a path with a space is matched and removed when unlocked"

WT_PARENT="with space" setup spacedlock
git -C "$PROJ" worktree lock "$WT"
run --grace
{ [ "$RC" -eq 77 ] && [ -d "$WT" ]; } || red "case5b: locked worktree in a spaced path must be kept (rc=$RC): $(cat "$TEST_DIR/run.log")"
green "case 5b: a locked worktree in a spaced path is still refused"

setup probefail
SHIM_FAIL=probe run --grace
[ "$RC" -eq 77 ] || red "case6: expected exit 77, got $RC: $(cat "$TEST_DIR/run.log")"
[ -d "$WT" ] || red "case6: worktree must be kept when the lock probe fails"
green "case 6: a failed lock probe is treated as locked"

setup unknowncount
SHIM_FAIL=revlist run --grace
[ "$RC" -eq 77 ] || red "case7: expected exit 77, got $RC: $(cat "$TEST_DIR/run.log")"
[ -d "$WT" ] || red "case7: worktree must be kept"
grep -q 'unknown=1' "$TEST_DIR/run.log" || red "case7: unknown commit count not reported"
green "case 7: an unknown commit count keeps the worktree"

setup savededit
echo "edited" >> "$WT/README.md"
echo "new" > "$WT/untracked.txt"
SWARM_REAP_GRACE_SECS=0 run --grace
[ "$RC" -eq 0 ] || red "case8: expected exit 0, got $RC: $(cat "$TEST_DIR/run.log")"
[ ! -d "$WT" ] || red "case8: worktree should be removed"
PATCH="$(ls "$PROJ"/.swarm/reaped/iss-1215-*-unreadable.patch 2>/dev/null | head -1)"
{ [ -n "$PATCH" ] && grep -q '^+edited' "$PATCH"; } || red "case8: patch with the edit not saved"
ls "$PROJ"/.swarm/reaped/iss-1215-*-unreadable.untracked.tgz >/dev/null 2>&1 || red "case8: untracked files not saved"
{ grep -q 'saved uncommitted edits' "$TEST_DIR/run.log" && grep -qF "$PATCH" "$TEST_DIR/run.log"; } || red "case8: output does not say where the patch went"
green "case 8: uncommitted edits are saved and the output names the patch"

setup savefail
echo "edited" >> "$WT/README.md"
SHIM_FAIL=save run --grace
{ [ "$RC" -eq 77 ] && [ -d "$WT" ]; } || red "case9: unsavable edits must refuse under --grace (rc=$RC): $(cat "$TEST_DIR/run.log")"
SHIM_FAIL=save run --now
{ [ "$RC" -eq 0 ] && [ ! -d "$WT" ]; } || red "case9: --now must remove anyway (rc=$RC): $(cat "$TEST_DIR/run.log")"
green "case 9: unsavable edits refuse under --grace, --now removes"

setup lsfail
echo "new" > "$WT/untracked.txt"
SHIM_FAIL=lsfiles run --grace
{ [ "$RC" -eq 77 ] && [ -f "$WT/untracked.txt" ]; } || red "case10: unlistable untracked files must refuse under --grace (rc=$RC): $(cat "$TEST_DIR/run.log")"
SHIM_FAIL=lsfiles run --now
{ [ "$RC" -eq 0 ] && [ ! -d "$WT" ]; } || red "case10: --now must remove anyway (rc=$RC): $(cat "$TEST_DIR/run.log")"
green "case 10: unlistable untracked files refuse under --grace, --now removes"

setup overcap
head -c 2097152 /dev/zero > "$WT/big.bin"
SWARM_REAP_SAVE_UNTRACKED_MAX_MB=1 run --grace
{ [ "$RC" -eq 77 ] && [ -f "$WT/big.bin" ]; } || red "case11: over-cap file must refuse under --grace (rc=$RC): $(cat "$TEST_DIR/run.log")"
grep -q '2MB is over the 1MB cap' "$TEST_DIR/run.log" || red "case11: refusal must name size and cap: $(cat "$TEST_DIR/run.log")"
SWARM_REAP_SAVE_UNTRACKED_MAX_MB=1 run --now
{ [ "$RC" -eq 0 ] && [ ! -d "$WT" ]; } || red "case11: --now must remove anyway (rc=$RC): $(cat "$TEST_DIR/run.log")"
green "case 11: over-cap untracked file refuses under --grace naming size and cap, --now removes"

setup subfiles
echo "work" > "$WT/sub/edited.txt"
run --grace
{ [ "$RC" -eq 77 ] && [ -f "$WT/sub/edited.txt" ]; } || red "case12: submodule dir with files must refuse under --grace (rc=$RC): $(cat "$TEST_DIR/run.log")"
grep -q 'submodule sub could not be proven' "$TEST_DIR/run.log" || red "case12: warning must name the submodule: $(cat "$TEST_DIR/run.log")"
run --now
{ [ "$RC" -eq 0 ] && [ ! -d "$WT" ]; } || red "case12: --now must remove anyway (rc=$RC): $(cat "$TEST_DIR/run.log")"
green "case 12: unchecked submodule holding files refuses under --grace, --now removes"

# A healthy submodule (sub2: a clone whose HEAD is on its remote) beside the broken one.
mkorigin() {
    rm -rf "$TEST_DIR/origin"; git init -q -b master "$TEST_DIR/origin"
    git -C "$TEST_DIR/origin" -c user.email=t@e -c user.name=T commit -q --allow-empty -m o
}
mkorigin
setup healthydirty
git clone -q "$TEST_DIR/origin" "$WT/sub2"
echo "work" > "$WT/sub2/edit.txt"
run --grace
{ [ "$RC" -eq 77 ] && [ -f "$WT/sub2/edit.txt" ]; } || red "case13: healthy dirty submodule must refuse (rc=$RC): $(cat "$TEST_DIR/run.log")"
grep -q 'unproven submodule(s).*sub2' "$TEST_DIR/run.log" || red "case13: refusal must name sub2: $(cat "$TEST_DIR/run.log")"
green "case 13: an edit in a healthy submodule beside a broken one refuses, naming it"

setup healthyclean
git clone -q "$TEST_DIR/origin" "$WT/sub2"
run --grace
{ [ "$RC" -eq 0 ] && [ ! -d "$WT" ]; } || red "case14: clean healthy submodule must reap (rc=$RC): $(cat "$TEST_DIR/run.log")"
green "case 14: a clean healthy submodule beside a broken one still reaps"

setup findfail
printf '#!/usr/bin/env bash\nexit 1\n' > "$TEST_DIR/shim/find"; chmod +x "$TEST_DIR/shim/find"
run --grace
rm -f "$TEST_DIR/shim/find"
{ [ "$RC" -eq 77 ] && [ -d "$WT" ]; } || red "case15: a find failure must refuse (rc=$RC): $(cat "$TEST_DIR/run.log")"
green "case 15: a find failure refuses"

setup nonascii
echo "work" > "$WT/süb/edited.txt"
run --grace
{ [ "$RC" -eq 77 ] && [ -f "$WT/süb/edited.txt" ]; } || red "case16: non-ASCII submodule with a file must refuse (rc=$RC): $(cat "$TEST_DIR/run.log")"
grep -q 'süb' "$TEST_DIR/run.log" || red "case16: refusal must name the path: $(cat "$TEST_DIR/run.log")"
green "case 16: a non-ASCII submodule path holding a file refuses"

# issue #1264: a healthy-looking submodule can still hold a stash, a side
# branch or HEAD commits that exist nowhere else.
sm_commit() { git -C "$1" -c user.email=t@e -c user.name=T commit -q --allow-empty -m "$2"; }

mkorigin
setup smstash
git clone -q "$TEST_DIR/origin" "$WT/sub2"
echo "work" > "$WT/sub2/tracked.txt"; git -C "$WT/sub2" add tracked.txt
git -C "$WT/sub2" -c user.email=t@e -c user.name=T stash -q
run --grace
{ [ "$RC" -eq 77 ] && [ -d "$WT/sub2/.git" ]; } || red "case17: submodule stash must refuse (rc=$RC): $(cat "$TEST_DIR/run.log")"
grep -q 'unproven submodule(s).*sub2' "$TEST_DIR/run.log" || red "case17: refusal must name sub2: $(cat "$TEST_DIR/run.log")"
green "case 17: a stash inside a submodule refuses"

setup smbranch
git clone -q "$TEST_DIR/origin" "$WT/sub2"
git -C "$WT/sub2" checkout -q -b side; sm_commit "$WT/sub2" side-work
git -C "$WT/sub2" checkout -q master
run --grace
{ [ "$RC" -eq 77 ] && [ -d "$WT/sub2/.git" ]; } || red "case18: unpushed side branch must refuse (rc=$RC): $(cat "$TEST_DIR/run.log")"
green "case 18: an unpushed side branch inside a submodule refuses"

setup smhead
git clone -q "$TEST_DIR/origin" "$WT/sub2"
sm_commit "$WT/sub2" unpushed
run --grace
{ [ "$RC" -eq 77 ] && [ -d "$WT/sub2/.git" ]; } || red "case19: unpushed HEAD must refuse (rc=$RC): $(cat "$TEST_DIR/run.log")"
green "case 19: an unpushed HEAD inside a submodule refuses"

setup smempty
git clone -q "$TEST_DIR/origin" "$WT/sub2"
sm_commit "$WT/sub2" unpushed
find "$WT/sub2" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
run --grace
{ [ "$RC" -eq 77 ] && [ -d "$WT/sub2/.git" ]; } || red "case20: emptied submodule with a real .git dir must refuse (rc=$RC): $(cat "$TEST_DIR/run.log")"
green "case 20: an emptied submodule with a real .git directory refuses"
