#!/usr/bin/env bash
# test-sibling-mirrors.sh — issue #1168: read-only sibling-repo mirrors.
# Docker-free: exercises scripts/sibling-mirrors.sh against throwaway git
# repos, plus static checks that sandbox.sh mounts only the mirror, :ro.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/sibling-mirrors.sh"
fail=0; ok() { echo "PASS: $1"; }; bad() { echo "FAIL: $1"; fail=1; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@e GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@e
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

# Two "GitHub" origins (bare), each with a live host checkout under $T/work.
mk_sibling() {
  local name="$1"
  git init -q --bare -b main "$T/origin/$name.git"
  git clone -q "$T/origin/$name.git" "$T/work/$name" 2>/dev/null
  git -C "$T/work/$name" checkout -q -b main 2>/dev/null || true
  echo "code-$name" > "$T/work/$name/app.txt"
  echo ".env.example" > "$T/work/$name/.env.example"
  git -C "$T/work/$name" add -A
  git -C "$T/work/$name" commit -q -m init
  git -C "$T/work/$name" push -q origin main
  git -C "$T/work/$name" remote set-url origin "https://github.com/acme/$name.git"
  git -C "$T/work/$name" config "url.$T/origin/$name.git.insteadOf" "https://github.com/acme/$name.git"
  git -C "$T/work/$name" fetch -q origin
  git -C "$T/work/$name" remote set-head origin main >/dev/null 2>&1 || true
  # Live-checkout hazards the mirror must not carry: untracked secrets + dirty edits.
  echo "SECRET=1" > "$T/work/$name/.env"
  echo "old" > "$T/work/$name/.env.old"
  echo "dirty" >> "$T/work/$name/app.txt"
}
mkdir -p "$T/origin" "$T/work"
mk_sibling alpha
mk_sibling beta

export SWARM_MIRROR_DIR="$T/mirrors" SIBLING_SEARCH_DIRS="$T/work" SIBLING_REFRESH_SECS=900
export SIBLING_REPOS="acme/alpha, acme/beta"

out="$("$SCRIPT" ensure)"
want_a="$(git -C "$T/origin/alpha.git" rev-parse --short=12 main)"
want_b="$(git -C "$T/origin/beta.git" rev-parse --short=12 main)"
grep -q "^alpha	$want_a	$T/mirrors/acme/swarm-mirror-alpha$" <<<"$out" && ok "alpha mirror at origin default-branch SHA" || bad "alpha line: $out"
grep -q "^beta	$want_b	" <<<"$out" && ok "beta mirror at origin default-branch SHA" || bad "beta line: $out"

for r in alpha beta; do
  m="$T/mirrors/acme/swarm-mirror-$r"
  [ "$(cat "$m/app.txt")" = "code-$r" ] && ok "$r: tracked content clean (dirty edit not mirrored)" || bad "$r: content leaked dirty edit"
  [ ! -e "$m/.env" ] && [ ! -e "$m/.env.old" ] && ok "$r: no .env / .env.old" || bad "$r: untracked secret present"
  [ -f "$m/.env.example" ] && ok "$r: .env.example kept" || bad "$r: .env.example wrongly removed"
done
[ "$(git -C "$T/work/alpha" rev-parse --abbrev-ref HEAD)" = "main" ] && grep -q dirty "$T/work/alpha/app.txt" && ok "live checkout branch and dirty edits untouched" || bad "live checkout disturbed"
git -C "$T/work/alpha" worktree list | grep -q 'swarm-mirror-alpha' && ok "worktree named swarm-mirror-* in sibling" || bad "worktree name"
[ -f "$T/mirrors/acme/swarm-mirror-alpha/.git" ] && ok ".git is a pointer file (sibling .git/config stays out of the mount)" || bad ".git not a file"

# Rate limit: a new upstream commit is NOT picked up inside the window...
git clone -q "$T/origin/alpha.git" "$T/pusher" 2>/dev/null
echo v2 > "$T/pusher/app.txt"; git -C "$T/pusher" commit -qam v2; git -C "$T/pusher" push -q origin main
new_a="$(git -C "$T/origin/alpha.git" rev-parse --short=12 main)"
out="$("$SCRIPT" ensure)"
grep -q "^alpha	$want_a	" <<<"$out" && ok "refresh rate-limited inside SIBLING_REFRESH_SECS" || bad "refreshed too early: $out"
# ...but is after the window passes (age the stamp).
echo 1 > "$T/mirrors/.state/acme__alpha.stamp"
out="$("$SCRIPT" ensure)"
grep -q "^alpha	$new_a	" <<<"$out" && ok "refresh picks up new origin SHA after the window" || bad "no refresh: $out"
[ "$(cat "$T/mirrors/acme/swarm-mirror-alpha/app.txt")" = "v2" ] && ok "mirror content advanced" || bad "content stale"

# list mode never fetches.
echo v3 > "$T/pusher/app.txt"; git -C "$T/pusher" commit -qam v3; git -C "$T/pusher" push -q origin main
echo 1 > "$T/mirrors/.state/acme__alpha.stamp"
out="$("$SCRIPT" list)"
grep -q "^alpha	$new_a	" <<<"$out" && ok "list mode does not fetch" || bad "list fetched: $out"

# Lock: concurrent ensures on a stale mirror all succeed and end consistent.
echo 1 > "$T/mirrors/.state/acme__alpha.stamp"
for _ in 1 2 3 4; do "$SCRIPT" ensure >"$T/c.$_" 2>&1 & done; wait
v3="$(git -C "$T/origin/alpha.git" rev-parse --short=12 main)"
[ "$(git -C "$T/mirrors/acme/swarm-mirror-alpha" rev-parse --short=12 HEAD)" = "$v3" ] && ! grep -l "failed\|lock timeout" "$T"/c.* >/dev/null 2>&1 && ok "concurrent ensure is serialised, no errors" || bad "concurrent ensure: $(cat "$T"/c.*)"

# Atomic swap (PR #1170 review): the mounted path is a symlink to a snapshot dir;
# a refresh stages the new tree in a NEW dir, so the mounted path never holds a
# secret file, even briefly, and the previous snapshot stays valid for running
# containers. A post-checkout hook probes the mounted path while the new tree is
# being checked out (that is when a tracked .env lands on disk).
m="$T/mirrors/acme/swarm-mirror-alpha"
[ -L "$m" ] && ok "mounted path is a symlink to the current snapshot" || bad "mirror path not a symlink"
old_gen="$(readlink -f "$m")"
cat > "$T/work/alpha/.git/hooks/post-checkout" <<HOOK
#!/bin/sh
echo ran >> "$T/probe"
[ -e "$m/.env" ] && echo LEAK >> "$T/probe"
exit 0
HOOK
chmod +x "$T/work/alpha/.git/hooks/post-checkout"

# A repo that TRACKS secret-named files gets them scrubbed from the mirror.
echo "TOKEN=x" > "$T/pusher/.env"; echo '{}' > "$T/pusher/auth.json"; echo 'export X=1' > "$T/pusher/.envrc"
git -C "$T/pusher" add -f .env auth.json .envrc; git -C "$T/pusher" commit -qm "oops tracked secrets"; git -C "$T/pusher" push -q origin main
echo 1 > "$T/mirrors/.state/acme__alpha.stamp"
"$SCRIPT" ensure >/dev/null 2>"$T/err"
m="$T/mirrors/acme/swarm-mirror-alpha"
[ ! -e "$m/.env" ] && [ ! -e "$m/auth.json" ] && [ ! -e "$m/.envrc" ] && grep -q "removing tracked secret-named" "$T/err" && ok "tracked .env/.envrc/auth*.json scrubbed with warning" || bad "secrets remain in mirror"
grep -q '^ran$' "$T/probe" && ! grep -q LEAK "$T/probe" && ok "mounted path never held a secret file while the new tree was staged" || bad "probe: $(cat "$T/probe" 2>/dev/null)"
new_gen="$(readlink -f "$m")"
[ "$new_gen" != "$old_gen" ] && [ -f "$new_gen/app.txt" ] && ok "refresh flipped the symlink to a new snapshot dir" || bad "symlink not flipped"
[ -d "$old_gen" ] && [ "$(cat "$old_gen/app.txt")" = "v3" ] && ok "previous snapshot dir kept intact for running containers" || bad "old snapshot gone"
rm -f "$T/work/alpha/.git/hooks/post-checkout"
# Same SHA, clean tree: no new snapshot is built.
echo 1 > "$T/mirrors/.state/acme__alpha.stamp"; "$SCRIPT" ensure >/dev/null 2>&1
[ "$(readlink -f "$m")" = "$new_gen" ] && ok "unchanged origin SHA keeps the same snapshot dir" || bad "needless rebuild"
# Superseded snapshots are deleted once older than SIBLING_GEN_KEEP_SECS.
git -C "$T/pusher" pull -q origin main 2>/dev/null; echo v4 > "$T/pusher/app.txt"; git -C "$T/pusher" commit -qam v4; git -C "$T/pusher" push -q origin main
echo 1 > "$T/mirrors/.state/acme__alpha.stamp"
SIBLING_GEN_KEEP_SECS=0 "$SCRIPT" ensure >/dev/null 2>&1
sleep 1; echo 1 > "$T/mirrors/.state/acme__alpha.stamp"
git -C "$T/pusher" commit -q --allow-empty -m v5; git -C "$T/pusher" push -q origin main
SIBLING_GEN_KEEP_SECS=0 "$SCRIPT" ensure >/dev/null 2>&1
[ ! -e "$old_gen" ] && [ -f "$m/app.txt" ] && ok "old snapshot dirs garbage-collected after the keep window" || bad "old snapshot not collected"

# GC ages from SUPERSESSION, not creation (PR #1170 review): an old-created
# snapshot superseded just now survives; one superseded past the grace period goes.
gm="$T/mirrors/acme"; cur_gen="$(readlink -f "$m")"
old_a="$gm/swarm-mirror-alpha.g1000-1"; old_b="$gm/swarm-mirror-alpha.g1001-1"
mkdir -p "$old_a" "$old_b"; echo x > "$old_a/f"; echo x > "$old_b/f"
touch "$old_a.superseded"                        # created long ago, superseded just now
touch -d '2 days ago' "$old_b.superseded"        # superseded past the 1-day grace
git -C "$T/pusher" commit -q --allow-empty -m v6; git -C "$T/pusher" push -q origin main
echo 1 > "$T/mirrors/.state/acme__alpha.stamp"
"$SCRIPT" ensure >/dev/null 2>&1
[ -d "$old_a" ] && ok "old-created, just-superseded snapshot survives GC" || bad "recently superseded snapshot deleted"
[ ! -e "$old_b" ] && [ ! -e "$old_b.superseded" ] && ok "snapshot superseded past the grace period is removed" || bad "stale superseded snapshot kept"
[ -d "$(readlink -f "$m")" ] && [ -f "$m/app.txt" ] && ok "current snapshot is never deleted" || bad "current snapshot missing"

# Secret check fails CLOSED (PR #1170 review): a mirror that still holds a secret
# file after scrubbing is never listed, so neither provision-worker's brief line
# nor sandbox.sh's -v mount can see it. An unremovable .env (inside a read-only
# dir) forces the assertion to fail; root ignores dir modes, so skip there.
if [ "$(id -u)" != 0 ]; then
  mb="$T/mirrors/acme/swarm-mirror-beta"
  mkdir -p "$mb/locked"; echo "SECRET=2" > "$mb/locked/.env"; chmod 555 "$mb/locked"
  echo 1 > "$T/mirrors/.state/acme__beta.stamp"
  # A fresh staged tree is rebuilt on every refresh; make its scrub fail with an
  # rm shim that silently keeps .env files, so the tainted served tree has no clean replacement.
  mkdir -p "$T/shim"
  printf '#!/bin/sh\nfor a in "$@"; do case "$a" in */.env) exit 0 ;; esac; done\nexec /bin/rm "$@"\n' > "$T/shim/rm"; chmod +x "$T/shim/rm"
  git clone -q "$T/origin/beta.git" "$T/pusherb" 2>/dev/null; echo "S=1" > "$T/pusherb/.env"
  git -C "$T/pusherb" add -f .env; git -C "$T/pusherb" commit -qm "tracked secret"; git -C "$T/pusherb" push -q origin main
  SIBLING_REPOS="acme/alpha,acme/beta" out="$(PATH="$T/shim:$PATH" "$SCRIPT" ensure 2>"$T/err")"
  ! grep -q "^beta	" <<<"$out" && grep -q "^alpha	" <<<"$out" && grep -q "secret check failed" "$T/err" && ok "ensure: mirror failing the secret check is not listed (alpha still is)" || bad "secret-failed mirror listed: $out / $(cat "$T/err")"
  line="$(awk -F'\t' '{printf "%s/siblings/%s@%s", (n++ ? ", " : ""), $1, $2}' <<<"$out")"
  ! grep -q "siblings/beta" <<<"$line" && ! grep -q "swarm-mirror-beta" <<<"$out" && ok "provision brief line and sandbox mount list omit the tainted mirror" || bad "tainted mirror reachable by consumers: $line"
  out="$(SIBLING_REPOS="acme/beta" "$SCRIPT" list 2>/dev/null)"
  [ -z "$out" ] && ok "list mode also withholds the tainted mirror" || bad "list printed tainted mirror: $out"
  # A plain fetch failure must not resurrect it (old mirror is served only if clean).
  git -C "$T/work/beta" config "url.$T/nonexistent.insteadOf" "https://github.com/acme/beta.git"
  git -C "$T/work/beta" config --unset "url.$T/origin/beta.git.insteadOf" || true
  echo 1 > "$T/mirrors/.state/acme__beta.stamp"
  out="$(SIBLING_REPOS="acme/beta" "$SCRIPT" ensure 2>/dev/null)"
  [ -z "$out" ] && ok "fetch failure + tainted mirror: still not listed" || bad "fetch failure served tainted mirror: $out"
  # Fetch failure with a CLEAN last-good mirror still serves it.
  chmod 755 "$mb/locked"; rm -rf "$mb/locked"
  out="$(SIBLING_REPOS="acme/beta" "$SCRIPT" ensure 2>/dev/null)"
  grep -q "^beta	" <<<"$out" && ok "fetch failure with clean last-good mirror keeps serving it" || bad "clean last-good mirror dropped: $out"
else
  echo "SKIP: secret-check fail-closed test (running as root; dir modes not enforced)"
fi

# Bad entries and missing checkouts warn, never abort.
SIBLING_REPOS="../evil/x,acme/ghost,acme/beta" out="$("$SCRIPT" ensure 2>"$T/err")"
grep -q "invalid SIBLING_REPOS" "$T/err" && grep -q "no host checkout" "$T/err" && grep -q "^beta	" <<<"$out" && ok "invalid/missing entries warn; good entry still listed" || bad "bad-entry handling: $(cat "$T/err")"

# Duplicate repo names (a/foo, b/foo) share one /siblings/<repo> mount point: the
# later entry is refused with a clear message, the first wins, one line is listed.
SIBLING_REPOS="acme/alpha,other/alpha" out="$("$SCRIPT" ensure 2>"$T/err")"
[ "$(grep -c '^alpha	' <<<"$out")" = 1 ] && grep -q "^alpha	.*/acme/swarm-mirror-alpha$" <<<"$out" && grep -q "refusing SIBLING_REPOS entry 'other/alpha'.*already mounted from 'acme/alpha'" "$T/err" && ok "duplicate repo name refused with a clear message; first entry wins" || bad "duplicate handling: $out / $(cat "$T/err")"

# Legacy layout (mirror dir is a real worktree, pre-symlink) migrates in place.
mk_sibling gamma
lm="$T/mirrors/acme/swarm-mirror-gamma"
git -C "$T/work/gamma" worktree add --detach --force "$lm" origin/main >/dev/null 2>&1
SIBLING_REPOS="acme/gamma" out="$("$SCRIPT" ensure 2>"$T/err")"
[ -L "$lm" ] && grep -q "^gamma	" <<<"$out" && [ -f "$lm/app.txt" ] && ls -d "$lm".legacy.* >/dev/null 2>&1 && ok "legacy mirror directory migrated to a symlinked snapshot" || bad "legacy migration: $out / $(cat "$T/err")"

# Unset knob: silent no-op.
[ -z "$(SIBLING_REPOS= "$SCRIPT" ensure 2>&1)" ] && ok "unset SIBLING_REPOS is a no-op" || bad "unset not silent"

# Reaper listing: --all mode must not offer mirrors for removal.
. "$ROOT/scripts/_load-env.sh" 2>/dev/null || true
if declare -F swarm_own_worktree_dirs >/dev/null; then
  ! swarm_own_worktree_dirs "$T/work/alpha" all | grep -q swarm-mirror && ok "swarm_own_worktree_dirs --all excludes swarm-mirror-*" || bad "mirror listed as own worktree"
fi

# Static: sandbox.sh mounts the mirror dir only, read-only, at /siblings/<repo>.
grep -q '"-v" "\$_sib_path:/siblings/\$_sib_repo:ro"' "$ROOT/sandbox.sh" && ok "sandbox.sh mounts mirror :ro at /siblings/<repo>" || bad "sandbox.sh mount line missing"
grep -q 'SIBLING_REPOS SWARM_MIRROR_DIR' "$ROOT/scripts/provision-worker.sh" && ok "provision-worker.sh passes SIBLING_* to the worker window" || bad "PASS_VARS missing SIBLING_*"
for v in SIBLING_GEN_KEEP_SECS SIBLING_REFRESH_SECS SIBLING_SEARCH_DIRS; do
  sed -n '/^    PASS_VARS=(/,/^    )/p' "$ROOT/scripts/provision-worker.sh" | tr ' ' '\n' | grep -qx "$v" && ok "PASS_VARS forwards $v to the window env" || bad "PASS_VARS missing $v"
done

exit $fail
