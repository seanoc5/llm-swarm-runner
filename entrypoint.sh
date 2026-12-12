#!/bin/bash
# Register the host's docker group GID so group-name lookups don't warn.
# DOCKER_GID is injected by sandbox.sh when the socket is present.
if [ -n "${DOCKER_GID:-}" ] && ! getent group "$DOCKER_GID" &>/dev/null; then
    sudo groupadd -f -g "$DOCKER_GID" docker 2>/dev/null || true
fi
# Antigravity (agy) container setup. Worker containers have a fresh writable
# ~/.gemini tmpfs and no host keyring.
#   1. Host OAuth token staged read-only at /run/agy-oauth-token (preferred,
#      uses Antigravity subscription quota unless AGY_USE_API_KEY=1).
#   2. Fallback to GEMINI_API_KEY with explicit {"modelProvider":"gemini"}.
# Also pre-populate onboardingComplete + trustedWorkspaces so interactive agy
# workers skip the first-run theme/trust modal in tmux panes.
if [ -r /run/agy-oauth-token ] && [ "${AGY_USE_API_KEY:-0}" != "1" ]; then
    mkdir -p "$HOME/.gemini/antigravity-cli/cache"
    cp /run/agy-oauth-token "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
    chmod 600 "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
    [ -r /run/agy-jetski-state ] && cp /run/agy-jetski-state "$HOME/.gemini/antigravity-cli/jetski_state.pbtxt"
    jq -cn --arg wd "${SANDBOX_PROJECT_DIR:-/workspace}" \
        '{onboardingComplete:true, trustedWorkspaces:(["/workspace", $wd] | unique)}' \
        > "$HOME/.gemini/antigravity-cli/settings.json"
    printf '{"consumerOnboardingComplete":true,"enterpriseOnboardingComplete":false,"onboardingComplete":true}\n' \
        > "$HOME/.gemini/antigravity-cli/cache/onboarding.json"
elif [ "${WORKER_CMD:-}" = "agy" ] && [ -n "${GEMINI_API_KEY:-}" ]; then
    mkdir -p "$HOME/.gemini/antigravity-cli/cache"
    jq -cn --arg wd "${SANDBOX_PROJECT_DIR:-/workspace}" \
        '{modelProvider:"gemini", onboardingComplete:true, trustedWorkspaces:(["/workspace", $wd] | unique)}' \
        > "$HOME/.gemini/antigravity-cli/settings.json"
    printf '{"consumerOnboardingComplete":true,"enterpriseOnboardingComplete":false,"onboardingComplete":true}\n' \
        > "$HOME/.gemini/antigravity-cli/cache/onboarding.json"
fi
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
