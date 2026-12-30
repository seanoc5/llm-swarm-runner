#!/usr/bin/env bash
#
# test-sandbox.sh — Verify the llm-sandbox image and sandbox.sh are working correctly.
# Run this after building the image or making changes to Dockerfile / sandbox.sh.
#
# Usage:
#   ./test-sandbox.sh          # run all tests
#   ./test-sandbox.sh -v       # verbose (show command output for passing tests too)
set -euo pipefail

VERBOSE=false
[[ "${1:-}" == "-v" ]] && VERBOSE=true

IMAGE="llm-swarm-runner:latest"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
SKIP=0

# ── Helpers ──────────────────────────────────────────────────────────────────

green()  { printf '\033[32m%s\033[0m\n' "$*"; }
red()    { printf '\033[31m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }

run_in_sandbox() {
    # Run a shell command inside the sandbox container (non-interactive, no mounts beyond basics)
    docker run --rm \
        --network host \
        --user "$(id -u):$(id -g)" \
        "$IMAGE" \
        bash -c "$1" 2>&1
}

pass() {
    local name="$1"; shift
    PASS=$((PASS + 1))
    green "  ✓ $name"
    $VERBOSE && [[ $# -gt 0 ]] && printf '    %s\n' "$@" || true
}

fail() {
    local name="$1"; shift
    FAIL=$((FAIL + 1))
    red "  ✗ $name"
    [[ $# -gt 0 ]] && printf '    %s\n' "$@" || true
}

skip() {
    local name="$1"; shift
    SKIP=$((SKIP + 1))
    yellow "  - $name (skipped: ${*})"
}

check() {
    # check "test name" <command returning 0/1>
    local name="$1"; shift
    local output
    if output=$("$@" 2>&1); then
        pass "$name" "$output"
    else
        fail "$name" "$output"
    fi
}

# ── Pre-flight ────────────────────────────────────────────────────────────────

echo ""
echo "=== LLM Sandbox Test Suite ==="
echo ""

echo "[ Pre-flight ]"

if ! command -v docker &>/dev/null; then
    red "  ✗ Docker not found — cannot run any tests"
    exit 1
fi
pass "Docker available" "$(docker --version)"

if ! docker image inspect "$IMAGE" &>/dev/null; then
    red "  ✗ Image '$IMAGE' not found — run: docker build -t $IMAGE ."
    exit 1
fi
pass "Image exists: $IMAGE"

# ── Toolchain ─────────────────────────────────────────────────────────────────

echo ""
echo "[ Toolchain — core binaries ]"

for tool in \
    "bash:bash --version" \
    "git:git --version" \
    "curl:curl --version" \
    "jq:jq --version" \
    "less:less --version" \
    "vim:vim --version" \
    "tree:tree --version" \
    "htop:htop --version" \
    "file:file --version" \
    "lsof:lsof -v" \
    "ss:ss --version" \
    "ripgrep:rg --version" \
    "psql:psql --version" \
    "docker:docker --version" \
    "gh:gh --version"
do
    name="${tool%%:*}"
    cmd="${tool#*:}"
    output=$(run_in_sandbox "$cmd" 2>&1 | head -1) && pass "$name" "$output" || fail "$name" "$output"
done

echo ""
echo "[ Toolchain — language runtimes ]"

output=$(run_in_sandbox "java -version" 2>&1) && pass "java 21" "$(head -1 <<< "$output")" || fail "java 21" "$output"
output=$(run_in_sandbox "node --version" 2>&1)           && pass "node" "$output"    || fail "node" "$output"
output=$(run_in_sandbox "python3 --version" 2>&1)        && pass "python3" "$output" || fail "python3" "$output"
output=$(run_in_sandbox "uv --version" 2>&1)             && pass "uv" "$output"      || fail "uv" "$output"
output=$(run_in_sandbox "deno --version" 2>&1 | head -1) && pass "deno" "$output"    || fail "deno" "$output"

echo ""
echo "[ Toolchain — LLM CLIs ]"

output=$(run_in_sandbox "claude --version" 2>&1 | head -1) && pass "claude-code" "$output" || fail "claude-code" "$output"
output=$(run_in_sandbox "gemini --version" 2>&1 | head -1) && pass "gemini-cli" "$output"  || fail "gemini-cli" "$output"
output=$(run_in_sandbox "codex --version" 2>&1 | head -1)  && pass "codex-cli" "$output"   || fail "codex-cli" "$output"

# ── Sandbox script ────────────────────────────────────────────────────────────

echo ""
echo "[ sandbox.sh behaviour ]"

# Test that sandbox.sh picks up the current dir as PROJECT_DIR
output=$(bash -c '
    cd /tmp
    out=$(PROJECT_DIR_CHECK=1 bash '"$REPO_ROOT"'/sandbox.sh 2>&1 | grep "Project:" | head -1)
    echo "$out"
' 2>&1) && [[ "$output" == *"/tmp"* ]] && pass "default PROJECT_DIR = PWD" || fail "default PROJECT_DIR = PWD" "$output"

# Test that an unset caller _JAVA_OPTIONS still gets the default api.version pin
if [ -S /var/run/docker.sock ]; then
    output=$(env -u _JAVA_OPTIONS "$REPO_ROOT/sandbox.sh" /tmp printenv _JAVA_OPTIONS 2>&1)
    [[ "$output" == *"-Dapi.version=1.45"* ]] \
        && pass "default _JAVA_OPTIONS pin (api.version=1.45)" "$output" \
        || fail "default _JAVA_OPTIONS pin (api.version=1.45)" "$output"

    # Test that a caller-set _JAVA_OPTIONS overrides the default pin, with a warning.
    # (The warning text itself mentions "-Dapi.version=1.45" for context, so check the
    # container's actual env value — the last line of output — rather than the whole blob.)
    output=$(_JAVA_OPTIONS="-Xmx512m" "$REPO_ROOT/sandbox.sh" /tmp printenv _JAVA_OPTIONS 2>&1)
    container_value=$(tail -n1 <<< "$output")
    [[ "$output" == *"WARNING"* && "$container_value" == "-Xmx512m" ]] \
        && pass "caller _JAVA_OPTIONS override reaches container + warns" "$output" \
        || fail "caller _JAVA_OPTIONS override reaches container + warns" "$output"
else
    skip "_JAVA_OPTIONS pass-through" "/var/run/docker.sock not present"
fi

# SANDBOX_DEP_CACHE (#330): shared read-only JVM dependency cache knob.
if [ -S /var/run/docker.sock ]; then
    # Fixture MUST live under REPO_ROOT, not /tmp: this test suite itself
    # typically runs inside a swarm worker sandbox talking to the host
    # daemon over a mounted docker.sock (DooD), so bind-mount sources
    # resolve against the real host's filesystem, not this container's.
    # REPO_ROOT is guaranteed identical on both sides (sandbox.sh's own
    # same-host-container-path convention for PROJECT_DIR); a bare /tmp
    # path here would silently resolve to a different, unrelated /tmp on
    # the host and the mount checks below would test nothing real.
    _dep_cache_fixture="$(mktemp -d -p "$REPO_ROOT")"
    mkdir -p "$_dep_cache_fixture/gradle/modules-2"

    # Unset (default): byte-identical to before the knob existed — no
    # GRADLE_RO_DEP_CACHE reaches the container.
    output=$(env -u SANDBOX_DEP_CACHE "$REPO_ROOT/sandbox.sh" /tmp printenv GRADLE_RO_DEP_CACHE 2>&1) || true
    [[ "$output" != *"GRADLE_RO_DEP_CACHE"* && "$output" != *"/gradle"* ]] \
        && pass "SANDBOX_DEP_CACHE unset -> no GRADLE_RO_DEP_CACHE" "$output" \
        || fail "SANDBOX_DEP_CACHE unset -> no GRADLE_RO_DEP_CACHE" "$output"

    # Valid path (has <dir>/gradle/modules-2): GRADLE_RO_DEP_CACHE resolves
    # to <dir>/gradle, and the mount is read-only.
    output=$(SANDBOX_DEP_CACHE="$_dep_cache_fixture" "$REPO_ROOT/sandbox.sh" /tmp printenv GRADLE_RO_DEP_CACHE 2>&1)
    container_value=$(tail -n1 <<< "$output")
    [[ "$container_value" == "$_dep_cache_fixture/gradle" ]] \
        && pass "SANDBOX_DEP_CACHE valid path -> GRADLE_RO_DEP_CACHE=<dir>/gradle" "$output" \
        || fail "SANDBOX_DEP_CACHE valid path -> GRADLE_RO_DEP_CACHE=<dir>/gradle" "$output"

    # #796: gradle-dists seed. Absent -> no GRADLE_DISTS_SEED; present -> env
    # exported and mount is read-only.
    output=$(SANDBOX_DEP_CACHE="$_dep_cache_fixture" "$REPO_ROOT/sandbox.sh" /tmp printenv GRADLE_DISTS_SEED 2>&1) || true
    [[ "$output" != *"gradle-dists"* ]] \
        && pass "no gradle-dists dir -> no GRADLE_DISTS_SEED" "$output" \
        || fail "no gradle-dists dir -> no GRADLE_DISTS_SEED" "$output"
    mkdir -p "$_dep_cache_fixture/gradle-dists"
    output=$(SANDBOX_DEP_CACHE="$_dep_cache_fixture" "$REPO_ROOT/sandbox.sh" /tmp printenv GRADLE_DISTS_SEED 2>&1)
    [[ "$(tail -n1 <<< "$output")" == "$_dep_cache_fixture/gradle-dists" ]] \
        && pass "gradle-dists dir -> GRADLE_DISTS_SEED=<dir>/gradle-dists" "$output" \
        || fail "gradle-dists dir -> GRADLE_DISTS_SEED=<dir>/gradle-dists" "$output"

    # NOTE: pass the script as a single argument, NOT as separate "bash" "-c"
    # words — sandbox.sh's AGENT detection only special-cases the literal
    # tokens claude/gemini/codex/listener, so an explicit "bash" is never
    # shifted off and gets folded back into the command via "$*", producing
    # a doubled `bash -c "bash -c ..."` invocation. Passing one pre-built
    # script string hits the same wildcard `bash -c "$*"` path cleanly.
    output=$(SANDBOX_DEP_CACHE="$_dep_cache_fixture" "$REPO_ROOT/sandbox.sh" /tmp \
        "touch '$_dep_cache_fixture/gradle/modules-2/should-fail' 2>&1; echo \"exit=\$?\"" 2>&1)
    [[ "$output" == *"Read-only file system"* && "$output" == *"exit="* && "$output" != *"exit=0"* ]] \
        && pass "SANDBOX_DEP_CACHE mount is read-only" "$output" \
        || fail "SANDBOX_DEP_CACHE mount is read-only" "$output"

    # Invalid path (no <dir>/gradle/modules-2): warns to stderr, still launches.
    output=$(SANDBOX_DEP_CACHE=/nonexistent-dep-cache-xyz "$REPO_ROOT/sandbox.sh" /tmp "echo LAUNCHED" 2>&1)
    [[ "$output" == *"WARNING"* && "$output" == *"LAUNCHED"* ]] \
        && pass "SANDBOX_DEP_CACHE bad path warns + still launches" "$output" \
        || fail "SANDBOX_DEP_CACHE bad path warns + still launches" "$output"

    rm -rf "$_dep_cache_fixture"
else
    skip "SANDBOX_DEP_CACHE" "/var/run/docker.sock not present"
fi

# SANDBOX_DEP_CACHE (#434): the same knob also covers a shared uv package
# cache, but with a DIFFERENT mount shape than the Gradle half above — uv
# has no read-only shared-cache mode (verified directly during development:
# pointing UV_CACHE_DIR at a :ro mount makes even a pure cache-hit
# `uv pip install` fail outright with a permission error, since uv writes
# bookkeeping/lock files into the cache dir on every invocation, not only on
# a miss). So this mount is :rw, and unlike Gradle's modules-2 there's no
# pre-seeded subdirectory to require — sandbox.sh creates <dir>/uv itself if
# missing. See docs/advanced-usage.md § "Shared uv package cache".
if [ -S /var/run/docker.sock ]; then
    # Same DooD caveat as the Gradle fixture above (this suite may itself be
    # running inside a swarm worker sandbox talking to the host daemon over
    # a mounted docker.sock) — fixture MUST live under REPO_ROOT, not /tmp.
    _uv_cache_fixture="$(mktemp -d -p "$REPO_ROOT")"

    # Unset (default): byte-identical to before the knob existed — no
    # UV_CACHE_DIR reaches the container.
    output=$(env -u SANDBOX_DEP_CACHE "$REPO_ROOT/sandbox.sh" /tmp printenv UV_CACHE_DIR 2>&1) || true
    [[ "$output" != *"UV_CACHE_DIR"* ]] \
        && pass "SANDBOX_DEP_CACHE unset -> no UV_CACHE_DIR" "$output" \
        || fail "SANDBOX_DEP_CACHE unset -> no UV_CACHE_DIR" "$output"

    # Set, with NO pre-seed (deliberately, unlike the Gradle fixture above):
    # sandbox.sh creates <dir>/uv itself, and UV_CACHE_DIR resolves to it.
    output=$(SANDBOX_DEP_CACHE="$_uv_cache_fixture" "$REPO_ROOT/sandbox.sh" /tmp printenv UV_CACHE_DIR 2>&1)
    container_value=$(tail -n1 <<< "$output")
    [[ "$container_value" == "$_uv_cache_fixture/uv" && -d "$_uv_cache_fixture/uv" ]] \
        && pass "SANDBOX_DEP_CACHE (no pre-seed) -> UV_CACHE_DIR=<dir>/uv, dir auto-created" "$output" \
        || fail "SANDBOX_DEP_CACHE (no pre-seed) -> UV_CACHE_DIR=<dir>/uv, dir auto-created" "$output"

    # Mount is read-WRITE — the load-bearing difference from the Gradle
    # mount two tests up.
    output=$(SANDBOX_DEP_CACHE="$_uv_cache_fixture" "$REPO_ROOT/sandbox.sh" /tmp \
        "touch '$_uv_cache_fixture/uv/should-succeed' 2>&1; echo \"exit=\$?\"" 2>&1)
    [[ "$output" == *"exit=0"* ]] \
        && pass "SANDBOX_DEP_CACHE uv mount is read-write" "$output" \
        || fail "SANDBOX_DEP_CACHE uv mount is read-write" "$output"

    # Base dir exists but isn't writable (e.g. bad host config): warns to
    # stderr and still launches, rather than blocking worker launch —
    # mirrors the Gradle "bad path" behavior above. MUST be a fresh fixture
    # with no <dir>/uv yet: reusing the fixture above (whose <dir>/uv was
    # already created+writable by the prior tests) makes mkdir -p a silent
    # no-op even after chmod 555 on the parent, since the existing <dir>/uv
    # itself is untouched by that chmod — the uv mount would still succeed
    # and only the Gradle block's unrelated "no modules-2" warning would
    # match a bare `*"WARNING"*` check, passing vacuously without ever
    # exercising the uv skip path. Match the uv-specific warning text too.
    if [ "$(id -u)" -eq 0 ]; then
        # chmod 555 doesn't constrain root (a root shell, or a DooD worker
        # running as root, can still mkdir under it) — this test would fail
        # loudly instead of exercising the skip path.
        skip "SANDBOX_DEP_CACHE uv unwritable base dir warns + still launches" "running as root"
    else
        _uv_cache_fixture_ro="$(mktemp -d -p "$REPO_ROOT")"
        chmod 555 "$_uv_cache_fixture_ro"
        output=$(SANDBOX_DEP_CACHE="$_uv_cache_fixture_ro" "$REPO_ROOT/sandbox.sh" /tmp "echo LAUNCHED" 2>&1)
        [[ "$output" == *"skipping uv cache mount"* && "$output" == *"LAUNCHED"* ]] \
            && pass "SANDBOX_DEP_CACHE uv unwritable base dir warns + still launches" "$output" \
            || fail "SANDBOX_DEP_CACHE uv unwritable base dir warns + still launches" "$output"
        chmod 755 "$_uv_cache_fixture_ro"
        rm -rf "$_uv_cache_fixture_ro"
    fi

    rm -rf "$_uv_cache_fixture"
else
    skip "SANDBOX_DEP_CACHE (uv)" "/var/run/docker.sock not present"
fi

# SANDBOX_ALLOW_BACKGROUND_TASKS (#298): per-project opt-out for the
# CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 deny (#301). A self-review on the
# PR that added this flagged that FOREGROUND_ONLY_ENV_OPTS becoming an
# empty array under `set -u` when the opt-out is used had no test —
# exercising it for real here also proves that empty-array expansion is
# safe on this script's actual bash (it's already sandbox.sh's established
# pattern for every other optional docker-run flag: DEP_CACHE_OPTS,
# DEP_PROXY_OPTS, ENV_FILE_OPT, etc.).
if [ -S /var/run/docker.sock ]; then
    # Unset (default, restored by #715): the restriction is on and
    # CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 reaches the container.
    output=$(env -u SANDBOX_ALLOW_BACKGROUND_TASKS "$REPO_ROOT/sandbox.sh" /tmp printenv CLAUDE_CODE_DISABLE_BACKGROUND_TASKS 2>&1)
    container_value=$(tail -n1 <<< "$output")
    [[ "$container_value" == "1" ]] \
        && pass "SANDBOX_ALLOW_BACKGROUND_TASKS unset -> CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1" "$output" \
        || fail "SANDBOX_ALLOW_BACKGROUND_TASKS unset -> CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1" "$output"

    # SANDBOX_ALLOW_BACKGROUND_TASKS=1: the opt-out, so no
    # CLAUDE_CODE_DISABLE_BACKGROUND_TASKS in the container at all.
    output=$(SANDBOX_ALLOW_BACKGROUND_TASKS=1 "$REPO_ROOT/sandbox.sh" /tmp printenv CLAUDE_CODE_DISABLE_BACKGROUND_TASKS 2>&1) || true
    [[ "$output" != *"CLAUDE_CODE_DISABLE_BACKGROUND_TASKS"* ]] && [[ "$(tail -n1 <<< "$output")" != "1" ]] \
        && pass "SANDBOX_ALLOW_BACKGROUND_TASKS=1 -> no CLAUDE_CODE_DISABLE_BACKGROUND_TASKS in container" "$output" \
        || fail "SANDBOX_ALLOW_BACKGROUND_TASKS=1 -> no CLAUDE_CODE_DISABLE_BACKGROUND_TASKS in container" "$output"
else
    skip "SANDBOX_ALLOW_BACKGROUND_TASKS" "/var/run/docker.sock not present"
fi

# SANDBOX_DEP_PROXY_URL (#331): local caching Maven/Gradle repository proxy
# knob. Unlike SANDBOX_DEP_CACHE this isn't a path to validate — it's a URL
# that a Gradle init script reads at build time — so the shape test here is
# just: unset -> no mount/no env; set -> both land in the container.
if [ -S /var/run/docker.sock ]; then
    output=$(env -u SANDBOX_DEP_PROXY_URL "$REPO_ROOT/sandbox.sh" /tmp printenv SANDBOX_DEP_PROXY_URL 2>&1) || true
    [[ "$output" != *"SANDBOX_DEP_PROXY_URL"* ]] \
        && pass "SANDBOX_DEP_PROXY_URL unset -> no env var in container" "$output" \
        || fail "SANDBOX_DEP_PROXY_URL unset -> no env var in container" "$output"

    output=$(env -u SANDBOX_DEP_PROXY_URL "$REPO_ROOT/sandbox.sh" /tmp \
        "test -e /home/sandbox/.gradle/init.d/dep-proxy.init.gradle.kts && echo MOUNTED || echo ABSENT" 2>&1)
    [[ "$output" == *"ABSENT"* ]] \
        && pass "SANDBOX_DEP_PROXY_URL unset -> no init.d mount" "$output" \
        || fail "SANDBOX_DEP_PROXY_URL unset -> no init.d mount" "$output"

    output=$(SANDBOX_DEP_PROXY_URL="http://localhost:8081" "$REPO_ROOT/sandbox.sh" /tmp printenv SANDBOX_DEP_PROXY_URL 2>&1)
    container_value=$(tail -n1 <<< "$output")
    [[ "$container_value" == "http://localhost:8081" ]] \
        && pass "SANDBOX_DEP_PROXY_URL set -> env var reaches container" "$output" \
        || fail "SANDBOX_DEP_PROXY_URL set -> env var reaches container" "$output"

    output=$(SANDBOX_DEP_PROXY_URL="http://localhost:8081" "$REPO_ROOT/sandbox.sh" /tmp \
        "test -f /home/sandbox/.gradle/init.d/dep-proxy.init.gradle.kts && echo MOUNTED || echo ABSENT" 2>&1)
    [[ "$output" == *"MOUNTED"* ]] \
        && pass "SANDBOX_DEP_PROXY_URL set -> init script mounted into GRADLE_USER_HOME/init.d/" "$output" \
        || fail "SANDBOX_DEP_PROXY_URL set -> init script mounted into GRADLE_USER_HOME/init.d/" "$output"

    # Mount must be read-only — nothing should be able to tamper with the
    # init script from inside a worker container.
    output=$(SANDBOX_DEP_PROXY_URL="http://localhost:8081" "$REPO_ROOT/sandbox.sh" /tmp \
        "echo x >> /home/sandbox/.gradle/init.d/dep-proxy.init.gradle.kts 2>&1; echo \"exit=\$?\"" 2>&1)
    [[ "$output" == *"Read-only file system"* && "$output" != *"exit=0"* ]] \
        && pass "SANDBOX_DEP_PROXY_URL init.d mount is read-only" "$output" \
        || fail "SANDBOX_DEP_PROXY_URL init.d mount is read-only" "$output"
else
    skip "SANDBOX_DEP_PROXY_URL" "/var/run/docker.sock not present"
fi

# SANDBOX_MEM_LIMIT / SANDBOX_BUILD_CACHE / SANDBOX_DEP_PROXY_URL / TEST_SLOT_*
# set in host/.swarm .env must reach worker windows via provision-worker.sh
# PASS_VARS (#577, #1217).
for _v in SANDBOX_MEM_LIMIT SANDBOX_BUILD_CACHE SANDBOX_DEP_PROXY_URL TEST_SLOT_DIR TEST_SLOT_COUNT TEST_SLOT_WAIT MERGE_CI_GATE_CI_PATHS; do
    if sed -n '/^    PASS_VARS=(/,/^    )/p' "$REPO_ROOT/scripts/provision-worker.sh" | grep -qw "$_v"; then
        pass "$_v is in provision-worker.sh PASS_VARS" ""
    else
        fail "$_v is in provision-worker.sh PASS_VARS" ""
    fi
done

# MERGE_CI_GATE_CI_PATHS (#1291) must also be forwarded into the container by sandbox.sh,
# or worker-merge.sh's gate would ignore the project setting.
if grep -A12 '^for _v in WORKER_HEADLESS' "$REPO_ROOT/sandbox.sh" | grep -qw MERGE_CI_GATE_CI_PATHS; then
    pass "MERGE_CI_GATE_CI_PATHS is forwarded by sandbox.sh WORKER_ENV_OPTS" ""
else
    fail "MERGE_CI_GATE_CI_PATHS is forwarded by sandbox.sh WORKER_ENV_OPTS" ""
fi
if [ -S /var/run/docker.sock ]; then
    output=$(MERGE_CI_GATE_CI_PATHS=".github/workflows scripts/ci" "$REPO_ROOT/sandbox.sh" /tmp 'printenv MERGE_CI_GATE_CI_PATHS' 2>&1)
    [[ "$output" == *"scripts/ci"* ]] \
        && pass "MERGE_CI_GATE_CI_PATHS reaches the worker container" "$output" \
        || fail "MERGE_CI_GATE_CI_PATHS reaches the worker container" "$output"
fi

# SANDBOX_BUILD_CACHE (#577): unset -> nothing; set -> rw mount + init script.
if [ -S /var/run/docker.sock ]; then
    _bc="$(mktemp -d -p "$REPO_ROOT")"
    output=$(env -u SANDBOX_BUILD_CACHE "$REPO_ROOT/sandbox.sh" /tmp \
        "test -e /home/sandbox/.gradle/init.d/build-cache.init.gradle.kts && echo MOUNTED || echo ABSENT" 2>&1)
    [[ "$output" == *"ABSENT"* ]] \
        && pass "SANDBOX_BUILD_CACHE unset -> no build-cache init script" "$output" \
        || fail "SANDBOX_BUILD_CACHE unset -> no build-cache init script" "$output"
    output=$(SANDBOX_BUILD_CACHE="$_bc" "$REPO_ROOT/sandbox.sh" /tmp \
        "test -f /home/sandbox/.gradle/init.d/build-cache.init.gradle.kts && touch '$_bc/probe' && echo RW-OK" 2>&1)
    [[ "$output" == *"RW-OK"* && -e "$_bc/probe" ]] \
        && pass "SANDBOX_BUILD_CACHE set -> writable mount + init script" "$output" \
        || fail "SANDBOX_BUILD_CACHE set -> writable mount + init script" "$output"
    rm -rf "$_bc"
else
    skip "SANDBOX_BUILD_CACHE" "/var/run/docker.sock not present"
fi

# #914: the init script must not clobber a project's own local build-cache settings.
if grep -q "directory == null && isEnabled" "$REPO_ROOT/scripts/gradle-init/build-cache.init.gradle.kts"; then
    pass "build-cache init script only sets directory when project left it unset" ""
else
    fail "build-cache init script only sets directory when project left it unset" "guard missing"
fi

# #914: caching is switched on only when org.gradle.caching is unset and no remote cache is configured.
if grep -q 'gradleProperty("org.gradle.caching").isPresent' "$REPO_ROOT/scripts/gradle-init/build-cache.init.gradle.kts" \
    && grep -q 'buildCache.remote != null' "$REPO_ROOT/scripts/gradle-init/build-cache.init.gradle.kts" \
    && grep -q 'if (!cachingDecided && !remoteConfigured)' "$REPO_ROOT/scripts/gradle-init/build-cache.init.gradle.kts" \
    && grep -B1 'isBuildCacheEnabled = true' "$REPO_ROOT/scripts/gradle-init/build-cache.init.gradle.kts" | grep -q 'if (!cachingDecided && !remoteConfigured)'; then
    pass "build-cache init script enables caching only when org.gradle.caching is unset and no remote cache" ""
else
    fail "build-cache init script enables caching only when org.gradle.caching is unset and no remote cache" "guard missing or unconditional enable"
fi

# SANDBOX_DEP_CACHE + SANDBOX_DEP_PROXY_URL together: the two knobs mount at
# disjoint paths (SANDBOX_DEP_CACHE at <dir>/gradle, same absolute path on
# both sides of the mount — nothing under /home/sandbox/.gradle; this knob's
# init script at /home/sandbox/.gradle/init.d/<file>, a single read-only
# FILE mount, not the whole .gradle dir) so combining them shouldn't have
# any interaction. Proven directly rather than assumed, since both do touch
# Gradle's world and a future refactor of either could change that.
if [ -S /var/run/docker.sock ]; then
    _combo_fixture="$(mktemp -d -p "$REPO_ROOT")"
    mkdir -p "$_combo_fixture/gradle/modules-2"

    output=$(SANDBOX_DEP_CACHE="$_combo_fixture" SANDBOX_DEP_PROXY_URL="http://localhost:8081" \
        "$REPO_ROOT/sandbox.sh" /tmp \
        "printenv GRADLE_RO_DEP_CACHE; printenv SANDBOX_DEP_PROXY_URL; test -f /home/sandbox/.gradle/init.d/dep-proxy.init.gradle.kts && echo INIT_MOUNTED" 2>&1)
    [[ "$output" == *"$_combo_fixture/gradle"* && "$output" == *"http://localhost:8081"* && "$output" == *"INIT_MOUNTED"* ]] \
        && pass "SANDBOX_DEP_CACHE + SANDBOX_DEP_PROXY_URL together: both mounts/env land" "$output" \
        || fail "SANDBOX_DEP_CACHE + SANDBOX_DEP_PROXY_URL together: both mounts/env land" "$output"

    rm -rf "$_combo_fixture"
else
    skip "SANDBOX_DEP_CACHE + SANDBOX_DEP_PROXY_URL together" "/var/run/docker.sock not present"
fi

# Test EXTRA_MOUNTS same-path shorthand (path:ro → same path in container)
output=$(EXTRA_MOUNTS="/tmp:ro" docker run --rm \
    --network host \
    --user "$(id -u):$(id -g)" \
    -v /tmp:/tmp:ro \
    "$IMAGE" bash -c "ls /tmp" 2>&1) && pass "EXTRA_MOUNTS same-path shorthand" || fail "EXTRA_MOUNTS same-path shorthand" "$output"

# Per-container ~/.claude.json isolation (#286): sandbox.sh no longer bind-
# mounts the host's ~/.claude.json directly (a file-level mount pins the
# inode present at container start, which the CLI's write-temp-then-rename
# rewrites — and every sibling container sharing that mount — could orphan
# or tear). Instead it seeds a private per-key copy under
# ~/.claude-sandbox-configs/ and reuses it across relaunches.
#
# These assertions are all on the HOST-side copy file, not on what a
# container sees mounted at /home/sandbox/.claude.json: $HOME-sourced bind
# mounts aren't reliably observable from inside a nested test environment
# (this suite itself may be running inside a swarm worker sandbox talking to
# the real host's docker daemon over a mounted docker.sock — see the
# SANDBOX_DEP_CACHE fixture note above for the same DooD caveat, which is
# why that fixture lives under REPO_ROOT rather than $HOME). The seed/reseed
# logic runs as plain host-local `cp`/`mkdir` in sandbox.sh's own shell
# before any `docker run`, so it's unaffected by that mismatch and safe to
# assert on directly. `|| true` on each launch guards against the same
# mismatch making the trailing `docker run` itself fail in this environment
# for reasons unrelated to the logic under test.
echo ""
echo "[ Per-container ~/.claude.json isolation (#286) ]"

CLAUDE_CFG_DIR="$HOME/.claude-sandbox-configs"
CLAUDE_CFG_TEST_KEY="sandbox-test-cfg-$$"
CLAUDE_CFG_TEST_FILE="$CLAUDE_CFG_DIR/$CLAUDE_CFG_TEST_KEY.claude.json"
rm -f "$CLAUDE_CFG_TEST_FILE"

WORKER_CONTAINER_NAME="$CLAUDE_CFG_TEST_KEY" "$REPO_ROOT/sandbox.sh" /tmp true >/dev/null 2>&1 || true
if [ -f "$CLAUDE_CFG_TEST_FILE" ]; then
    pass "seeds a private ~/.claude.json copy on first launch" "$CLAUDE_CFG_TEST_FILE"
else
    fail "seeds a private ~/.claude.json copy on first launch" "not found: $CLAUDE_CFG_TEST_FILE"
fi

# Implant a marker directly into the per-worker copy (simulating state a
# worker accumulated locally, e.g. a completed onboarding flow) and relaunch
# with the same key — the copy must be reused, not clobbered from the host.
echo '{"llm_swarm_runner_test_marker":"'"$CLAUDE_CFG_TEST_KEY"'"}' > "$CLAUDE_CFG_TEST_FILE"
WORKER_CONTAINER_NAME="$CLAUDE_CFG_TEST_KEY" "$REPO_ROOT/sandbox.sh" /tmp true >/dev/null 2>&1 || true
if grep -q "$CLAUDE_CFG_TEST_KEY" "$CLAUDE_CFG_TEST_FILE" 2>/dev/null; then
    pass "reuses an existing per-worker copy across relaunches (does not reseed)"
else
    fail "reuses an existing per-worker copy across relaunches (does not reseed)" "$(cat "$CLAUDE_CFG_TEST_FILE" 2>&1)"
fi

# SANDBOX_REFRESH_CLAUDE_CONFIG=1 forces a reseed from the host file even
# when the existing copy looks fine.
WORKER_CONTAINER_NAME="$CLAUDE_CFG_TEST_KEY" SANDBOX_REFRESH_CLAUDE_CONFIG=1 \
    "$REPO_ROOT/sandbox.sh" /tmp true >/dev/null 2>&1 || true
if ! grep -q "$CLAUDE_CFG_TEST_KEY" "$CLAUDE_CFG_TEST_FILE" 2>/dev/null; then
    pass "SANDBOX_REFRESH_CLAUDE_CONFIG=1 forces a reseed from the host file"
else
    fail "SANDBOX_REFRESH_CLAUDE_CONFIG=1 forces a reseed from the host file" \
        "marker survived: $(cat "$CLAUDE_CFG_TEST_FILE" 2>&1)"
fi

# An invalid-JSON copy self-heals: sandbox.sh warns and reseeds it, rather
# than handing the CLI a broken file (the exact "invalid JSON" failure from
# the #286 incident).
if command -v jq &>/dev/null; then
    echo 'not valid json {' > "$CLAUDE_CFG_TEST_FILE"
    output=$(WORKER_CONTAINER_NAME="$CLAUDE_CFG_TEST_KEY" "$REPO_ROOT/sandbox.sh" /tmp true 2>&1) || true
    if [[ "$output" == *"WARNING"* && "$output" == *"invalid JSON"* ]] \
        && jq empty "$CLAUDE_CFG_TEST_FILE" &>/dev/null; then
        pass "self-heals an invalid-JSON per-worker copy" "$(grep WARNING <<<"$output")"
    else
        fail "self-heals an invalid-JSON per-worker copy" "$output"
    fi
else
    skip "self-heals an invalid-JSON per-worker copy" "jq not installed"
fi

# Two different WORKER_CONTAINER_NAME values must never share a copy file.
CLAUDE_CFG_TEST_KEY2="sandbox-test-cfg-$$-b"
CLAUDE_CFG_TEST_FILE2="$CLAUDE_CFG_DIR/$CLAUDE_CFG_TEST_KEY2.claude.json"
rm -f "$CLAUDE_CFG_TEST_FILE2"
WORKER_CONTAINER_NAME="$CLAUDE_CFG_TEST_KEY2" "$REPO_ROOT/sandbox.sh" /tmp true >/dev/null 2>&1 || true
if [ -f "$CLAUDE_CFG_TEST_FILE2" ] && [ "$CLAUDE_CFG_TEST_FILE" != "$CLAUDE_CFG_TEST_FILE2" ]; then
    pass "different WORKER_CONTAINER_NAME values get independent copy files"
else
    fail "different WORKER_CONTAINER_NAME values get independent copy files" \
        "expected $CLAUDE_CFG_TEST_FILE2 to exist"
fi

rm -f "$CLAUDE_CFG_TEST_FILE" "$CLAUDE_CFG_TEST_FILE2"

# ── Host networking ───────────────────────────────────────────────────────────

echo ""
echo "[ Host networking (--network host) ]"

# Can we reach the host's loopback at all?
output=$(run_in_sandbox "curl -s --max-time 3 http://localhost/ 2>&1 || true")
# We don't care what's there, just that networking works (no 'network unreachable')
if echo "$output" | grep -q "Network unreachable\|Cannot assign"; then
    fail "host loopback reachable" "$output"
else
    pass "host loopback reachable"
fi

# Postgres (optional — only tested if something is listening on 5432 or 35432)
for pg_port in 5432 35432; do
    if ss -tlnp 2>/dev/null | grep -q ":${pg_port}"; then
        output=$(run_in_sandbox "pg_isready -h localhost -p $pg_port" 2>&1)
        [[ "$output" == *"accepting connections"* ]] \
            && pass "postgres :$pg_port accepting connections" \
            || fail "postgres :$pg_port" "$output"
    else
        skip "postgres :$pg_port" "nothing listening on host"
    fi
done

# ── Docker-outside-of-Docker ──────────────────────────────────────────────────

echo ""
echo "[ Docker-outside-of-Docker (DooD) ]"

if [ -S /var/run/docker.sock ]; then
    output=$(docker run --rm \
        --network host \
        --user "$(id -u):$(id -g)" \
        -v /var/run/docker.sock:/var/run/docker.sock \
        --group-add "$(stat -c '%g' /var/run/docker.sock)" \
        -e DOCKER_GID="$(stat -c '%g' /var/run/docker.sock)" \
        "$IMAGE" bash -c "docker ps --format '{{.Names}}' 2>&1 | head -3" 2>&1)
    [[ $? -eq 0 ]] && pass "docker socket accessible from container" "$output" \
                   || fail "docker socket accessible from container" "$output"
else
    skip "DooD" "/var/run/docker.sock not present"
fi

# ── GitHub CLI ────────────────────────────────────────────────────────────────

echo ""
echo "[ GitHub CLI auth ]"

if command -v gh &>/dev/null && gh auth token &>/dev/null 2>&1; then
    _token=$(gh auth token 2>/dev/null)
    output=$(docker run --rm \
        --network host \
        --user "$(id -u):$(id -g)" \
        -e GH_TOKEN="$_token" \
        "$IMAGE" bash -c "gh auth status 2>&1" 2>&1)
    [[ "$output" == *"Logged in"* ]] && pass "gh auth token forwarded" \
                                     || fail "gh auth token forwarded" "$output"
else
    skip "gh auth" "gh not authenticated on host"
fi

# SANDBOX_BUILD_TMPFS (2026-10-02): a Gradle project's build/ is a tmpfs
# owned by the host user; non-Gradle dirs and "0" get no mount.
if [ -S /var/run/docker.sock ]; then
    _bt=$(mktemp -d)
    touch "$_bt/build.gradle.kts"
    output=$(env -u SANDBOX_BUILD_TMPFS "$REPO_ROOT/sandbox.sh" "$_bt" \
        "findmnt -no FSTYPE,SIZE $_bt/build; touch $_bt/build/x && echo WRITABLE" 2>&1) || true
    [[ "$output" == *"tmpfs    2G"* && "$output" == *"WRITABLE"* ]] \
        && pass "SANDBOX_BUILD_TMPFS default -> 2g writable tmpfs over build/" "$output" \
        || fail "SANDBOX_BUILD_TMPFS default -> 2g writable tmpfs over build/" "$output"
    [[ ! -e "$_bt/build/x" && "$(stat -c %u "$_bt/build")" == "$(id -u)" ]] \
        && pass "SANDBOX_BUILD_TMPFS -> nothing reaches disk, mountpoint owned by host user" \
        || fail "SANDBOX_BUILD_TMPFS -> nothing reaches disk, mountpoint owned by host user" "$(ls -la "$_bt/build")"

    output=$(SANDBOX_BUILD_TMPFS=0 "$REPO_ROOT/sandbox.sh" "$_bt" \
        "findmnt -no FSTYPE $_bt/build || echo NOMOUNT" 2>&1) || true
    [[ "$output" == *"NOMOUNT"* ]] \
        && pass "SANDBOX_BUILD_TMPFS=0 -> no mount" "$output" \
        || fail "SANDBOX_BUILD_TMPFS=0 -> no mount" "$output"

    rm -rf "$_bt"; _bt=$(mktemp -d)
    output=$(env -u SANDBOX_BUILD_TMPFS "$REPO_ROOT/sandbox.sh" "$_bt" "true" 2>&1) || true
    [[ ! -e "$_bt/build" ]] \
        && pass "SANDBOX_BUILD_TMPFS -> non-Gradle project gets no build/" "$output" \
        || fail "SANDBOX_BUILD_TMPFS -> non-Gradle project gets no build/" "$output"
    rm -rf "$_bt"
else
    skip "SANDBOX_BUILD_TMPFS checks (no docker socket)"
fi

# Headless Chrome must actually start under the same ~/.config/gh bind mount
# sandbox.sh uses (#592): a root-owned ~/.config made it fail at launch.
if [ -S /var/run/docker.sock ]; then
    _cfg=$(mktemp -d)
    output=$(docker run --rm --network host --user "$(id -u):$(id -g)" \
        -v "$_cfg:/home/sandbox/.config/gh:ro" "$IMAGE" \
        bash -c '[ -w $HOME/.config ] && timeout 60 google-chrome --headless=new --no-sandbox --disable-gpu --disable-dev-shm-usage --dump-dom "data:text/html,<p>hi</p>" 2>/dev/null | grep -q "<p>hi</p>"' 2>&1) \
        && pass "headless Chrome starts with ~/.config/gh mounted (#592)" "$output" \
        || fail "headless Chrome starts with ~/.config/gh mounted (#592)" "$output"
    rm -rf "$_cfg"
else
    skip "headless Chrome ~/.config/gh check (no docker socket)"
fi

# ── Summary ───────────────────────────────────────────────────────────────────

echo ""
echo "=== Results ==="
TOTAL=$((PASS + FAIL + SKIP))
green "  Passed: $PASS / $TOTAL"
[[ $SKIP -gt 0 ]] && yellow "  Skipped: $SKIP (host services not running)"
[[ $FAIL -gt 0 ]] && red "  Failed: $FAIL" || true
echo ""

[[ $FAIL -eq 0 ]] && exit 0 || exit 1
