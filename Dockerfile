FROM buildpack-deps:noble

ARG DEBIAN_FRONTEND=noninteractive

# UTF-8 locale (#323). buildpack-deps:noble ships C.utf8 as a built-in glibc
# locale already (confirmed via `locale -a` — no locale-gen/apt-get install
# locales needed), but the container's default locale is still POSIX/C
# unless LANG/LC_ALL are set. Without this, JVM/Gradle file writers (e.g.
# the HTML test-report step) crash with "Malformed input or unmappable
# characters" on any non-ASCII byte — such as an em-dash in a test display
# name — which taught workers to route around the gate (--no-verify,
# renaming tests) instead of fixing the real bug.
ENV LANG=C.utf8
ENV LC_ALL=C.utf8

# -----------------------------------------------------------------------------
# Toolchain version pins
# -----------------------------------------------------------------------------
# The LLM CLIs and the two non-apt installs (deno, uv) are pinned to explicit
# versions so `docker build` is reproducible, with ONE exception: Claude Code.
# Workers do not run the image's copy. sandbox.sh mounts the host's
# ~/.npm-global read-only over /home/sandbox/.npm-global, which is first on
# PATH, so a worker's `claude` is whatever scripts/update-worker-claude.sh
# last installed there (#742). CLAUDE_CODE_VERSION below is only the fallback
# for a host whose ~/.npm-global is empty, so it is `latest` as of the last cache-free build rather than
# a pin implying a version nobody runs (docker caches that layer; use --no-cache to refresh). gemini-cli, codex and promptfoo are
# NOT shadowed (the mount holds only claude), so their pins are what runs.
#
# To upgrade a pinned tool, bump its ARG below or pass
# `--build-arg <NAME>=<VERSION>` on the command line. To update the Claude
# Code that workers run, use scripts/update-worker-claude.sh (no image
# rebuild). Verify upstream's release notes before bumping — npm packages
# occasionally rename flags (claude-code) or change tool-call protocols
# (gemini-cli) in minor releases.
#
# Find the current latest with:
#   npm view @anthropic-ai/claude-code version
#   npm view @google/gemini-cli version
#   npm view @openai/codex version
#   npm view promptfoo version
#   curl -s https://api.github.com/repos/denoland/deno/releases/latest    | jq -r .tag_name
#   curl -s https://api.github.com/repos/astral-sh/uv/releases/latest     | jq -r .tag_name
#
# (Apt-managed tools — Java, ripgrep, gh, docker-cli — are intentionally NOT
# pinned to dpkg version strings; the maintenance overhead outweighs the
# benefit for a personal-dev sandbox. Major versions are still pinned via
# package selection: openjdk-21, NodeSource setup_22.x.)
ARG NODE_MAJOR=22
ARG CLAUDE_CODE_VERSION=latest
ARG GEMINI_CLI_VERSION=0.62.0
ARG AGY_SHA512=6d2e2eeda0cad6eac8e8b2df11257d684210f8d384a2ee011dc6ad0edacfa33e1ec9c554589f6ff6ef0697f4c3c777ba46b6e84639711f173377cc1554c67436
ARG OPENAI_CODEX_VERSION=0.160.0
ARG PROMPTFOO_VERSION=0.121.9
ARG DENO_VERSION=2.7.14
ARG UV_VERSION=0.11.8
# PostgreSQL client major, from the PGDG apt repo. Keep it >= the servers the
# workers talk to (both hosts run 18): pg_dump/pg_restore refuse a newer server
# ("server version mismatch"), and Ubuntu noble's own postgresql-client is 16.
ARG PG_CLIENT_MAJOR=18
# Go toolchain (#1356). GO_VERSION must equal the `go` line in go.mod;
# tests/test-dockerfile-go-version.sh fails when they drift. GO_SHA256 is the
# published checksum of go${GO_VERSION}.linux-amd64.tar.gz
# (curl -s 'https://go.dev/dl/?mode=json&include=all' | jq). Bump both together.
ARG GO_VERSION=1.27.5
ARG GO_SHA256=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91

# buildpack-deps:noble already provides:
#   build-essential, curl, wget, git, ca-certificates, gnupg, and a large set of dev libs.
#
# ubuntu-standard fills in the Linux userland (man pages, common utilities, etc.).
# Intentionally NO --no-install-recommends here — the recommended packages are the point.
RUN apt-get update \
    && apt-get install -y ubuntu-standard \
    && rm -rf /var/lib/apt/lists/*

# Tools not covered by buildpack-deps or ubuntu-standard
RUN apt-get update && apt-get install -y --no-install-recommends \
    jq ripgrep fd-find unzip zip sudo gawk \
    openssh-client \
    less vim tree htop tmux \
    iproute2 net-tools \
    shellcheck \
    && rm -rf /var/lib/apt/lists/*

# Workers must run gawk-only scripts (asort, gensub, FPAT) like the hosts do.
# The package normally makes awk -> gawk via alternatives; assert it, and set
# it explicitly if mawk won.
RUN update-alternatives --set awk /usr/bin/gawk \
    && awk --version | head -1 | grep -q "GNU Awk"

# PostgreSQL client from PGDG (see PG_CLIENT_MAJOR above). pg_wrapper makes
# psql/pg_dump/pg_restore resolve to this major.
RUN install -d /usr/share/postgresql-common/pgdg \
    && curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc \
         https://www.postgresql.org/media/keys/ACCC4CF8.asc \
    && echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt noble-pgdg main" \
         > /etc/apt/sources.list.d/pgdg.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends postgresql-client-${PG_CLIENT_MAJOR} \
    && rm -rf /var/lib/apt/lists/*

# JDK 21
RUN apt-get update && apt-get install -y --no-install-recommends \
    openjdk-21-jdk-headless \
    && rm -rf /var/lib/apt/lists/*

# Node — major pinned via NodeSource setup script; minor/patch tracks
# whatever NodeSource ships for that major (their releases are stable).
RUN curl -fsSL https://deb.nodesource.com/setup_${NODE_MAJOR}.x | bash - \
    && apt-get install -y nodejs \
    && rm -rf /var/lib/apt/lists/*

# Deno — pinned via `sh -s v<version>` arg the installer accepts.
RUN curl -fsSL https://deno.land/install.sh | DENO_INSTALL=/usr/local sh -s "v${DENO_VERSION}"

# Python 3 + uv (python3 may already be present; uv is not).
# Install uv from the GitHub release tarball directly — astral's install.sh
# hardcodes APP_VERSION to whatever's current at fetch time and ignores any
# UV_VERSION env var, so it can't be used for pinning. The tarball URL IS
# version-pinnable.
RUN apt-get update && apt-get install -y --no-install-recommends \
    python3 python3-venv \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-x86_64-unknown-linux-gnu.tar.gz" \
    | tar -xz -C /usr/local/bin --strip-components=1 \
        uv-x86_64-unknown-linux-gnu/uv \
        uv-x86_64-unknown-linux-gnu/uvx

# LLM CLIs & Tools — each npm package pinned to its exact version (claude-code
# excepted, see the header: its fallback copy tracks latest). Bump the ARG
# above to upgrade. promptfoo and openai/codex are less impactful
# (we don't currently script against them); claude-code and gemini-cli
# are load-bearing for the swarm.
RUN npm install -g \
    "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
    "@google/gemini-cli@${GEMINI_CLI_VERSION}" \
    "@openai/codex@${OPENAI_CODEX_VERSION}" \
    "promptfoo@${PROMPTFOO_VERSION}"

# Native Antigravity CLI, pinned to the official release archive and checksum.
RUN curl -fsSL "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.2.15-5434575321694208/linux-x64/cli_linux_x64.tar.gz" -o /tmp/agy.tar.gz \
    && printf '%s  %s\n' "$AGY_SHA512" /tmp/agy.tar.gz | sha512sum -c - \
    && tar -xzf /tmp/agy.tar.gz -C /usr/local/bin --transform='s|^antigravity$|agy|' antigravity \
    && rm /tmp/agy.tar.gz \
    && chmod 755 /usr/local/bin/agy \
    && agy --version

# Fix gemini-cli's missing vendored ripgrep — the npm package omits the
# binary, so symlink the system rg (already installed earlier in this
# Dockerfile) into the path gemini's getRipgrepPath() expects. Without
# this, gemini logs "Ripgrep is not available. Falling back to GrepTool."
# and uses a slower built-in matcher.
# (linux-x64 only; build args would be needed for arm64 multi-arch.)
RUN GEMINI_DIR="$(npm root -g)/@google/gemini-cli" \
    && mkdir -p "${GEMINI_DIR}/bundle/vendor/ripgrep" \
    && ln -sf /usr/bin/rg "${GEMINI_DIR}/bundle/vendor/ripgrep/rg-linux-x64"

# Docker CLI + Compose v2 plugin (for DooD — Testcontainers, `docker compose -f ...`)
RUN curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
    | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] \
       https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo $VERSION_CODENAME) stable" \
    > /etc/apt/sources.list.d/docker.list \
    && apt-get update && apt-get install -y --no-install-recommends docker-ce-cli docker-compose-plugin \
    && rm -rf /var/lib/apt/lists/*

# GitHub CLI
RUN curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    | dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update && apt-get install -y gh \
    && rm -rf /var/lib/apt/lists/*

# Headless Chrome (Selenium / Playwright / Puppeteer browser E2E tests).
#
# Why this is in the base image (#371): GitHub's ubuntu-latest runners ship
# Chrome preinstalled, so a project's browser E2E suite is green in CI and
# fails only inside the sandbox ("Chrome instance exited" / SessionNotCreated).
# A worker has no way to tell that apart from a real regression, so it labels
# the failure "environmental" and ships around the gate — the same failure
# shape as the missing UTF-8 locale in #323. Costs ~720 MB of image
# (measured 6.37 GB -> 7.09 GB); the alternative is every JVM/Node project
# with a browser test permanently unable to run it under the swarm.
#
# Not version-pinned, per the apt-managed policy above. chromedriver is NOT
# installed: Selenium Manager (bundled with selenium-java 4.6+) and
# Playwright/Puppeteer resolve a driver matching whatever Chrome is present
# at test time, which is more robust than pinning a pair here.
RUN curl -fsSL https://dl.google.com/linux/linux_signing_key.pub \
    | gpg --dearmor -o /usr/share/keyrings/google-chrome-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/google-chrome-keyring.gpg] \
       https://dl.google.com/linux/chrome/deb/ stable main" \
    > /etc/apt/sources.list.d/google-chrome.list \
    && apt-get update && apt-get install -y --no-install-recommends google-chrome-stable \
    && rm -rf /var/lib/apt/lists/*

# Point the common browser-automation env vars at the installed binary so
# tool-specific auto-detection never has to guess, and stop Puppeteer from
# downloading a second private copy of Chromium into every worker's ~/.cache.
ENV CHROME_BIN=/usr/bin/google-chrome
ENV PUPPETEER_EXECUTABLE_PATH=/usr/bin/google-chrome
ENV PUPPETEER_SKIP_DOWNLOAD=true

# Go (#1356), in its own layer so a version bump rebuilds only this step.
# Workers that change swarmd (cmd/, internal/) must be able to run
# `go vet ./... && go test -race ./...`. The race detector needs cgo, hence the
# gcc assertion (build-essential comes from buildpack-deps). PATH is set twice:
# ENV covers a plain `bash -c`; /etc/profile.d covers a login shell, because
# Ubuntu's /etc/profile resets PATH before sourcing profile.d.
RUN curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" -o /tmp/go.tar.gz \
    && printf '%s  %s\n' "$GO_SHA256" /tmp/go.tar.gz | sha256sum -c - \
    && tar -xzf /tmp/go.tar.gz -C /usr/local \
    && rm /tmp/go.tar.gz \
    && printf '%s\n' 'case ":$PATH:" in *:/usr/local/go/bin:*) ;; *) export PATH="/usr/local/go/bin:$PATH" ;; esac' \
         > /etc/profile.d/go.sh \
    && command -v gcc >/dev/null && gcc --version \
    && /usr/local/go/bin/go version
ENV PATH="/usr/local/go/bin:${PATH}"
# Per-container, sandbox-owned module/build caches (created below); never the
# host's caches. CGO_ENABLED is explicit so `-race` cannot silently lose cgo.
ENV GOPATH=/home/sandbox/go
ENV GOCACHE=/home/sandbox/.cache/go-build
ENV CGO_ENABLED=1

# Create non-root user matching host UID
ARG HOST_UID=1000
ARG HOST_GID=1000
RUN groupadd -f -g ${HOST_GID} sandbox \
    && useradd -m -u ${HOST_UID} -g ${HOST_GID} -s /bin/bash sandbox 2>/dev/null \
    || usermod -u ${HOST_UID} -g ${HOST_GID} -d /home/sandbox -m -l sandbox ubuntu 2>/dev/null; \
    echo "sandbox ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/sandbox

# Entrypoint: registers host docker group GID at container start
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

# Configure NPM global for the sandbox user
RUN mkdir -p /home/sandbox/.npm-global \
    && chown -R sandbox:sandbox /home/sandbox/.npm-global
ENV NPM_CONFIG_PREFIX=/home/sandbox/.npm-global
ENV PATH="/home/sandbox/.npm-global/bin:/home/sandbox/.local/bin:${PATH}"

# Pre-create cache directories and set permissions
# ~/.config MUST exist and be sandbox-owned in the image (#592). sandbox.sh
# bind-mounts ~/.config/gh into it; if the parent is missing, Docker creates it
# root-owned at container start, and headless Chrome then cannot create
# ~/.config/google-chrome (crashpad database): it exits with "Failed to create
# headless user data directory container" or crashes in chrome_crashpad_handler.
# ~/.gradle/init.d likewise (#1219): sandbox.sh bind-mounts Gradle init scripts
# into it, and a missing parent is created root-owned by Docker at container
# start, leaving ~/.gradle unwritable so ./gradlew cannot cache or unpack.
RUN mkdir -p /home/sandbox/.npm /home/sandbox/.cache/pip /home/sandbox/.cache/uv /home/sandbox/.config/gh \
        /home/sandbox/.gradle/init.d /home/sandbox/go /home/sandbox/.cache/go-build \
    && chown -R sandbox:sandbox /home/sandbox

# Add aliases for LLM CLIs
RUN echo "alias claude='claude --dangerously-skip-permissions'" >> /home/sandbox/.bashrc \
    && echo "alias gemini='gemini --yolo'" >> /home/sandbox/.bashrc

USER sandbox
WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
