#!/usr/bin/env bash
#
# test-scripts.sh — Sanity checks for the orchestration scripts.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/clean-env.sh"  # #1130

# The functional reap-orphan-worktrees.sh tests below build their fixture
# worktrees directly under $tmproot (flat layout: $tmproot/wt-issue-N) —
# pin the grouping so reap-orphan-worktrees.sh's swarm_worktree_parent()
# scans that same directory regardless of the shipped .env.example default
# (project, since issue #271) or an operator's project-grouped shell env.
export SWARM_WORKTREE_GROUPING=flat

green()  { printf '\033[32m%s\033[0m\n' "$*"; }
red()    { printf '\033[31m%s\033[0m\n' "$*"; }

PASS=0
FAIL=0

check_script() {
    local script="$1"
    echo "Checking $script..."
    
    # 1. Syntax check
    if ! bash -n "$script"; then
        red "  ✗ $script: Syntax error"
        FAIL=$((FAIL + 1))
        return
    fi
    
    # 2. Unbound variables check (simulated)
    # We grep for variable assignments and then for usages to catch obvious typos.
    # A more robust way is to run with 'set -u' but that requires mocking environment.
    if command -v shellcheck &>/dev/null; then
        # SC1091 is informational for dynamic source paths and should not
        # fail the suite. Keep warnings and errors as the quality gate.
        if ! shellcheck -S warning "$script"; then
            red "  ✗ $script: Shellcheck failed"
            FAIL=$((FAIL + 1))
            return
        fi
    else
        red "  WARN: shellcheck not installed — lint gate SKIPPED for $script"
    fi

    # 3. Specific logic checks for llm-start.sh
    if [[ "$script" == *"llm-start.sh" ]]; then
        # Ensure no leftover PROMPT_FILE usage (exact word match)
        if grep -q "\bPROMPT_FILE\b" "$script"; then
            red "  ✗ $script: Contains deprecated PROMPT_FILE"
            FAIL=$((FAIL + 1))
            return
        fi
        # Ensure SYSTEM_PROMPT_FILE is both defined and used
        if ! grep -q "SYSTEM_PROMPT_FILE=" "$script" || ! grep -q "\$SYSTEM_PROMPT_FILE" "$script"; then
            red "  ✗ $script: SYSTEM_PROMPT_FILE definition/usage mismatch"
            FAIL=$((FAIL + 1))
            return
        fi
    fi

    # 4. Specific logic checks for sandbox.sh
    if [[ "$script" == *"sandbox.sh" ]]; then
        # Workers are foreground-only: the docker run env must disable claude
        # background Bash tasks, and the opts array must actually be expanded
        # in the docker run invocation (#301).
        if ! grep -q 'CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1' "$script"; then
            red "  ✗ $script: Missing CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 in worker env"
            FAIL=$((FAIL + 1))
            return
        fi
        if ! grep -q 'FOREGROUND_ONLY_ENV_OPTS\[@\]' "$script"; then
            red "  ✗ $script: FOREGROUND_ONLY_ENV_OPTS defined but not passed to docker run"
            FAIL=$((FAIL + 1))
            return
        fi
        # Deny by default (#298, restored by #715 after the #607 trial);
        # SANDBOX_ALLOW_BACKGROUND_TASKS=1 is the per-project opt-out.
        if ! grep -q 'SANDBOX_ALLOW_BACKGROUND_TASKS:-0' "$script"; then
            red "  ✗ $script: SANDBOX_ALLOW_BACKGROUND_TASKS knob missing or not defaulting to deny (#715)"
            FAIL=$((FAIL + 1))
            return
        fi
    fi

    # 5. Specific logic checks for coordinator-claude.sh
    if [[ "$script" == *"coordinator-claude.sh" ]]; then
        # The coordinator is foreground-only too (#383). #301 covered workers
        # only, and the 20h leaked poll loop that closed this gap was a
        # coordinator — so this guard exists to stop the same one-role-only
        # regression happening twice.
        if ! grep -q 'CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1' "$script"; then
            red "  ✗ $script: Missing CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 in coordinator env"
            FAIL=$((FAIL + 1))
            return
        fi
        # Deny by default (#715); the knob set to 1 is the opt-out.
        if ! grep -q 'COORDINATOR_ALLOW_BACKGROUND_TASKS:-0' "$script"; then
            red "  ✗ $script: COORDINATOR_ALLOW_BACKGROUND_TASKS knob missing or not defaulting to deny (#715)"
            FAIL=$((FAIL + 1))
            return
        fi
    fi

    green "  ✓ $script: Passed sanity checks"
    PASS=$((PASS + 1))
}

# Self-locate so the test runs from any clone path.
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LLM_SWARM_DIR="${LLM_SWARM_DIR:-$(dirname "$TESTS_DIR")}"

echo "=== Script Sanity Checks ==="
check_script "$LLM_SWARM_DIR/llm-start.sh"
check_script "$LLM_SWARM_DIR/sandbox.sh"
check_script "$LLM_SWARM_DIR/scripts/coordinator-claude.sh"
check_script "$LLM_SWARM_DIR/scripts/coordinator-codex.sh"
check_script "$LLM_SWARM_DIR/scripts/coordinator-gemini.sh"
check_script "$LLM_SWARM_DIR/scripts/worker-listener.sh"
check_script "$LLM_SWARM_DIR/scripts/reap-orphan-worktrees.sh"
check_script "$LLM_SWARM_DIR/scripts/kill-worktree.sh"
check_script "$LLM_SWARM_DIR/scripts/kill-finished-workers.sh"
check_script "$LLM_SWARM_DIR/scripts/requeue.sh"

# --- Functional: repurposed-worktree PR lookup (issue #97) ------------------
#
# reap-orphan-worktrees.sh used to key its PR-finalized check on
# fix/issue-N, derived from the wt-issue-N dirname. That breaks when a
# worktree is repurposed onto a different branch mid-life (checkout -B from
# a parked worker) — the dirname stays wt-issue-N forever, but the branch
# actually checked out (and its PR) is something else. This reproduces that
# scenario with a mocked `gh` (no network/auth needed) and asserts the
# script reaps based on the ACTUAL checked-out branch's PR state, not the
# dirname-derived one.
test_repurposed_worktree_reap() {
    local name="repurposed-worktree PR lookup"
    echo "Checking $name..."

    local tmproot
    tmproot="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '$tmproot'" RETURN

    local upstream="$tmproot/upstream.git"
    local project="$tmproot/project"
    local wt="$tmproot/wt-issue-42"

    git -c init.defaultBranch=main init -q --bare "$upstream" || { red "  ✗ $name: bare init failed"; FAIL=$((FAIL + 1)); return; }
    git -c init.defaultBranch=main clone -q "$upstream" "$project" || { red "  ✗ $name: clone failed"; FAIL=$((FAIL + 1)); return; }
    (
        cd "$project" &&
        git config user.email test@example.com &&
        git config user.name "Test" &&
        echo x > x && git add x && git commit -qm initial &&
        git push -q origin main
    ) >/dev/null 2>&1 || { red "  ✗ $name: initial commit/push failed"; FAIL=$((FAIL + 1)); return; }

    git -C "$project" worktree add -q "$wt" -b fix/issue-42 >/dev/null 2>&1 || { red "  ✗ $name: worktree add failed"; FAIL=$((FAIL + 1)); return; }
    (
        cd "$wt" &&
        echo y > y && git add y && git commit -qm "issue-42 work" &&
        git push -q origin fix/issue-42
    ) >/dev/null 2>&1 || { red "  ✗ $name: fix/issue-42 setup failed"; FAIL=$((FAIL + 1)); return; }

    # Repurpose: same worktree dir, different branch (no new worktree
    # provisioned) — the pattern surfaced in issue #97.
    (
        cd "$wt" &&
        git checkout -q -B fix/something-else &&
        echo z > z && git add z && git commit -qm "different work" &&
        git push -q origin fix/something-else
    ) >/dev/null 2>&1 || { red "  ✗ $name: repurpose setup failed"; FAIL=$((FAIL + 1)); return; }

    # Fake `gh`: only fix/something-else (the ACTUAL branch) has a
    # finalized PR. fix/issue-42 (the dirname-derived branch) has none —
    # mirrors the real scenario where the original PR's branch is long
    # gone from origin.
    local fakebin="$tmproot/fakebin"
    mkdir -p "$fakebin"
    cat > "$fakebin/gh" <<'FAKEGH'
#!/usr/bin/env bash
if [ "$1" = "pr" ] && [ "$2" = "list" ]; then
    printf 'fix/something-else\tMERGED\n'
    exit 0
fi
exit 1
FAKEGH
    chmod +x "$fakebin/gh"

    local out rc
    out="$(PATH="$fakebin:$PATH" "$LLM_SWARM_DIR/scripts/reap-orphan-worktrees.sh" \
            --dry-run --min-age-days 0 --project "$project" 2>&1)" && rc=0 || rc=$?

    if [ "$rc" -ne 0 ]; then
        red "  ✗ $name: script exited $rc"
        echo "$out"
        FAIL=$((FAIL + 1))
        return
    fi
    if ! echo "$out" | grep -q "wt-issue-42.*reap"; then
        red "  ✗ $name: expected wt-issue-42 to be a reap candidate (checked wrong branch?)"
        echo "$out"
        FAIL=$((FAIL + 1))
        return
    fi
    if ! echo "$out" | grep -q "fix/something-else"; then
        red "  ✗ $name: reap reasoning didn't reference the actual checked-out branch"
        echo "$out"
        FAIL=$((FAIL + 1))
        return
    fi

    green "  ✓ $name: Passed"
    PASS=$((PASS + 1))
}
test_repurposed_worktree_reap

# --- Functional: dangling git registration reap (issue #225) ----------------
#
# After a Docker daemon restart (#217), a worktree directory can survive
# while its `.git` file's link back to the main repo's `.git/worktrees/<name>`
# administrative area is gone — every git command run INSIDE the worktree
# then fails with exit 128 (verified directly: both `git status --porcelain`
# and `git rev-parse --git-dir` do). Before this fix, reap-orphan-worktrees.sh
# had no branch for this — the clean-tree check and branch lookup would just
# misbehave/skip it forever. Reproduces the corruption by removing the main
# repo's admin dir for the worktree, then asserts the script reaps it by
# rm -rf'ing the worktree dir plus its own (already-gone) admin dir (not
# kill-worktree.sh's `git worktree remove`, which also needs a working
# registration) once the dirname-derived branch's PR is finalized.
test_dangling_registration_reap() {
    local name="dangling git registration reap"
    echo "Checking $name..."

    local tmproot
    tmproot="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '$tmproot'" RETURN

    local project="$tmproot/project"
    local wt="$tmproot/wt-issue-747"

    git -c init.defaultBranch=main init -q "$project" || { red "  ✗ $name: init failed"; FAIL=$((FAIL + 1)); return; }
    (
        cd "$project" &&
        git config user.email test@example.com &&
        git config user.name "Test" &&
        echo x > x && git add x && git commit -qm initial
    ) >/dev/null 2>&1 || { red "  ✗ $name: initial commit failed"; FAIL=$((FAIL + 1)); return; }

    git -C "$project" worktree add -q -b fix/issue-747 "$wt" >/dev/null 2>&1 \
        || { red "  ✗ $name: worktree add failed"; FAIL=$((FAIL + 1)); return; }

    # Corrupt the registration by removing the main repo's administrative
    # area for this worktree — confirmed to reproduce the exact #217 symptom
    # (git -C "$wt" <anything> exits 128).
    rm -rf "$project/.git/worktrees/wt-issue-747"
    if git -C "$wt" rev-parse --git-dir >/dev/null 2>&1; then
        red "  ✗ $name: fixture setup didn't actually corrupt the registration"
        FAIL=$((FAIL + 1))
        return
    fi

    # Fake `gh`: fix/issue-747's PR is MERGED (finalized) — reap-eligible.
    local fakebin="$tmproot/fakebin"
    mkdir -p "$fakebin"
    cat > "$fakebin/gh" <<'FAKEGH'
#!/usr/bin/env bash
if [ "$1" = "pr" ] && [ "$2" = "list" ]; then
    printf 'fix/issue-747\tMERGED\n'
    exit 0
fi
exit 1
FAKEGH
    chmod +x "$fakebin/gh"

    # Dry-run first: must flag it as a reap candidate without touching it.
    local out rc
    out="$(PATH="$fakebin:$PATH" "$LLM_SWARM_DIR/scripts/reap-orphan-worktrees.sh" \
            --dry-run --min-age-days 0 --project "$project" 2>&1)" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ]; then
        red "  ✗ $name: dry-run exited $rc"
        echo "$out"
        FAIL=$((FAIL + 1))
        return
    fi
    if ! echo "$out" | grep -q "wt-issue-747.*dangling.*reap"; then
        red "  ✗ $name: expected wt-issue-747 flagged as a dangling-registration reap candidate"
        echo "$out"
        FAIL=$((FAIL + 1))
        return
    fi
    [ -d "$wt" ] || { red "  ✗ $name: dry-run must not remove anything"; FAIL=$((FAIL + 1)); return; }

    # Real run: must actually remove the directory + local branch without
    # going anywhere near kill-worktree.sh's git-worktree-remove path.
    out="$(PATH="$fakebin:$PATH" "$LLM_SWARM_DIR/scripts/reap-orphan-worktrees.sh" \
            --yes --min-age-days 0 --project "$project" 2>&1)" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ]; then
        red "  ✗ $name: real run exited $rc"
        echo "$out"
        FAIL=$((FAIL + 1))
        return
    fi
    if [ -d "$wt" ]; then
        red "  ✗ $name: dangling worktree directory was not removed"
        echo "$out"
        FAIL=$((FAIL + 1))
        return
    fi
    if git -C "$project" show-ref --verify --quiet refs/heads/fix/issue-747; then
        red "  ✗ $name: local branch fix/issue-747 was not deleted"
        FAIL=$((FAIL + 1))
        return
    fi

    # issue #439 self-review: reap_dangling's rm -rf bypasses
    # kill-worktree.sh entirely, so it must log its own reap.worktree event
    # or coordinator-watch.sh's worktree_vanish_sweep_pass would flag every
    # dangling-worktree reap as an unblessed removal.
    if ! grep -qE 'reap\.worktree.*issue=747' "$project/.swarm/events.log" 2>/dev/null; then
        red "  ✗ $name: expected a reap.worktree event logged for issue 747"
        cat "$project/.swarm/events.log" 2>/dev/null
        FAIL=$((FAIL + 1))
        return
    fi

    green "  ✓ $name: Passed"
    PASS=$((PASS + 1))
}
test_dangling_registration_reap

# --- Functional: dangling-worktree reap leaves sibling worktrees alone ------
#
# issue #328: three fand-app incidents (2026-09-01) traced live workers'
# `.git/worktrees/<name>` admin dirs disappearing mid-task — with no other
# logged cause — to reap_dangling()'s old cleanup step, a bare
# `git worktree prune`. That call scans and can remove EVERY worktree's
# admin dir in the registry, not just the one being reaped, so it was
# racing concurrent git activity in unrelated, still-active worktrees. The
# fix replaced it with a targeted `rm -rf` of exactly the dangling
# worktree's own admin dir (see reap_dangling's issue #328 comment). This
# test reaps one dangling worktree (wt-issue-747, PR merged) alongside a
# second, healthy, still-active-PR worktree (wt-issue-800) and asserts the
# healthy one's registration survives completely intact.
test_dangling_reap_ignores_sibling_worktree() {
    local name="dangling reap leaves sibling worktree's registration alone"
    echo "Checking $name..."

    local tmproot
    tmproot="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '$tmproot'" RETURN

    local project="$tmproot/project"
    local wt747="$tmproot/wt-issue-747"
    local wt800="$tmproot/wt-issue-800"

    git -c init.defaultBranch=main init -q "$project" || { red "  ✗ $name: init failed"; FAIL=$((FAIL + 1)); return; }
    (
        cd "$project" &&
        git config user.email test@example.com &&
        git config user.name "Test" &&
        echo x > x && git add x && git commit -qm initial
    ) >/dev/null 2>&1 || { red "  ✗ $name: initial commit failed"; FAIL=$((FAIL + 1)); return; }

    git -C "$project" worktree add -q -b fix/issue-747 "$wt747" >/dev/null 2>&1 \
        || { red "  ✗ $name: worktree add (747) failed"; FAIL=$((FAIL + 1)); return; }
    git -C "$project" worktree add -q -b fix/issue-800 "$wt800" >/dev/null 2>&1 \
        || { red "  ✗ $name: worktree add (800) failed"; FAIL=$((FAIL + 1)); return; }

    # Corrupt only 747's registration — 800 stays a normal, healthy,
    # currently-checked-out worktree, standing in for a live worker.
    rm -rf "$project/.git/worktrees/wt-issue-747"
    if git -C "$wt747" rev-parse --git-dir >/dev/null 2>&1; then
        red "  ✗ $name: fixture setup didn't actually corrupt 747's registration"
        FAIL=$((FAIL + 1))
        return
    fi
    if ! git -C "$wt800" rev-parse --git-dir >/dev/null 2>&1; then
        red "  ✗ $name: fixture setup broke 800's registration too (bad fixture)"
        FAIL=$((FAIL + 1))
        return
    fi

    # Fake `gh`: 747's PR is MERGED (reap-eligible); 800's is OPEN (must be
    # left alone — the live-worker stand-in).
    local fakebin="$tmproot/fakebin"
    mkdir -p "$fakebin"
    cat > "$fakebin/gh" <<'FAKEGH'
#!/usr/bin/env bash
if [ "$1" = "pr" ] && [ "$2" = "list" ]; then
    printf 'fix/issue-747\tMERGED\n'
    printf 'fix/issue-800\tOPEN\n'
    exit 0
fi
exit 1
FAKEGH
    chmod +x "$fakebin/gh"

    local out rc
    out="$(PATH="$fakebin:$PATH" "$LLM_SWARM_DIR/scripts/reap-orphan-worktrees.sh" \
            --yes --min-age-days 0 --project "$project" 2>&1)" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ]; then
        red "  ✗ $name: real run exited $rc"
        echo "$out"
        FAIL=$((FAIL + 1))
        return
    fi
    if [ -d "$wt747" ]; then
        red "  ✗ $name: dangling worktree 747 was not removed"
        echo "$out"
        FAIL=$((FAIL + 1))
        return
    fi

    # The actual regression check: 800's admin dir and working tree must be
    # completely untouched by 747's reap.
    if [ ! -d "$wt800" ]; then
        red "  ✗ $name: sibling worktree 800's directory was removed (should be untouched)"
        echo "$out"
        FAIL=$((FAIL + 1))
        return
    fi
    if ! git -C "$wt800" rev-parse --git-dir >/dev/null 2>&1; then
        red "  ✗ $name: sibling worktree 800's git registration was corrupted by 747's reap"
        echo "$out"
        FAIL=$((FAIL + 1))
        return
    fi
    if ! git -C "$project" worktree list | grep -q "$wt800"; then
        red "  ✗ $name: sibling worktree 800 no longer listed in git worktree list"
        FAIL=$((FAIL + 1))
        return
    fi

    green "  ✓ $name: Passed"
    PASS=$((PASS + 1))
}
test_dangling_reap_ignores_sibling_worktree

# --- Functional: husk folders with no .git (issue #632) ---------------------
#
# After a reap, a build still shutting down (Gradle daemon, Kotlin compiler)
# can write one more file into the old path, re-creating a wt-issue-N folder
# with no .git. These used to be skipped forever. A husk is removed only
# when it has no .git, isn't in `git worktree list`, holds only allowlisted
# build/runtime leftovers, has been quiet REAP_HUSK_QUIET_MINUTES, and has no
# live iss-N window or swarm-*-iss-N container. Fixtures:
#   wt-issue-20  build/ + .gradle/ only, old          → removed
#   wt-issue-21  build/ + src/ (not allowlisted), old  → kept
#   wt-issue-22  .gradle/ only, modified just now      → kept
#   wt-issue-23  build/ only, old, live iss-23 window  → kept
#   wt-issue-24  build/ only, old, running container   → kept
#   wt-issue-11  registered worktree (its .git removed, only build/ left)
#                — still in `git worktree list`         → kept
# tmux/docker/gh are PATH stubs, so no real session or container is queried.
test_husk_reap() {
    local name="husk folder reap"
    echo "Checking $name..."

    local tmproot
    tmproot="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '$tmproot'" RETURN

    local project="$tmproot/project"
    git -c init.defaultBranch=main init -q "$project" || { red "  ✗ $name: init failed"; FAIL=$((FAIL + 1)); return; }
    (
        cd "$project" &&
        git config user.email test@example.com &&
        git config user.name "Test" &&
        echo x > x && git add x && git commit -qm initial
    ) >/dev/null 2>&1 || { red "  ✗ $name: initial commit failed"; FAIL=$((FAIL + 1)); return; }

    git -C "$project" worktree add -q -b fix/issue-11 "$tmproot/wt-issue-11" >/dev/null 2>&1 \
        || { red "  ✗ $name: worktree add failed"; FAIL=$((FAIL + 1)); return; }
    rm -rf "$tmproot/wt-issue-11/.git" "$tmproot/wt-issue-11/x"
    mkdir -p "$tmproot/wt-issue-11/build"

    mkdir -p "$tmproot/wt-issue-20/build/kotlin" "$tmproot/wt-issue-20/.gradle/9.7.0"
    echo gc > "$tmproot/wt-issue-20/.gradle/9.7.0/gc.properties"
    mkdir -p "$tmproot/wt-issue-21/build" "$tmproot/wt-issue-21/src"
    echo 'fun main() {}' > "$tmproot/wt-issue-21/src/Main.kt"
    mkdir -p "$tmproot/wt-issue-22/.gradle"
    mkdir -p "$tmproot/wt-issue-23/build"
    mkdir -p "$tmproot/wt-issue-24/build"
    local d
    for d in 11 20 21 23 24; do
        find "$tmproot/wt-issue-$d" -exec touch -d '2 hours ago' {} +
    done
    echo fresh > "$tmproot/wt-issue-22/.gradle/gc.properties"
    # Pin 22 inside the quiet window (1 min old vs the 30m threshold) instead of
    # relying on "just created" (issue #1002).
    find "$tmproot/wt-issue-22" -exec touch -d "1 minute ago" {} +

    local fakebin="$tmproot/fakebin"
    mkdir -p "$fakebin"
    cat > "$fakebin/gh" <<'FAKEGH'
#!/usr/bin/env bash
[ "$1" = "pr" ] && [ "$2" = "list" ] && exit 0
exit 1
FAKEGH
    cat > "$fakebin/tmux" <<'FAKETMUX'
#!/usr/bin/env bash
[ "$1" = "list-windows" ] && { echo iss-23; exit 0; }
exit 1
FAKETMUX
    cat > "$fakebin/docker" <<'FAKEDOCKER'
#!/usr/bin/env bash
[ "$1" = "ps" ] && { echo swarm-llm-project-iss-24; exit 0; }
exit 1
FAKEDOCKER
    chmod +x "$fakebin/gh" "$fakebin/tmux" "$fakebin/docker"

    # Pin the husk knobs so an inherited operator/CI environment cannot change the
    # window or allowlist these fixtures were built against (issue #1002).
    export REAP_HUSK_QUIET_MINUTES=30
    export REAP_HUSK_ALLOWLIST=".gradle build .kotlin out .swarm node_modules"

    local out rc
    out="$(PATH="$fakebin:$PATH" "$LLM_SWARM_DIR/scripts/reap-orphan-worktrees.sh" \
            --dry-run --project "$project" 2>&1)" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ]; then
        red "  ✗ $name: dry-run exited $rc"; echo "$out"; FAIL=$((FAIL + 1)); return
    fi
    if ! grep -q "wt-issue-20 .*remove husk" <<<"$out"; then
        red "  ✗ $name: dry-run did not flag wt-issue-20 as a husk"; echo "$out"; FAIL=$((FAIL + 1)); return
    fi
    for d in 11 20 21 22 23 24; do
        [ -d "$tmproot/wt-issue-$d" ] || { red "  ✗ $name: dry-run removed wt-issue-$d"; FAIL=$((FAIL + 1)); return; }
    done

    out="$(PATH="$fakebin:$PATH" "$LLM_SWARM_DIR/scripts/reap-orphan-worktrees.sh" \
            --pr-finalized --yes --project "$project" 2>&1)" && rc=0 || rc=$?
    if [ "$rc" -ne 0 ]; then
        red "  ✗ $name: real run exited $rc"; echo "$out"; FAIL=$((FAIL + 1)); return
    fi
    if [ -d "$tmproot/wt-issue-20" ]; then
        red "  ✗ $name: husk wt-issue-20 was not removed"; echo "$out"; FAIL=$((FAIL + 1)); return
    fi
    local want
    for want in "11:listed in git worktree list" "21:non-allowlisted src" "22:modified within 30m" \
                "23:live tmux window iss-23" "24:running swarm-\*-iss-24 container"; do
        d="${want%%:*}"
        if [ ! -d "$tmproot/wt-issue-$d" ]; then
            red "  ✗ $name: wt-issue-$d was removed (expected kept: ${want#*:})"; echo "$out"; FAIL=$((FAIL + 1)); return
        fi
        if ! grep -q "wt-issue-$d .*${want#*:}.*skip" <<<"$out"; then
            red "  ✗ $name: wt-issue-$d kept without the expected reason (${want#*:})"; echo "$out"; FAIL=$((FAIL + 1)); return
        fi
    done
    if ! grep -qE 'reap\.husk +issue=20 dir=.*wt-issue-20 bytes=[0-9]+' "$project/.swarm/events.log" 2>/dev/null; then
        red "  ✗ $name: expected a reap.husk event for issue 20"
        cat "$project/.swarm/events.log" 2>/dev/null
        FAIL=$((FAIL + 1)); return
    fi
    if grep -qE 'reap\.husk +issue=(11|21|22|23|24) ' "$project/.swarm/events.log"; then
        red "  ✗ $name: reap.husk logged for a kept folder"; FAIL=$((FAIL + 1)); return
    fi

    green "  ✓ $name: Passed"
    PASS=$((PASS + 1))
}
test_husk_reap

# issue #1005: a worktree dir reached through a symlinked parent was listed
# twice by swarm_own_worktree_dirs (git's registry spelling + the glob's), so
# the watcher raised two inbox items per outbox note. One worktree must list
# exactly once, under its canonical path.
test_own_worktree_dirs_symlinked_parent() {
    local name="own-worktree-dirs: symlinked parent lists each worktree once"
    echo "Checking $name..."
    local t proj out n
    t="$(mktemp -d)"
    mkdir -p "$t/parent" "$t/store/proj-worktrees"
    proj="$t/parent/proj"
    git init -q "$proj"
    git -C "$proj" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
    # Production shape: <parent>/proj-worktrees is a symlink to another disk.
    ln -s "$t/store/proj-worktrees" "$t/parent/proj-worktrees"
    git -C "$proj" worktree add -q "$t/parent/proj-worktrees/wt-issue-5" -b wt5 2>/dev/null
    out="$(bash -c 'source "$1"; swarm_own_worktree_dirs "$2"' _ "$PWD/scripts/_load-env.sh" "$proj")"
    n="$(printf '%s\n' "$out" | grep -c 'wt-issue-5$' || true)"
    if [ "$n" != "1" ] || [ "$out" != "$(cd "$t/store/proj-worktrees/wt-issue-5" && pwd -P)" ]; then
        red "  ✗ $name: got: $out"; FAIL=$((FAIL + 1)); rm -rf "$t"; return
    fi
    green "  ✓ $name: Passed"
    PASS=$((PASS + 1))
    rm -rf "$t"
}
test_own_worktree_dirs_symlinked_parent

echo ""
echo "Summary: $PASS passed, $FAIL failed."
[[ $FAIL -eq 0 ]] && exit 0 || exit 1
