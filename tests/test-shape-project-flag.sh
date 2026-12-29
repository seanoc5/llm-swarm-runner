#!/usr/bin/env bash
# test-shape-project-flag.sh — issue #1214: -C/--project, --init and target-dir
# validation for llm-start.sh and llm-stop.sh. All invalid-dir cases must exit 2
# before any side effect (no .swarm/ created, no tmux touched).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
START="$REPO_ROOT/llm-start.sh"
STOP="$REPO_ROOT/llm-stop.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1" >&2; FAIL=$((FAIL + 1)); }
rc_of() { local rc=0; "$@" >"$TMP/out" 2>"$TMP/err" </dev/null || rc=$?; echo "$rc"; }
expect_rc() { # desc want cmd...
    local d="$1" want="$2"; shift 2
    local got; got="$(rc_of "$@")"
    [ "$got" = "$want" ] && pass "$d" || fail "$d (exit $got, want $want): $(head -c 300 "$TMP/err")"
}

# Stub tmux that logs every call, so "no side effects" is checkable.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/tmux" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$STUB_TMUX_LOG"
exit 1
STUB
chmod +x "$TMP/bin/tmux"
export STUB_TMUX_LOG="$TMP/tmux.log"; : > "$STUB_TMUX_LOG"
export PATH="$TMP/bin:$PATH" NON_INTERACTIVE=1 WATCH=0 STATUS=0 HOME="$TMP"

mkrepo() { mkdir -p "$1"; git -C "$1" init -q; }
mkrepo "$TMP/repo"                 # git root, no .swarm
mkrepo "$TMP/swarmrepo"; mkdir "$TMP/swarmrepo/.swarm"
mkdir -p "$TMP/repo/sub" "$TMP/plain"

echo "=== llm-start.sh: invalid targets exit 2 with no side effects ==="
expect_rc "missing dir"                 2 "$START" -C "$TMP/nope"
expect_rc "non-git dir"                 2 "$START" -C "$TMP/plain"
expect_rc "git subdirectory"            2 "$START" -C "$TMP/repo/sub"
expect_rc "git root without .swarm"     2 "$START" -C "$TMP/repo"
grep -q -- '--init' "$TMP/err" && pass "hint mentions --init" || fail "no --init hint"
expect_rc "--project= form, missing"    2 "$START" --project="$TMP/nope"
expect_rc "-C without value"            2 "$START" -C
expect_rc "-C followed by a flag"       2 "$START" -C --init
[ ! -e "$TMP/repo/.swarm" ] && [ ! -e "$TMP/plain/.swarm" ] && pass "no .swarm created" || fail ".swarm created on refusal"
[ ! -s "$STUB_TMUX_LOG" ] && pass "tmux untouched on refusal" || fail "tmux called: $(cat "$STUB_TMUX_LOG")"
(cd "$TMP/plain" && expect_rc "implicit \$PWD non-git" 2 "$START")
expect_rc "positional path is a PROMPT, not a dir (cwd non-git)" 2 bash -c "cd '$TMP/plain' && '$START' '$TMP/swarmrepo'"

echo "=== llm-start.sh: help text and flag parsing ==="
"$START" --help > "$TMP/help" 2>&1 || true
for w in -C --project --init; do grep -q -- "$w" "$TMP/help" && pass "help documents $w" || fail "help missing $w"; done
# Valid dir passes validation: run past it with a cut-off tmux stub; just
# assert it did not exit 2 from validation (tmux stub fails later, any rc != 2
# with no 'llm-start.sh:' validation message).
for form in "-C $TMP/swarmrepo" "--project $TMP/swarmrepo" "--project=$TMP/swarmrepo" "--init -C $TMP/repo"; do
    # shellcheck disable=SC2086
    "$START" $form -- "hello world" >"$TMP/out" 2>"$TMP/err" </dev/null || true
    if grep -qE 'llm-start.sh: (directory not found|not a git|.*not its top|.* has no \.swarm)' "$TMP/err"; then
        fail "valid form rejected: $form: $(head -c 200 "$TMP/err")"
    else pass "valid form accepted: $form"; fi
done
[ -d "$TMP/repo/.swarm" ] && pass "--init bootstrapped .swarm" || fail "--init did not create .swarm"
grep -q 'swarm-swarmrepo' "$STUB_TMUX_LOG" && pass "-C resolved basename for socket" || fail "socket not derived from -C dir"
expect_rc "-C after the prompt is refused"        2 "$START" "do work" -C "$TMP/swarmrepo"
grep -q "must come before the prompt" "$TMP/err" && pass "message names the ordering rule" || fail "ordering message missing"
expect_rc "--project=D after the prompt is refused" 2 "$START" "do work" --project="$TMP/swarmrepo"
expect_rc "--init after the prompt is refused"  2 "$START" -C "$TMP/swarmrepo" "do work" --init

echo "=== llm-stop.sh ==="
: > "$STUB_TMUX_LOG"
expect_rc "missing dir"                 2 "$STOP" -C "$TMP/nope"
expect_rc "dir without .swarm/session"  2 "$STOP" "$TMP/plain"
grep -q 'not a swarm directory' "$TMP/err" && pass "message says not a swarm directory" || fail "message wrong"
expect_rc "both positional and -C"      2 "$STOP" -C "$TMP/swarmrepo" "$TMP/swarmrepo"
expect_rc "both positional and --project=" 2 "$STOP" "$TMP/swarmrepo" --project="$TMP/swarmrepo"
expect_rc "-C without value"            2 "$STOP" -C
for form in "-C $TMP/swarmrepo" "--project $TMP/swarmrepo" "--project=$TMP/swarmrepo" "$TMP/swarmrepo"; do
    # shellcheck disable=SC2086
    expect_rc "stop accepts: $form" 0 "$STOP" $form
done
(cd "$TMP/swarmrepo" && expect_rc "defaults to \$PWD" 0 "$STOP")
# Live tmux session on the right socket qualifies a dir with no .swarm/.
cat > "$TMP/bin/tmux" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$STUB_TMUX_LOG"
[ "$1" = "-L" ] && [ "$2" = "swarm-plain" ] && [ "$3" = "has-session" ] && exit 0
exit 0
STUB
expect_rc "live session qualifies dir without .swarm" 0 "$STOP" --dry-run -C "$TMP/plain"

echo; echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
