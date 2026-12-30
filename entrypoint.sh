#!/bin/bash
# Register the host's docker group GID so group-name lookups don't warn.
# DOCKER_GID is injected by sandbox.sh when the socket is present.
if [ -n "${DOCKER_GID:-}" ] && ! getent group "$DOCKER_GID" &>/dev/null; then
    sudo groupadd -f -g "$DOCKER_GID" docker 2>/dev/null || true
fi
if [ "${WORKER_CMD:-}" = "agy" ] && [ -n "${GEMINI_API_KEY:-}" ]; then
    # Worker containers have a fresh writable ~/.gemini tmpfs and no host
    # keyring. A key alone is ignored until Antigravity selects its provider.
    mkdir -p "$HOME/.gemini/antigravity-cli"
    # trustedWorkspaces lists only this worktree (the container's workdir), so
    # agy never draws its "Do you trust this folder?" screen, which would
    # otherwise stay on the pane while the worker runs behind it (#1249).
    _agy_ws="$(printf '%s' "$PWD" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
    printf '{"modelProvider":"gemini","trustedWorkspaces":["%s"]}\n' "$_agy_ws" \
        > "$HOME/.gemini/antigravity-cli/settings.json"
    unset _agy_ws
fi
# Gradle home must be writable by the sandbox user (#1219). Docker creates the
# parent dirs of a bind-mount target (init.d scripts) root-owned when the image
# lacks them (older images), which breaks ./gradlew. Repair with sudo, then
# fail loudly rather than leave every worker to discover it.
_gh="${GRADLE_USER_HOME:-$HOME/.gradle}"
if [ -z "${SKIP_GRADLE_HOME_CHECK:-}" ]; then
    if [ -d "$_gh" ] && [ ! -w "$_gh" ]; then
        sudo -n chown "$(id -u):$(id -g)" "$_gh" 2>/dev/null || true
    fi
    mkdir -p "$_gh" 2>/dev/null || true
    _probe="$_gh/.writable-probe.$$"
    if ! { : > "$_probe"; } 2>/dev/null; then
        echo "gradle-home-not-writable: $_gh is not writable by uid $(id -u)" \
             "($(stat -c '%U:%G %a' "$_gh" 2>/dev/null || echo missing)); ./gradlew will fail." >&2
        exit 1
    fi
    rm -f "$_probe"
fi
unset _gh _probe
# Seed Gradle wrapper distributions from the read-only host cache (#796) so
# ./gradlew works without reaching services.gradle.org. cp -n never clobbers
# a distribution already present; failure is non-fatal (wrapper just downloads).
if [ -n "${GRADLE_DISTS_SEED:-}" ] && [ -d "$GRADLE_DISTS_SEED" ]; then
    _dists="${GRADLE_USER_HOME:-$HOME/.gradle}/wrapper/dists"
    mkdir -p "$_dists" 2>/dev/null &&
        cp -a -n --no-preserve=ownership "$GRADLE_DISTS_SEED/." "$_dists/" 2>/dev/null || true
    unset _dists
fi
exec "$@"
