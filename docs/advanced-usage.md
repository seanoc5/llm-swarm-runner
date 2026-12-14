# Advanced Usage & Configuration

This document covers advanced workflows, custom mounts, and manual Git worktree setups.

## Contents

- [Git Worktrees](#git-worktrees)
  - [Manual Multi-worktree tmux setup](#manual-multi-worktree-tmux-setup)
  - [Creating worktrees manually](#creating-worktrees-manually)
  - [Worktree layout (SWARM_WORKTREE_GROUPING)](#worktree-layout-swarm_worktree_grouping)
- [Custom Configuration](#custom-configuration)
  - [Per-project Environment (.sandbox-env)](#per-project-environment-sandbox-env)
  - [Agent Commit Authorship (SWARM_GIT_IDENTITY)](#agent-commit-authorship-swarm_git_identity)
  - [Extra Mounts](#extra-mounts)
  - [Memory limit (SANDBOX_MEM_LIMIT)](#memory-limit-sandbox_mem_limit)
  - [Per-container claude config isolation (SANDBOX_REFRESH_CLAUDE_CONFIG)](#per-container-claude-config-isolation-sandbox_refresh_claude_config)
- [Docker Integrations](#docker-integrations)
  - [Testcontainers / Docker CLI](#testcontainers--docker-cli)
  - [Headless Chrome / browser E2E tests](#headless-chrome--browser-e2e-tests)
  - [Rebuilding the Image](#rebuilding-the-image)
- [Worker Escape Hatch (Ctrl-Z opens a sibling bash pane)](#worker-escape-hatch-ctrl-z-opens-a-sibling-bash-pane)
- [Peering at Workers from the Host (capture-pane)](#peering-at-workers-from-the-host-capture-pane)
- [Long-lived coordinator: context monitoring](#long-lived-coordinator-context-monitoring)
  - [Worker auto-compact](#worker-auto-compact)
- [Triage Workflow](#triage-workflow)
  - [The triage cycle](#the-triage-cycle)
  - [Read-only triage prompt](#read-only-triage-prompt)
  - [Acting on each verdict](#acting-on-each-verdict)
  - [Reviving listeners after a tmux session is killed](#reviving-listeners-after-a-tmux-session-is-killed)

## Git Worktrees

`sandbox.sh` automatically detects git worktrees. When the project directory is a worktree (its `.git` is a file pointing to the main repo), the script mounts the main repo's `.git/` directory into the container so all git operations work normally.

That shared `.git/` dir holds every worktree's admin metadata, not just this one's, so `sandbox.sh` also re-mounts the whole admin-metadata directory (`.git/worktrees/`) read-only, then restores write access to just this container's own worktree's admin subdir on top — this container can't see sibling worktrees' working directories, so without the lockdown `git worktree prune`/`remove` run from inside it would treat them as safe to delete ([#504](https://github.com/seanoc5/llm-swarm-runner/issues/504)). See [troubleshooting.md](./troubleshooting.md#git-worktree-pruneremove-reports-siblings-as-prunable-or-cant-delete-them) if you hit it. Because it's a mount of the whole directory rather than a fixed list of siblings captured at launch, a sibling worktree created *after* the container is already running is still covered. Two accepted side effects: `git gc` and `git worktree add` both need to write somewhere under that now-read-only tree, and both now fail from inside a worker container for the same reason the deletion they used to allow is now blocked — see [troubleshooting.md](./troubleshooting.md#git-worktree-pruneremove-reports-siblings-as-prunable-or-cant-delete-them) for why both are harmless in practice.

### Manual Multi-worktree tmux setup

While `llm-start.sh` handles orchestration autonomously, you can manually use `sandbox-worktrees.sh` to list worktrees and optionally create tmux windows and/or launch sandboxes:

```bash
# List all worktrees and their branches
./scripts/sandbox-worktrees.sh /opt/work/myproject

# Launch Claude sandbox in the current shell for this worktree
./scripts/sandbox-worktrees.sh -a claude

# Create tmux windows starting at 7 — one per worktree
./scripts/sandbox-worktrees.sh -t /opt/work/myproject

# Create tmux windows AND launch Claude in each
./scripts/sandbox-worktrees.sh -t -a claude /opt/work/myproject

# Start at window 3 (implies -t)
./scripts/sandbox-worktrees.sh -s 3 -a gemini /opt/work/myproject
```

The `-a` flag behaves differently depending on whether `-t` is present:
- **`-a` alone:** launches the sandbox in the current shell via `exec` (replaces the shell process).
- **`-t -a`:** creates tmux windows and launches a sandbox in each.

This pairs well with projects that use docker compose with per-worktree port offsets (via `.env` files), letting you run fully isolated stacks side by side. A typical setup:

```
Window 7:  fand-api       (main worktree, master)     → ports 35432, 18081, 18082
Window 8:  fand-api-wt1   (feature/new-batch-job)     → ports 35433, 18084, 18083
Window 9:  fand-api-wt2   (fix/dashboard-bug)         → ports 35434, 18086, 18085
Window 10: fand-api-wt3   (spike/experiment)           → ports 35435, 18088, 18087
```

### Creating worktrees manually

```bash
# From the main repo — create worktrees alongside it
cd /opt/work/myproject
git worktree add ../myproject-wt1 master
git worktree add ../myproject-wt2 --detach HEAD

# List all worktrees
git worktree list

# Clean up when done
git worktree remove ../myproject-wt2
```

### Worktree layout (`SWARM_WORKTREE_GROUPING`)

`scripts/_load-env.sh` derives every swarm worktree path from `SWARM_WORKTREE_GROUPING`, which supports two layouts:

- **`project`** (shipped default since issue #271) — `<parent>/<project>-worktrees/wt-issue-N`, i.e. worktrees for a given project are grouped under their own subdirectory.
- **`flat`** (legacy, back-compat) — `<parent>/wt-issue-N`, i.e. a worktree sits directly next to the project directory.

`project` grouping exists to solve a cross-project namespace collision: when several sibling repos live under the same parent directory and each spawns swarm workers, they can all produce a `wt-issue-N` path for the same issue number, and a deleted-then-recreated worktree in one project can clobber a live one in another. Set `SWARM_WORKTREE_GROUPING=flat` per project (e.g. in `<project>/.swarm/.env`) if you need the old layout back.

Set this **before** any worktrees exist for the project — there is no automatic migration between layouts, so switching it after the fact leaves existing worktrees at the old path while new ones land at the new path. `llm-start.sh` warns at startup (non-fatal) when it finds legacy flat worktrees for the current project sitting unmanaged under `project` grouping — finish them out or `git worktree move` them onto the new path by hand.

**The triage/revive examples elsewhere in this doc assume `flat` layout** — paths like `../wt-issue-N` or `$(dirname $PWD)/wt-issue-$issue` resolve to the wrong location under `project` grouping (the shipped default). Adjust those paths to `<project>-worktrees/wt-issue-N` instead unless your project has set `SWARM_WORKTREE_GROUPING=flat`. (`requeue.sh`'s numeric-issue form resolves this itself via `swarm_worktree_dir()` and needs no adjustment — pass an explicit worktree path if you want to bypass grouping resolution.)

## Custom Configuration

### Per-project Environment (`.sandbox-env`)

Create a `.sandbox-env` file in your project directory to pre-set credentials and service URLs. `sandbox.sh` passes it to the container via `--env-file` when present.

```bash
# /opt/work/myproject/.sandbox-env  — gitignore this file
PGHOST=localhost
PGPORT=5432
PGDATABASE=mydb
PGUSER=myuser
PGPASSWORD=mypassword
APP_URL=http://localhost:8080
```

Add `.sandbox-env` to your project's `.gitignore` to avoid committing credentials.

A `GH_TOKEN=github_pat_…` line in this file gives that project's workers a **narrower GitHub credential** than your own `gh` login (which is otherwise injected and reaches every repo you can). When the line is present `sandbox.sh` skips the host token, and the session header prints `GH token: .sandbox-env`. Test the token with `scripts/gh-token-probe.sh` before relying on it — see [gh-token-scoping.md](./gh-token-scoping.md) for the permission table and swap procedure. (#418)

### Agent Commit Authorship (`SWARM_GIT_IDENTITY`)

The sandbox mounts your `~/.gitconfig` read-only, so without this every commit an agent makes is authored by *you* — and months later `git log` cannot tell agent work from hand-written work. `sandbox.sh` therefore injects a git **author** identity on the `docker run` line:

```
Author:     swarm <swarm@oconeco.dev>      # the agent wrote it
Committer:  <your ~/.gitconfig identity>   # your credentials shipped it
```

Only the author is overridden. Keeping the committer as the host identity is deliberate: your credentials really did push the commit, and it leaves commit signing intact when `SANDBOX_SSH=1` (the signature covers the committer, whose key is the one mounted at `~/.ssh`). By default (#638) `~/.ssh` is not mounted and signing is disabled in the container.

Because it rides `docker run` rather than a prompt, it applies whether or not the agent cooperates, in every project, for every agent CLI — unlike a PR-title convention, which fails silently when a worker forgets it.

| Variable | Default | Effect |
|---|---|---|
| `SWARM_GIT_AUTHOR_NAME` | `swarm` | Author name on agent commits |
| `SWARM_GIT_AUTHOR_EMAIL` | `swarm@oconeco.dev` | Author email on agent commits |
| `SWARM_GIT_IDENTITY` | `1` | `0` disables the override entirely (commits fall back to the mounted `~/.gitconfig`) |

Query it afterwards:

```bash
git log --author=swarm --oneline            # what the swarm wrote
git log --perl-regexp --author='^(?!swarm)' # what a human wrote
git shortlog -sne                            # the split, by count
```

The name is generic on purpose — it marks *the swarm*, not one vendor's model, so the label stays true when the CLI behind a worker changes.

**Two things it does not cover.** GitHub's squash merge collapses a branch to one commit and takes its author from the commits only when they are uniform, so a worker branch a human amended lands under a single author — per-commit fidelity lives on the branch, and a PR-title marker (e.g. fand-app's `[agent]` prefix) remains the trunk-level signal. And PRs are still opened by the shared `gh` token, so `gh pr list --author` cannot separate agent PRs from yours; that would need a dedicated machine account.

### Extra Mounts

Pass additional mounts via `EXTRA_MOUNTS` (comma-separated). Two formats are supported:

```bash
# Same-path mirror — host path appears at the same path inside the container
EXTRA_MOUNTS="/opt/data/myfiles/:ro" ./sandbox.sh /path/to/project

# Explicit host:container mapping
EXTRA_MOUNTS="/opt/data:/mnt/data:ro" ./sandbox.sh /path/to/project

# Multiple mounts
EXTRA_MOUNTS="/opt/data:ro,/opt/models:/models:ro" ./sandbox.sh /path/to/project
```

#### Persistent mounts for swarm workers

The form above sets `EXTRA_MOUNTS` for one ad-hoc `sandbox.sh` invocation. For the swarm-coordinator flow — where `provision-worker.sh` spawns containers automatically — declare mounts in `<project>/.swarm/.env` so every worker spawn picks them up:

```bash
# /opt/work/myproject/.swarm/.env  — gitignored
EXTRA_MOUNTS=/opt/data/reference:ro,/opt/work/myorg/sibling-repo:ro
```

`scripts/_load-env.sh` reads this file (precedence: shell env > `<project>/.swarm/.env` > sandbox `.env` > sandbox `.env.example`) and `provision-worker.sh` injects the value as a prefix on the `tmux new-window` command that starts the worker listener, so the listener's `sandbox.sh` sees it. `${FAND_DATA_ROOT}` (and any other env var resolved earlier in the chain) is expanded via envsubst before docker sees the spec — see `scripts/_load-env.sh:55-72`.

**Common pattern: cross-project siblings.** When several related repos live under one org dir (e.g. `/opt/work/myorg/{app,guide,poc}`), give each project's workers read-only access to its siblings so they can cross-reference code, ADRs, and docs:

```bash
# /opt/work/myorg/app/.swarm/.env
EXTRA_MOUNTS=/opt/work/myorg/guide:ro,/opt/work/myorg/poc:ro
```

Use the same host:container path on both sides (the implicit default when you omit the container side) so absolute paths in code resolve identically inside and outside the container.

**Mounts apply only to newly-spawned workers.** In-flight `iss-*` containers were started with whatever `EXTRA_MOUNTS` was set when *they* spawned — they don't see edits to `.swarm/.env` after the fact. To pick up changes: `tmux -L swarm-<project> kill-window -t llm-<project>:iss-N`, then re-provision the issue. Restarting the whole coordinator session (`tmux -L swarm-<project> kill-session -t llm-<project>` then a fresh `llm-start.sh`) is the heavier-hammer equivalent.

**Verify mounts landed.** After a worker spawns, inspect the running container:

```bash
docker inspect swarm-llm-<project>-iss-<N> \
    --format '{{range .Mounts}}{{.Source}} -> {{.Destination}}{{"\n"}}{{end}}' \
    | grep -v ' -> /home\| -> /var/run'
```

The non-`/home`-or-docker-socket lines should be exactly the host paths you put in `EXTRA_MOUNTS`. If a path is missing, the propagation broke somewhere between `.swarm/.env` and the `docker run` invocation. Don't bother with `tmux show-env … EXTRA_MOUNTS` — `EXTRA_MOUNTS` never lands in the tmux session environment; it travels as a prefix on the `tmux new-window` command that starts the worker listener (`provision-worker.sh:412`), not through `tmux new-session -e`/`set-environment`, so `show-env` shows nothing even on a healthy setup. Instead check the listener's actual launch command with `tmux -L swarm-<project> capture-pane -t llm-<project>:iss-<N> -pS -100` (scroll to the top of the pane for the `EXTRA_MOUNTS=...` prefix), or just read `<project>/.swarm/.env` directly.

### Read-only sibling-repo mirrors (`SIBLING_REPOS`)

When workers need to read another app's code (for example an audit across a family of apps), prefer `SIBLING_REPOS` over `EXTRA_MOUNTS=/opt/work/<sibling>:ro`. `EXTRA_MOUNTS` mounts the **live working checkout**: whatever branch a session has out, uncommitted edits, and gitignored secret files such as `.env` and `.env.old`. `SIBLING_REPOS` mounts a clean snapshot instead.

```bash
# <project>/.swarm/.env
SIBLING_REPOS=seanoc5/corpusminder-spring,seanoc5/fand-app,seanoc5/SAMlytics=/opt/work/springboot/SAMlytics
```

- Each entry is `owner/repo`, optionally `owner/repo=/host/checkout`. Without the path, `scripts/sibling-mirrors.sh` searches `SIBLING_SEARCH_DIRS` (default `/opt/work`, depth 3) for a checkout whose `origin` is that repo.
- On the host, the script runs `git fetch origin` in that checkout (never touching its working tree or branch) and keeps a detached `git worktree` at `origin/<default>`. The mounted path `${SWARM_MIRROR_DIR:-/opt/work/.swarm-mirrors}/<owner>/swarm-mirror-<repo>` is a symlink to the current snapshot directory (`swarm-mirror-<repo>.g<epoch>-<pid>`). It shares the checkout's object store, so the only new disk is the tracked files. `git worktree list` in the sibling shows the `swarm-mirror-*` entries; the swarm's reapers only act on `wt-issue-N` directories and ignore them.
- Workers see it read-only at `/siblings/<repo>`, and the brief gets one line listing each with its commit. Only the mirror directory is mounted; its `.git` is a pointer file, so the sibling's `.git/config` (whose remote URL could embed a token) stays on the host. Consequence: no `git log` inside the container; it is a snapshot.
- Secret files never reach the container: the mirror holds tracked files only (no untracked `.env*`), and after every checkout the script deletes any tracked `.env`, `.env.*` (except `*.example`, `*.sample`, `*.template`, `*.dist`), `.envrc` and `auth*.json`, then asserts none remain. A refresh builds the new tree in a fresh directory, scrubs and checks it there, and only then flips the symlink with an atomic rename, so the mounted path never holds a secret file, even briefly. If the check fails, the new tree is discarded and the previous clean snapshot keeps being served.
- Refresh runs at worker spawn and from the coordinator watcher's timer, at most once per `SIBLING_REFRESH_SECS` (default 900) per repo, under a per-repo `flock` so concurrent provisions do not race. A failed fetch keeps the previous mirror. Docker resolves the symlink when a worker starts, so a running worker keeps seeing its own snapshot directory, valid and unchanged; superseded snapshot directories are deleted after `SIBLING_GEN_KEEP_SECS` (default 86400, one day), so a worker running longer than that would see its `/siblings/<repo>` go empty until it restarts.
- Fetches happen host-side, so this works with a fine-grained `GH_TOKEN` (`docs/gh-token-scoping.md`).
- Mirrors are mounted at `/siblings/<repo>`, so two entries with the same repo name under different owners (`a/foo`, `b/foo`) would be a duplicate Docker mount point. The script refuses the later entry with a message on stderr and the first entry wins; the refused repo is not mounted.

### Shared read-only JVM dependency cache (`SANDBOX_DEP_CACHE`)

Every fresh worker container starts with an empty `GRADLE_USER_HOME`, so without this knob each worker re-downloads the same jars from Maven Central on every `./gradlew` invocation — slow, and on a swarm running several JVM workers concurrently, redundant N times over. `SANDBOX_DEP_CACHE` points `sandbox.sh` at a host-maintained Gradle module cache that gets bind-mounted **read-only** into every worker and exported as `GRADLE_RO_DEP_CACHE`, which Gradle's [shared read-only dependency cache](https://docs.gradle.org/current/userguide/dependency_resolution.html#sub:shared-readonly-cache) feature reads from before hitting the network. It replaces an earlier per-project stopgap of hand-declaring `EXTRA_MOUNTS` + a `.sandbox-env` line for the same effect.

```bash
# /opt/work/myproject/.swarm/.env  — gitignored
SANDBOX_DEP_CACHE=/opt/swarm-cache
```

`sandbox.sh` expects the Gradle cache under `<dir>/gradle/modules-2/...` — i.e. with `SANDBOX_DEP_CACHE=/opt/swarm-cache`, the mount source is `/opt/swarm-cache/gradle` and `GRADLE_RO_DEP_CACHE` inside the container resolves to that same path (host and container paths always match, so the value is identical on both sides). A successful build prints `Shared read-only dependency cache is an incubating feature.` near the start of the run — that's Gradle confirming it picked up the mount.

**Seed or refresh the cache** from a host Gradle install that already has the dependencies downloaded:

```bash
rsync -a --exclude='*.lock' --exclude='gc.properties' \
    ~/.gradle/caches/modules-2/ /opt/swarm-cache/gradle/modules-2/
```

Re-run the same command any time the seed goes stale (new dependency versions land in projects but not yet in the cache) — this doc does not prescribe scheduling that as a cron/timer job, just the command.

**Nothing may write to `<dir>/gradle` while a build reads it.** Gradle does not lock the read-only dependency cache, so a concurrent writer is undefined behavior — corrupted reads, not just a stale cache. This is also why the cache path must never be `$HOME/.gradle`: the coordinator itself runs unsandboxed directly on the host (`llm-start.sh` → `scripts/coordinator-claude.sh`, no docker), and any Gradle use on the coordinator's side writes `~/.gradle` live — pointing `SANDBOX_DEP_CACHE` there would make the coordinator a concurrent writer to a cache workers are concurrently reading. Keep the cache at a dedicated path like `/opt/swarm-cache` that nothing but the seed/refresh command above ever writes to.

Unset or empty (the default) produces byte-identical `docker run` args to before this knob existed — no extra mount, no `GRADLE_RO_DEP_CACHE`. If the configured path exists but has no `<dir>/gradle/modules-2`, `sandbox.sh` warns to stderr and skips the mount rather than blocking worker launch — a stale or mistyped host config shouldn't make every worker unlaunchable.

**Gradle wrapper distributions (`<dir>/gradle-dists`).** The module cache does not include the Gradle distribution that `./gradlew` downloads (about 130 MB from services.gradle.org), so each new container fetched it again, and a services.gradle.org outage blocked workers from compiling ([#796](https://github.com/seanoc5/llm-swarm-runner/issues/796)). If `<dir>/gradle-dists` exists, `sandbox.sh` mounts it read-only and exports `GRADLE_DISTS_SEED`; `entrypoint.sh` copies it into the container's own `~/.gradle/wrapper/dists` at start (a copy, because the wrapper needs a writable lock file). No directory means no mount and no warning. Seed or refresh it from a host that has run the project's wrapper once:

```bash
rsync -a --exclude='*.lck' ~/.gradle/wrapper/dists/ /opt/swarm-cache/gradle-dists/
```

The `entrypoint.sh` change is baked into the image, so rebuild the worker image once for existing setups. Verify with `./gradlew --version` in a fresh container with services.gradle.org unreachable.

This covers the Gradle half only. Maven's local repo (`~/.m2/repository`) isn't safe to mount `:ro` the same way — Maven writes `_remote.repositories`/`.lastUpdated` markers during normal resolution and has no read-only shared-cache mode, so a `:ro` mount reads cache hits but fails hard on the first miss instead of falling back to the network. A Maven-side equivalent, if needed, would be a mirror/proxy rather than a direct mount (tracked separately, not covered by this knob). The Python/uv half is covered by the same `SANDBOX_DEP_CACHE` knob, next.

### Shared uv package cache (`SANDBOX_DEP_CACHE`)

The same `SANDBOX_DEP_CACHE` knob above also wires up a shared cache for `uv`-based Python swarms (`uv venv` + `uv pip install`/`uv sync`), so a fresh worktree doesn't re-download the same wheels from PyPI in every worker container ([#434](https://github.com/seanoc5/llm-swarm-runner/issues/434)). Set it once — no separate variable needed:

```bash
# /opt/work/myproject/.swarm/.env  — gitignored
SANDBOX_DEP_CACHE=/opt/swarm-cache
```

`sandbox.sh` mounts `<dir>/uv` (`/opt/swarm-cache/uv` in the example above) into the container at that same path and exports `UV_CACHE_DIR` pointing at it, so `uv` reads/writes it instead of the container's empty default `~/.cache/uv`.

**This mount is `:rw`, not `:ro` — deliberately, and unlike the Gradle mount above.** uv has no read-only shared-cache mode: verified directly, pointing `UV_CACHE_DIR` at a `:ro` mount makes even a pure cache-hit `uv pip install` fail outright (`Failed to initialize cache ... Permission denied`), because uv writes bookkeeping/lock files into the cache dir on every invocation, not only on a miss. A straight read-only mount — the Gradle shape — simply does not work here.

Making it writable from every worker container at once is safe *for uv specifically*, in a way it is **not** for Gradle's `modules-2`: uv's cache is content-addressed and uv takes its own advisory locks around cache writes, so concurrent writers sharing one cache dir don't corrupt it — this is the same design that already lets many unrelated projects on a single laptop safely share one `~/.cache/uv`. Verified directly (this issue's acceptance criteria): 5 concurrent `uv pip install` runs of distinct packages against one shared, initially-empty cache directory all completed in well under a second, with no corruption, no errors, and no serialization on the cache's own lock file; a follow-up run against the same seeded cache with `--offline` succeeded with zero network access, confirming the cache hit path end-to-end.

**No pre-seed required.** Unlike Gradle's `modules-2`, uv creates its own subdirectory structure (`wheels-v*`, `archive-v0`, `simple-v*`, etc. — the version suffixes are uv's own cache-format versioning, not something to hand-track) on first write, so a missing or empty `<dir>/uv` just means the first worker to want a given package pays the PyPI fetch and every later worker/container gets a hit; `sandbox.sh` creates the directory itself if it doesn't already exist. To warm it ahead of time anyway (e.g. right after bumping `SANDBOX_DEP_CACHE` to a fresh path), point `UV_CACHE_DIR` at it for a one-off host-side install:

```bash
UV_CACHE_DIR=/opt/swarm-cache/uv uv pip install --python <path-to-a-venv> -e ".[dev]"
```

**Still never `$HOME/.cache/uv`**, same posture as the Gradle cache even though concurrent writers are verified safe here: keep the swarm's shared cache at a dedicated path, not entangled with the coordinator's own host-side uv state (which may be a different uv version, resolving different projects). The coordinator itself is unaffected either way unless something points its own `UV_CACHE_DIR` at the same shared path.

Unset or empty (the default) produces byte-identical `docker run` args to before this knob existed — no extra mount, no `UV_CACHE_DIR`. If the configured base path can't be created or written, `sandbox.sh` warns to stderr and skips the mount rather than blocking worker launch, mirroring the Gradle behavior.

**Performance note, not a correctness issue:** `uv` prefers to hardlink wheels from its cache into a venv rather than copy them. Since the cache mount and the project mount are two independent bind mounts, expect `warning: Failed to hardlink files; falling back to full copy` on every install — harmless, but if the extra copy time matters at your scale, set `UV_LINK_MODE=copy` (e.g. in `.sandbox-env`) to make the fallback explicit and silence the warning.

### Local caching Maven/Gradle repository proxy (`SANDBOX_DEP_PROXY_URL`)

`SANDBOX_DEP_CACHE` above only serves what a host-maintained seed already has. It has no answer for a fresh cache **miss** shared by every worker at once — e.g. a dependency version bump landing in a project the same day N workers pick it up, which stampedes `repo.maven.apache.org` from every one of them simultaneously. That's what happened on 2026-09-03 (#329): a burst of `429`s from Maven Central with no `Retry-After`, unrecovered across hours of backoff, cost one worker 2+ hours and two PRs shipped without a local compile.

`SANDBOX_DEP_PROXY_URL` points every worker's Gradle at a host-run caching reverse proxy instead of straight at the real upstreams. Concurrent misses for the same not-yet-cached artifact collapse into ~1 upstream fetch (nginx's `proxy_cache_lock`: the first request goes upstream, the rest wait on the lock and are served from cache once it lands, rather than each firing its own request) — this is what closes the gap `SANDBOX_DEP_CACHE` cannot.

**Why nginx, not Sonatype Nexus Repository OSS 3.** Both were evaluated. Nexus is a full repository manager — Sonatype's own sizing guidance calls for a multi-GB heap (2-4GB+) before counting off-heap/blobstore overhead, on a host that's already RAM-constrained (`SANDBOX_MEM_LIMIT=8g` per worker; 16 workers exhausted a 128GB host on 2026-09-02). An nginx container with `proxy_cache` runs in a few MB of RAM plus whatever the on-disk cache needs — the cache lives on disk, not in memory, and `proxy_cache_lock` gives the exact concurrent-miss-collapsing behavior this issue needs without the JVM footprint. For a host that's memory-constrained by design, that difference is decisive.

**Start it** (one instance per host, shared by every worker):

```bash
scripts/dep-proxy.sh up       # idempotent — no-ops if already running
scripts/dep-proxy.sh status   # running? + a /healthz probe + on-disk cache size
scripts/dep-proxy.sh logs     # follow the nginx access/error log
scripts/dep-proxy.sh down     # stop and remove the container
```

Defaults to `127.0.0.1:8081`, an on-disk cache at `$HOME/.cache/llm-swarm-dep-proxy`, and a container named `llm-swarm-dep-proxy`; override with `DEP_PROXY_PORT` / `DEP_PROXY_CACHE_DIR` / `DEP_PROXY_CONTAINER_NAME`. It proxies two paths: `/maven2/` → `repo.maven.apache.org` (Maven Central) and `/gradle-plugins/` → `plugins.gradle.org` (the Gradle Plugin Portal, so `plugins { id(...) version ... }` resolution is covered, not just `mavenCentral()`).

**Point workers at it** by setting `SANDBOX_DEP_PROXY_URL` before launching (e.g. in `<project>/.swarm/.env`, the same place `SANDBOX_DEP_CACHE` lives):

```bash
# /opt/work/myproject/.swarm/.env — gitignored
SANDBOX_DEP_PROXY_URL=http://localhost:8081
```

`sandbox.sh` reacts to this by bind-mounting `scripts/gradle-init/dep-proxy.init.gradle.kts` into the container at `/home/sandbox/.gradle/init.d/dep-proxy.init.gradle.kts` (read-only) and passing `SANDBOX_DEP_PROXY_URL` through as an env var. Gradle auto-applies every script under `GRADLE_USER_HOME/init.d/` to every build, so no per-invocation flag is needed — which matters because workers invoke `./gradlew` directly, so a `-I <init-script>` couldn't be injected at the call site anyway. (`GRADLE_OPTS` was the other option `sandbox.sh` could have used, but it only carries JVM options — heap size, system properties — with no channel for loading an init script's body, so it wasn't viable here.) No project's `build.gradle.kts`/`settings.gradle.kts` needs editing.

**Degrades to direct upstream resolution when the proxy is down.** Gradle does *not* fall through to a repository declared after one that fails at the network level — only a genuine HTTP 404 triggers its "try the next declared repository" behavior; a connection refused or timeout aborts the build outright (unchanged since Gradle 4.3, see [gradle/gradle#2853](https://github.com/gradle/gradle/issues/2853)). So the init script doesn't rely on repository ordering for failover — it does its own fast TCP reachability probe (500ms timeout) against `SANDBOX_DEP_PROXY_URL` before rewiring anything, and skips all rewiring entirely if the proxy doesn't answer. A stopped or unreachable proxy means the build resolves exactly as if `SANDBOX_DEP_PROXY_URL` were never set — verified directly: `./gradlew help` on a project with an empty `GRADLE_USER_HOME` succeeded against the real upstreams with the proxy container stopped. To disable, unset `SANDBOX_DEP_PROXY_URL` (or stop the proxy — either way, direct resolution).

**Seeding new content and staleness.** There's nothing to seed — unlike `SANDBOX_DEP_CACHE`, this is a live reverse proxy, not a pre-populated snapshot; the first request for any artifact is a real (cache-collapsed) fetch, and every artifact is immutable once published, so `proxy_cache_valid 200 302 30d` is safe. A `404` is cached for only 1 minute (`proxy_cache_valid 404 1m`) so a transient upstream hiccup doesn't turn into a longer-lived false negative.

**Disk/RAM footprint.** RAM: the nginx process itself plus two 10MB shared-memory cache-key zones — tens of MB total, not GB. Disk: unbounded growth is capped per proxied repo (`max_size=20g` for Maven Central, `max_size=5g` for the Plugin Portal in `scripts/dep-proxy/nginx.conf`); nginx evicts least-recently-used entries once a zone hits its cap. Size these against how many distinct dependency versions your projects actually pull, not against `SANDBOX_MEM_LIMIT`.

**Verify it's working** the same way the acceptance criteria for this feature were verified — from the proxy's own access log, not just build success:

```bash
scripts/dep-proxy.sh logs | grep -oP 'cache=\K[A-Z]+' | sort | uniq -c
# MISS = real upstream fetch, HIT = served from cache
```

A cold cache with several concurrent workers hitting the same never-fetched artifact should show exactly one `MISS` for that artifact's URI and the rest `HIT` (or occasionally an independent `MISS` if requests land more than `proxy_cache_lock_age`/`proxy_cache_lock_timeout` — 120s each — apart, since `proxy_cache_lock` only collapses requests that are genuinely in flight at the same time, not ones merely close together).

### Memory limit (`SANDBOX_MEM_LIMIT`)

Every sandbox container runs with a memory cap, applied as `--memory` and `--memory-swap` (set equal to each other, so the cgroup can't overflow into swap and stall the host on IO). `SANDBOX_MEM_LIMIT` defaults to `8g`; `SANDBOX_MEM_LIMIT=0` disables the cap entirely (ad-hoc debugging only).

Heavy builds and test suites — JVM projects in particular — can exceed the 8g default. Set it higher per-project in `.swarm/.env` so every worker spawn picks it up:

```bash
# /opt/work/myproject/.swarm/.env  — gitignored
SANDBOX_MEM_LIMIT=24g
```

Some full-suite JVM runs need even more headroom — 40g is not unusual on a beefy host. The symptom of hitting the cap is exit code 137 in the worker log (the cgroup OOM-killed the process inside its own container). See [troubleshooting.md's OOM entry](troubleshooting.md#oom-kills-host-or-container) for how to confirm this is what happened.

**Raising it per project.** `provision-worker.sh` forwards `SANDBOX_MEM_LIMIT` (and `SANDBOX_BUILD_CACHE`, below) from `<project>/.swarm/.env` into the worker window, so the setting survives a tmux session restart with no `tmux set-environment` workaround ([#577](https://github.com/seanoc5/llm-swarm-runner/issues/577); before the fix every worker silently came up at 8g). Confirm with `docker inspect --format '{{.HostConfig.Memory}}' <container>`.

**Interaction with `HOST_MAX_WORKERS`.** `HOST_MAX_WORKERS` counts containers, not bytes, and a project's `SANDBOX_MEM_LIMIT` is invisible to it. The worst-case commitment is `HOST_MAX_WORKERS x SANDBOX_MEM_LIMIT` (8 x 12g = 96 GB). Size the pair together against host RAM, and note the cap is a ceiling, not a reservation: the other admission check, `HOST_MIN_MEM_AVAIL_MB`, refuses spawns while `MemAvailable` is low, and that is what actually protects the host when limits are raised.

### Shared Gradle build cache (`SANDBOX_BUILD_CACHE`)

`SANDBOX_DEP_CACHE` shares *downloaded dependencies*; `SANDBOX_BUILD_CACHE` shares *compiled task outputs* (`compileKotlin` and friends), so a new worktree's container doesn't rebuild unchanged sources from scratch ([#577](https://github.com/seanoc5/llm-swarm-runner/issues/577)). Opt-in, per project:

```bash
# /opt/work/myproject/.swarm/.env
SANDBOX_BUILD_CACHE=/opt/swarm-cache/gradle-build-cache
```

`sandbox.sh` creates the directory if needed, mounts it **read-write** at the same path, and mounts `scripts/gradle-init/build-cache.init.gradle.kts` into `GRADLE_USER_HOME/init.d/`; that script enables Gradle's build cache and points the local cache at the directory.

**Project settings win.** The init script runs after the project's own `settings.gradle(.kts)`, so it only sets the local cache directory when the project left it unset and did not disable the local cache (`buildCache { local { isEnabled = false } }`). A project that configures `buildCache.local.directory` keeps its own directory and gets no sharing. The script switches build caching on (as if `--build-cache` were passed) only when `org.gradle.caching` is unset and the project configures no remote build cache (`buildCache { remote { ... } }` in settings); a project or user that sets `org.gradle.caching`, to `true` or `false` (`gradle.properties`, `-P` or `-D`), keeps that choice, so `org.gradle.caching=false` stays off. Because the script leaves caching off for a project with a remote cache and unset `org.gradle.caching`, it never turns a remote cache on; a remote cache is used only when the project or user enables caching themselves. Remote cache configuration is untouched. A bare `--no-build-cache` command-line flag is not detectable here and loses to the script ([#914](https://github.com/seanoc5/llm-swarm-runner/issues/914)).

- **UID:** containers run as the host user (`--user $(id -u):$(id -g)`), so the directory must be writable by that user. If it isn't, `sandbox.sh` warns and skips the mount.
- **Concurrency:** Gradle's local directory cache writes each entry to a temp file and renames it into place, and entries are keyed by input hash, so concurrent writers from several containers are safe (two workers producing the same entry just overwrite it with identical bytes). Unlike the read-only dependency cache above, the directory is meant to be written live.
- **Trust:** the directory is writable by every worker that mounts it, and Gradle reuses any entry whose key matches, so one misbehaving worker can plant output other workers build with. Give each project its own path (never share one across projects) and treat it as shared trust.
- **Not `~/.gradle`:** use a dedicated path. Gradle prunes entries unused for 7 days on its own.
- **Wrapper distributions:** already covered by the `gradle-dists` seed under `SANDBOX_DEP_CACHE`.

### Per-container claude config isolation (`SANDBOX_REFRESH_CLAUDE_CONFIG`)

`~/.claude.json` is not bind-mounted straight from the host into every container. The `claude` CLI rewrites it via write-temp-then-rename, and a file-level bind mount pins the inode present at container start — so a host-side rewrite (or, worse, a sibling *worker's* rewrite when every container shared the same mount) could orphan an already-running container's view of it, producing a torn read (`claude` failing to start with an "invalid JSON" error) or a container silently inheriting a sibling's regenerated, account-less config ([#286](https://github.com/seanoc5/llm-swarm-runner/issues/286)).

Instead, `sandbox.sh` seeds a private copy per container under `~/.claude-sandbox-configs/<key>.claude.json` (the key is `WORKER_CONTAINER_NAME` when set, else derived from `PROJECT_DIR`) the first time it sees that key, and reuses it on every relaunch — preserving that container's own login/onboarding/trust state instead of re-syncing from the host each time. A copy that goes missing or turns out to be invalid JSON is reseeded automatically (self-healing the "invalid JSON" failure above without a manual `docker exec` repair).

That check only runs when the container starts, but the listener relaunches `claude` for every brief inside a long-lived container — and a save interrupted mid-write can leave the file at 0 bytes, because a rename cannot replace a single-file bind-mount target ([#630](https://github.com/seanoc5/llm-swarm-runner/issues/630)). So `worker-listener.sh` also validates `~/.claude.json` before **every** `claude` launch. A bad file is restored from whichever is freshest (by modification time) of the valid `~/.claude.json.tmp.*` files the CLI left behind and the listener's own last-known-good copy (`~/.claude.json.lkg`), else the newest valid backup in `~/.claude/backups`; the pane prints `worker.config.repaired` and an outbox `fyi` carries it to the coordinator. If nothing valid exists the launch fails with an `err` outcome (reason `claude-config-unrecoverable`) rather than waiting at the "invalid JSON" dialog.

The trade-off: a container's copy no longer picks up host-side `~/.claude.json` changes (e.g. re-authenticating `claude` on the host) after its first seed. Force a reseed when that's what you want:

```bash
SANDBOX_REFRESH_CLAUDE_CONFIG=1 ./sandbox.sh /opt/work/myproject claude
```

### Foreground-only agents (`SANDBOX_ALLOW_BACKGROUND_TASKS`, `COORDINATOR_ALLOW_BACKGROUND_TASKS`)

> **#607 trial ended ([#715](https://github.com/seanoc5/llm-swarm-runner/issues/715)):** the 2026-10-10 experiment that allowed background tasks by default is over. `SANDBOX_ALLOW_BACKGROUND_TASKS` and `COORDINATOR_ALLOW_BACKGROUND_TASKS` default to `0` (deny) and `WATCH_BG_VIOLATION_SWEEP_SECS` to `60` again. The trial showed that the underlying hang is agents building their own wait loops (a background `until ! pgrep -f "..."; do sleep; done` matches its own command line and never exits), so the rule is also in the prompts: workers wait in the foreground or write an `fyi` outbox note and end the task, and coordinators never wait (slow work goes to a worker; the inbox wakes them). The knobs stay as a per-project opt-out.

Worker containers run claude with `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1` by default ([#301](https://github.com/seanoc5/llm-swarm-runner/issues/301)) — a mechanical backstop for the foreground-only rule in `prompts/worker.md`. This removes the `run_in_background` Bash option entirely (and the silent promote-to-background a foreground command gets when it hits its timeout), because a leaked background poll loop can run for hours after the state it was watching (e.g. a force-pushed-away sha) stops mattering ([#298](https://github.com/seanoc5/llm-swarm-runner/issues/298)).

This defaults to deny and is enforced regardless of `--dangerously-skip-permissions`, since it's an env-var feature switch, not a permission prompt. A project that has a legitimate need for background worker tasks can opt out per-project in `.swarm/.env`:

```bash
# /opt/work/myproject/.swarm/.env  — gitignored
SANDBOX_ALLOW_BACKGROUND_TASKS=1
```

**The coordinator is covered too** ([#383](https://github.com/seanoc5/llm-swarm-runner/issues/383)). `scripts/coordinator-claude.sh` exports the same variable unless `COORDINATOR_ALLOW_BACKGROUND_TASKS=1`. #301 originally covered worker containers only, and the incident that closed that gap was a coordinator: an `until tmux capture-pane -t iss-873 | grep -qE 'APPROVE|BLOCK'; do sleep 20; done` loop, started in the *foreground*, promoted to a background task by the harness, outliving the window it was watching (reaped, so the grep could never match) — ~20 hours before anyone noticed the stray `1 shell` indicator.

The switch shuts three doors, and only the first is reachable by a `PreToolUse` hook: `run_in_background` is dropped from the Bash tool schema; `canAutoBackground` goes false, so a timed-out foreground command is not silently promoted; and the manual/deliver-message backgrounding path errors out. A hook sees the outgoing call, never the harness's later decision to detach it — which is why an operator-side hook alone could not have stopped this.

The trade-off is intentional: a long command **blocks the pane in full view** rather than detaching into an indicator whose output nobody reads. Shell-level detachment written into the command itself (`cmd &`, `nohup`, `setsid`, `disown`, `screen -dm`, `tmux new-session -d`, `at`) is plain bash the harness never parses; that belongs in an operator-side `PreToolUse` hook as a literal-token blocklist.

`coordinator-watch.sh` also runs a periodic fallback sweep (`WATCH_BG_VIOLATION_SWEEP_SECS`, default 60) that scans every `iss-*` worker pane and the coordinator's own pane for the background-shell UI markers Claude Code leaves behind ("Running in the background", "N shells still running" at rest — the exact `WATCH_BG_VIOLATION_PATTERN` / `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS` markers) — coverage of the coordinator's own pane is [#385](https://github.com/seanoc5/llm-swarm-runner/issues/385); the sweep overall catches an opted-out project, a future harness change, or gemini/codex (which have no equivalent env-var switch for either role; the prompt rule remains their only guard). Delivery differs by role: a worker sighting gets a `fyi` message dropped into that worker's own outbox so the coordinator surfaces it on its next wake; a coordinator sighting has no outbox to drop into (see [#383](https://github.com/seanoc5/llm-swarm-runner/issues/383)/[#384](https://github.com/seanoc5/llm-swarm-runner/issues/384) for why `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS` closes this for claude coordinators specifically — this sweep is the backstop for everything else), so it's logged as a `watch.bg_violation` line in `.swarm/events.log` for the coordinator's own per-wake self-check (`prompts/coordinator.md`) to pick up. See `scripts/coordinator-watch.sh`'s header comment for the full knob list.

## Docker Integrations

### Testcontainers / Docker CLI

The host Docker socket (`/var/run/docker.sock`) is mounted automatically when present. Socket write access is actually granted via `--group-add "$(stat -c '%g' /var/run/docker.sock)"` on the `docker run` line in `sandbox.sh` (sandbox.sh:190); `entrypoint.sh` merely registers a group named `docker` with the host's GID (`sudo groupadd -f -g "$DOCKER_GID" docker`, entrypoint.sh:5) so group-name lookups don't warn — it does not add the sandbox user to any group itself. `TESTCONTAINERS_HOST_OVERRIDE=localhost` is set automatically so Testcontainers resolves mapped ports correctly with `--network host`.

`_JAVA_OPTIONS=-Dapi.version=1.45` is also set automatically so Testcontainers' shaded docker-java client negotiates a Docker Engine API version that modern daemons (Docker 25+, minimum API 1.40) will accept — without this, every `@SpringBootTest` using Testcontainers fails with `client version 1.32 is too old`. Override per-invocation with `_JAVA_OPTIONS=-Dapi.version=<other> ./sandbox.sh …`, or per-project via `systemProperty("api.version", "…")` in your `build.gradle.kts` test block (project-level wins, because it's set on the forked test JVM).

### Headless Chrome / browser E2E tests

`google-chrome-stable` is installed in the image (#371), and `CHROME_BIN`, `PUPPETEER_EXECUTABLE_PATH` and `PUPPETEER_SKIP_DOWNLOAD=true` are set so Selenium Manager, Playwright and Puppeteer all find it without downloading a private copy per worker.

This is here to close a CI-vs-sandbox divergence, not as a convenience. GitHub's `ubuntu-latest` runners ship Chrome preinstalled, so a browser E2E test is green on the authoritative merge gate and structurally impossible inside a worker — a worker hitting it cannot distinguish "no browser in this container" from a real regression, so it labels the failure environmental and ships around the gate. Same shape as the missing UTF-8 locale in #323.

No chromedriver is installed on purpose: Selenium Manager (selenium-java 4.6+) and Playwright/Puppeteer resolve a driver matching whatever Chrome is present at test time. Pinning a Chrome/driver pair in the image would drift out of match.

Note that browser tests bound to a **fixed** port (Spring's `WebEnvironment.DEFINED_PORT`, a hardcoded OIDC redirect URI) still collide across concurrent workers: sandboxes run with `--network host`, so every worker container shares one network namespace. Prefer a random port, or run such a suite one worker at a time.

### Rebuilding the Image

```bash
# After Dockerfile changes
docker build -t llm-swarm-runner:latest .

# Force a full rebuild (no cache)
docker build --no-cache -t llm-swarm-runner:latest .
```

## Worker Escape Hatch (Ctrl-Z opens a sibling bash pane)

> **Not a subshell, not a job-control suspend.** Because each worker runs as `docker run` foreground inside its own tmux window, there is no host shell to "drop to". The Ctrl-Z binding instead **splits a new sibling pane next to claude** and runs `docker exec -it … bash -l` against the same worker container. Claude in the original pane is untouched; the new pane shares the worktree, branch, gh auth, and env of the worker it sits beside.

Sometimes you want a plain shell **inside the same container** as a running worker — to inspect the worktree, run a quick `git log`, check `gh pr view`, poke at `node_modules/`, or drop a manual brief into `.swarm/tasks/inbox/`. You don't want to suspend claude (no useful way to resume it from inside a `docker run` foreground), and you don't want to spin up a separate container that wouldn't share the worktree state.

The tmux Ctrl-Z escape hatch handles this: in any `iss-*` window, **Ctrl-Z splits a sibling pane that `docker exec`s into the same worker container as a login shell**. The original pane keeps running claude untouched. The new pane sees the same worktree mount, same git state, same gh auth, same env.

### How it works

Three pieces have to line up:

| Piece | Where |
|---|---|
| Container is started with a deterministic `--name` | `sandbox.sh` (worker mode) |
| `provision-worker.sh` uses the format `swarm-<session>-<window>` | `scripts/provision-worker.sh` |
| Tmux intercepts Ctrl-Z in `iss-*` windows and runs the helper script | `~/.tmux.conf` (you install this) |
| Helper resolves the session/window names and `docker exec`s in | `scripts/tmux-worker-shell.sh` |

### Install (recommended): use the install script

The repo ships a small installer that bakes the correct absolute path to *this* checkout into a managed block in `~/.tmux.conf` and re-sources the config on every running swarm socket:

```bash
./scripts/install-tmux-binding.sh             # install + reload all swarm-* sockets
./scripts/install-tmux-binding.sh --dry-run   # preview the diff first
./scripts/install-tmux-binding.sh --uninstall # remove the managed block
```

The managed block lives between sentinel markers (`# >>> llm-swarm-runner ctrl-z binding (managed by install-tmux-binding.sh) >>>` / `<<<`) so re-running the script is idempotent — it rewrites the block in place rather than appending duplicates. A timestamped backup of `~/.tmux.conf` is taken before any write. If you have a previous manually-pasted copy of the binding outside the managed block, the script warns about it (tmux's last-binding-wins keeps the managed one effective, but you may want to delete the stray).

### Install (manual)

If you prefer to edit `~/.tmux.conf` by hand, paste the block below — also included in [`examples/tmux.conf.example`](../examples/tmux.conf.example):

> ⚠️ **You MUST edit the absolute path below to match where you cloned `llm-swarm-runner`.** If the path is wrong, the sibling pane will appear and immediately die with `bash: line 1: …/tmux-worker-shell.sh: No such file or directory` (exit 127). The install script above sidesteps this by baking in `$SCRIPT_DIR` at install time.

```tmux
# Ctrl-Z dispatch:
#   • iss-* window  → split a sibling bash pane in the same worker container.
#   • coordinator   → toggle a bare-bash scratch pane next to claude.
#   • anywhere else → fall through to normal Ctrl-Z.
#
# >>> EDIT THE TWO PATHS to match your clone of llm-swarm-runner <<<
bind-key -n C-z if-shell -F '#{m:iss-*,#{window_name}}' \
    'split-window -h "/opt/work/llm-swarm-runner/scripts/tmux-worker-shell.sh"' \
    'if-shell -F "#{==:#{window_name},coordinator}" \
        "run-shell \"/opt/work/llm-swarm-runner/scripts/coord-scratch-toggle.sh\"" \
        "send-keys C-z"'
```

**Why the helper script?** tmux's `if-shell -F` expands `#{...}` formats in its *condition*, but `split-window`'s shell-command argument is passed **literally** — no format substitution. An earlier version of this binding put `#{session_name}` and `#{window_name}` directly in the `docker exec` line; those reached docker unexpanded as the literal container name `swarm-#{session_name}-#{window_name}`, which never matched a real container, so the new pane died with exit 1 every time. The helper sidesteps the limitation by resolving the names at run time via `tmux display-message -p -t "$TMUX_PANE"` (which *does* expand formats) before exec-ing into docker.

After editing the config manually, reload it on every running swarm socket (each swarm uses its own tmux server `tmux -L swarm-<repo>`, so reloading the default socket alone leaves existing swarms unchanged):

```bash
tmux source-file ~/.tmux.conf      # default socket
for s in /tmp/tmux-$(id -u)/swarm-*; do
    tmux -L "$(basename "$s")" source-file ~/.tmux.conf
done
tmux list-keys -T root | grep C-z  # expect a binding here — if empty, the source-file didn't take
```

### Using it

1. Attach to a swarm session and select an `iss-N` window.
2. Press **Ctrl-Z**. A new pane splits to the right with a `bash -l` prompt inside the same container.
3. Do whatever — `git log`, `ls .swarm/tasks/`, `gh pr view`, etc.
4. When done, `exit` to close the helper pane. Claude in the original pane is unaffected.

### Coordinator scratch pane (same key, different window)

In the `coordinator` window, Ctrl-Z does **not** open a container shell — it toggles a **bare-bash scratch pane** next to claude, started in the repo root. No worktree, no docker, just a shell for the ad-hoc commands the coordinator occasionally suggests running on the host.

1. In the coordinator window, press **Ctrl-Z**. A pane splits to the right with a plain bash prompt in the repo root.
2. Press **Ctrl-Z** again from anywhere in the window (including from the scratch pane itself) to close it.

The scratch pane is identified by its tmux pane title (`coord-scratch`), so the toggle is index-free — it works regardless of how panes have been reordered or zoomed. Each toggle-open spawns a fresh shell, so don't rely on it to preserve state across closes; if you need a long-lived bash with history, use the bare-bash pane in the `util` window instead.

### Gotcha: config edited but not loaded

If you edit `~/.tmux.conf` while a tmux server is already running, **the binding does not take effect until you source the file**. Symptom: Ctrl-Z in an `iss-*` window suspends claude inside the container and prints "Claude Code has been suspended. Run `fg` to bring Claude Code back" — but since the foreground process in that window is `docker run`, there's no host-side shell to type `fg` into.

Recovery:

```bash
# Resume the suspended claude process directly inside the container
docker exec swarm-<session>-iss-N bash -c 'pkill -CONT -f claude'

# Then load the binding so this doesn't happen again
tmux source-file ~/.tmux.conf
tmux list-keys -T root | grep C-z
```

See also: [Troubleshooting → Ctrl-Z accidentally suspended claude](./troubleshooting.md#ctrl-z-accidentally-suspended-claude-inside-a-worker).

## Peering at Workers from the Host (capture-pane)

> Architectural background for *why* this works lives at [overview → "Tmux as substrate"](./llm-swarm-runner-overview.md#tmux-as-substrate-not-just-a-ui). Security implications at [security → "Tmux Scrollback Exposure"](./security.md#tmux-scrollback-exposure). This section is the operational how-to.

Because every agent runs in a tmux pane (not a detached background process), the coordinator pane and every worker pane have **host-readable scrollback** for the life of the session — even after the agent inside has exited. `llm-start.sh` sets a 50000-line scrollback and keeps `[dead]` panes around on non-zero exit (`remain-on-exit failed`) on the swarm's tmux socket automatically, so post-mortem inspection of a crashed worker works without rerunning anything and without any manual tmux config.

### The one command you'll actually use

```bash
tmux -L swarm-<repo> capture-pane -t llm-<repo>:iss-<N> -p -S -50000
```

- `-L swarm-<repo>` selects the per-repo tmux server (each swarm uses its own socket — see [tmux-cheatsheet.md](./tmux-cheatsheet.md)).
- `-p` prints to stdout (pipeable to `grep`, `less`, `tee`, an LLM, whatever).
- `-S -50000` includes the full retained scrollback rather than only what's currently visible.

Example — find which worker hit a particular error:

```bash
for w in $(tmux -L swarm-fand-etl list-windows -t llm-fand-etl -F '#W' | grep '^iss-'); do
    echo "=== $w ==="
    tmux -L swarm-fand-etl capture-pane -t "llm-fand-etl:$w" -p -S -50000 \
        | grep -i 'lazyinitialization\|ParseException' || echo "(no match)"
done
```

### What the coordinator does with this today

The host-native coordinator has unrestricted access to the swarm tmux socket. Cross-agent coordination is still primarily file-based via `.swarm/tasks/done/<id>.json` outcomes and GitHub PR state, but [`prompts/coordinator.md`](../prompts/coordinator.md) now explicitly blesses read-only `capture-pane` as a diagnostic fallback (its "Never `tmux send-keys`" section, `coordinator.md:99`) and its status-update procedure checks pane scrollback when a window closed with no PR (`coordinator.md:107`). Two of the three capabilities once listed here as latent are now shipped tooling, not prompt behavior:

- **Stuck-worker detection is shipped**: `scripts/check-stuck-workers.sh` captures each `iss-*` pane, strips ANSI, and pattern-matches it into one of eight states (`IDLE-PARKED`, `ACTIVE`, `EXITED-IDLE`, `CONTEXT-LARGE`, `EXIT-CONFIRM-PENDING`, `UNKNOWN`, `DEAD-PANE`, `ORPHANED-CONTAINER`). Recovery, when the worker is idle over its context threshold, is a real `/compact` injection via `coordinator-watch.sh`'s `WORKER_AUTO_COMPACT` (below) — an engineered, idle-gated `send-keys`, not a coordinator LLM improvising one. See [`docs/tmux-as-channel.md`](./tmux-as-channel.md) §1c for the full argument on why that distinction matters.
- **Cross-worker failure grep remains a manual pattern** — the loop shown earlier in this section (`for w in ... capture-pane ... | grep`) is the closest thing shipped; nothing automates "grep every worker for the same error" on a timer yet.
- **Transcript replay into a follow-up brief is still unbuilt** — a failed worker's transcript still has to be read and summarized by hand into a `requeue.sh` brief.

### What workers can't do

Workers cannot use `tmux capture-pane` to read the coordinator or sibling workers — their containers don't bind-mount the host tmux socket. If you need cross-worker visibility *from inside a worker*, the alternative paths are `docker exec` / `docker logs` (because `/var/run/docker.sock` is mounted), or the shared filesystem under `.swarm/tasks/`. Both have their own risk profiles; see [security.md](./security.md).

## Long-lived coordinator: context monitoring

The default flow keeps the coordinator Claude Code session running across many worker dispatches — provisioning, watching, reporting outcomes, resuming the next wave — for hours or days at a stretch. The cross-coordination memory is valuable: which workers are doing what, which PRs are mid-review, what the user just asked about last turn. But a single Claude session that lives that long accumulates context bloat, and somewhere above ~120k tokens (a soft, model-and-task-dependent boundary often referred to as the "stupid zone") the model starts to lose focus on the actual work in front of it.

Two related observations make this worse than it sounds:

1. **Claude Code's built-in auto-compact defaults to the full model window.** Since Claude Code 2.1.x the window *is* tunable — `/autocompact <tokens>`, the `autoCompactWindow` key in `settings.json`, or the `CLAUDE_CODE_AUTO_COMPACT_WINDOW` env var — but the default for Opus 5.5 / Sonnet 5 is their native 1M, so the cutover (window − 13k) sits near 987k and a worker can cruise through the whole degradation band without it firing. The env var does not reach sandboxed workers (`sandbox.sh` passes no `CLAUDE_*` vars); the settings key does, because `~/.claude` is bind-mounted into every worker. On this host it is pinned at `220000` (cutover ≈207k, summary pre-computed from ≈176k) as of 2026-09-24, and the watcher thresholds below (`AUTO_COMPACT_THRESHOLD_TOKENS`, `WORKER_COMPACT_THRESHOLD_TOKENS`, effective 250k cap) are the backstop rather than the primary trigger. `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` is a test hook that can only *lower* the cutover (percent 1–100; `0.95` means 0.95%, which compacts every turn) — leave it unset.
2. **There is no built-in visual indicator of context usage.** `/context` works, but it's a slash command you have to type. If you don't type it, you don't see context % until auto-compact fires — by which point degradation has already happened.

The fix is operator-side instrumentation, not architectural change. The long-lived coordinator is the right design; what it needs is a context-window gauge in the statusline so you can see drift coming.

### Statusline with context indicator

`scripts/statusline-with-context.sh` is a Claude Code statusLine command that renders:

```
opus · spring-search-tempo · ctx: 195k/1M (19%)
```

— model, working-dir basename, and context-window usage. To install (per-user), add to `~/.claude/settings.json`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "/opt/work/llm-swarm-runner/scripts/statusline-with-context.sh"
  }
}
```

(`/opt/work/llm-swarm-runner` is this repo's path in the reference swarm deployment — adjust to wherever you cloned it. Or symlink the script under `~/.claude/` and reference that path — your call.) Restart Claude Code for the change to take effect.

The script also writes the raw stdin JSON payload to `$STATUSLINE_PROBE` (default `${XDG_RUNTIME_DIR:-/tmp}/claude-statusline-$UID.json`) on every render. This is intentional — the first version of the script tries several plausible jq paths for the context fields because Claude Code's statusLine JSON schema isn't documented exhaustively; the dump lets you confirm which path is actually used in your build. Once you see `ctx: <something>k/<something>M (<n>%)` rendered correctly, the probe has served its purpose; if you see `ctx: ?`, inspect the dump and either update the script or report back so the fallback paths can be tightened.

### Compact discipline

This used to be purely a prompt convention (the coordinator LLM checking its own `ctx` reading and choosing to `/compact`); it's now also automated. `coordinator-watch.sh`'s `AUTO_COMPACT` (default on) injects a real `/compact` into the coordinator pane itself — the same idle-gated `send-keys` mechanism `WORKER_AUTO_COMPACT` generalizes to worker panes below — before waking a long-lived coordinator that's over `AUTO_COMPACT_THRESHOLD_TOKENS` (default 150k). The prompt-level discipline below still applies as a second line of defense and for the user-facing status indicator:

- **On every coordinator wake** (the `coordinator-watch.sh` re-trigger after a worker finishes), check the statusline `ctx` reading before processing the wake event; if it's > 60%, run `/compact` first. The just-completed worker is done; there's no live in-flight reasoning to preserve.
- **On every status report to the user,** the coordinator can include a one-line `ctx: 195k/1M (19%) — healthy` indicator so you don't have to ask.

If you don't want to keep the coordinator long-lived, the alternative is the **reset-after-each-coordination** flow — `/clear` (or exit and re-invoke `llm-start.sh`) after each batch. You lose the cross-coordination memory but you also never have to think about context drift. The trade-off is yours; the long-lived path is the default because the memory is usually worth more.

### Worker auto-compact

Everything above is about the coordinator's own session. Workers have the same problem, and arguably a worse one: `AUTO_COMPACT` above only watches the `coordinator` pane, and Claude Code's built-in auto-compact keys off *context-window fill*, not absolute token count. A worker running a model with a native 1M context window (Sonnet 5, the default worker model — see `.env.example`'s `WORKER_MODEL`) can cruise past 400k+ tokens without the built-in trigger ever firing, sitting deep in the "stupid zone" the whole time.

`coordinator-watch.sh` (issue #226) generalizes the same pattern to every `iss-*` worker window via `WORKER_AUTO_COMPACT` (on by default). The mechanism differs from the coordinator's in one important way: a worker's statusline probe file is written *inside* its docker container, to a path the host genuinely cannot see (no `/tmp` or `$XDG_RUNTIME_DIR` bind-mount). So instead of reading a probe file, it parses the rendered statusline text straight out of `tmux capture-pane` — the same `ctx: <used>/<total> (<pct>%)` line `statusline-with-context.sh` renders, since that script is installed per-user (`~/.claude/settings.json`) and gets bind-mounted into every worker container the same way it renders in the coordinator's own pane.

On its own timer (`WORKER_COMPACT_SCAN_SECS`, default 30s), it sweeps every `iss-*` window and, for any that's idle at its REPL prompt (not mid-turn — workers idle between tasks the same way the coordinator idles between wakes) and over threshold, injects a real `/compact` and follows it with a short "continue your task" nudge once compaction finishes. A worker whose worktree already has an open PR (per its `.swarm/tasks/status/<task_id>.json`) gets a raised threshold (`WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS`, default 300k vs. the normal 150k) — a worker that's already at wrap-up phase may be about to land, and compacting it over a small overage just costs a needless pause.

Known limitation: this only catches workers idling *between* turns. A single marathon turn offers no idle window until it ends. See `coordinator-watch.sh`'s header comment for the full knob list (`WORKER_AUTO_COMPACT`, `WORKER_COMPACT_THRESHOLD_TOKENS`, `WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS`, timeouts, `WORKER_COMPACT_NUDGE_PROMPT`, etc.) and `worker_compact_pass()`'s implementation comments for the rest of the design rationale.

Both the coordinator and worker paths also refuse to inject `/compact` at all when the pane's context-window size can't be confirmed (`AUTO_COMPACT_REQUIRE_WINDOW`/`WORKER_COMPACT_REQUIRE_WINDOW`, default on) — issue #296, closing an incident where a long-lived watcher pane misfired `/compact` at just 16% context (see [troubleshooting.md](./troubleshooting.md#watcher-pane-misbehaving-after-a-long-lived-session-issue-296) for the `--check-stale` diagnostic that catches the stale-daemon half of that incident). This check deliberately never second-guesses a threshold that already scaled correctly against a known window size — only the case where the window is unknown and the threshold silently fell back to a flat number.

## Triage Workflow

> **Tip:** the triage cycle ends with you merging the READY PRs — which routinely means resolving conflicts because main moved while workers ran. [`VCS/git-github.md`](./VCS/git-github.md) is a focused crib sheet for that step, especially the "resolving conflicts in a PR" section.

A pattern that recurs whenever a swarm of workers has been running for a while: their tmux session dies (reboot, accidental kill, ssh hang-up), but their worktrees + branches + queue state survive on disk. You come back to N abandoned worktrees and need to decide, per worktree, whether to merge / abandon / continue.

The four-tool kit is built for exactly this:

| Helper | Used for |
|---|---|
| `llm-start.sh "<prompt>"` | Wake the coordinator with a custom prompt |
| `provision-worker.sh <issue>` | Create a fresh worktree + queue + listener |
| `requeue.sh <issue\|wt-path> <brief>` | Drop a follow-up brief into an existing worker's queue |
| `kill-worktree.sh <issue>` | Remove worktree, branch, and tmux window |

### The triage cycle

1. **Wake the coordinator** with a read-only triage prompt → get a markdown table of verdicts.
2. **Sanity-check the verdicts yourself** (30 seconds of `git log` per worktree).
3. **Act on each verdict** using the helper scripts (commands below).
4. **Revive listeners** for any worktrees that need a follow-up worker invocation.

### Read-only triage prompt

Use `COORDINATOR_CMD=claude` for this — claude streams tool calls cleanly to the pane and isn't subject to the `$(...)` block that gemini's `run_shell_command` enforces.

```bash
cd /opt/work/myproject
COORDINATOR_CMD=claude $LLM_SWARM_DIR/llm-start.sh "$(cat <<'EOF'
Triage the existing worker worktrees. READ-ONLY — do NOT push, do NOT
open PRs, do NOT merge, do NOT close issues, do NOT remove worktrees,
do NOT provision new workers.

For each worktree printed by $LLM_SWARM_DIR/scripts/list-own-worktrees.sh
(never a raw ../wt-issue-* glob — under flat grouping that would also
match a sibling project's swarm sharing this parent dir; see issue #357):

1. git -C <wt> log --oneline master..HEAD          (commits made)
2. git -C <wt> diff --stat master..HEAD            (scope of changes)
3. cat <wt>/.swarm/tasks/done/*.json | tail -n 1   (latest outcome)
4. gh issue view <N>                               (the issue)

Decide one verdict per worktree:

- READY:        work matches issue, looks correct, recommend pushing + PR.
- NEEDS_REVIEW: work was done but you have a concern (scope creep,
                missing tests, conflicts with PRs that landed on master
                while the worker ran). Flag the specific concern.
- PARTIAL:      real attempt that didn't complete. Recommend a
                follow-up brief outlining what's missing.
- ABANDON:      work is wrong / off-target / superseded by a merged PR.
                Recommend deletion (do NOT execute deletion).

Output ONE markdown table:

  issue | branch | commits | files-touched | verdict | one-sentence reasoning

After the table, list any worktrees with NO .swarm/tasks/done/*.json
(older pre-v2 worktrees) — verdict relies on git log + diff alone for those.
EOF
)"
tmux -L swarm-$(basename $PWD) a -t llm-$(basename $PWD)
```

(Or run `scripts/list-swarms.sh` for a ready-to-paste attach command with the right socket.)

### Acting on each verdict

#### READY → push + open PR

If you trust the verdict, this is one push + one `gh pr create` per worktree:

```bash
WT=/opt/work/myproject/../wt-issue-N
BRANCH=$(git -C "$WT" branch --show-current)
git -C "$WT" push -u origin "$BRANCH"
gh -R <owner>/<repo> pr create \
    --base master --head "$BRANCH" \
    --title "[swarm] <short summary> (closes #N)" \
    --body-file "$WT/.swarm/tasks/done/<id>.md"   # the original brief is fine as PR body
```

If the coordinator's READY list is short, do them by hand. If it's long, you can ask the coordinator to do this in a follow-up wake — just give it the explicit "for each READY in the table, push and PR" prompt (the *permissive* triage variant).

#### NEEDS_REVIEW → surgical re-do brief

The worker's branch contains a mix of valuable new work AND stale changes that conflict with master (because master moved while the worker ran). Drop a brief telling a fresh worker to reset and re-apply only the salvageable parts:

```bash
cat <<'BRIEF' | $LLM_SWARM_DIR/scripts/requeue.sh N -
## Surgical re-do for issue #N

Your earlier work added <X valuable thing> AND a rewrite of <Y> that
has since been merged via PR #M.

Reset this branch to current origin/master and keep ONLY the X work.
DO NOT touch Y.

Steps:
1. git fetch origin
2. git reset --hard origin/master
3. Re-apply only the X work.
4. Run the test suite to verify against current master.
5. Push and PR titled "[swarm] <new title>".

If X doesn't compile/pass against current master (APIs changed, etc.),
STOP and report what broke — don't try to "fix" surrounding code.
BRIEF
```

`requeue.sh` also prints a hint if no listener tmux window is currently polling — see [Reviving listeners](#reviving-listeners-after-a-tmux-session-is-killed) below.

#### PARTIAL → follow-up brief listing what's missing

Same shape as NEEDS_REVIEW, but the brief just enumerates the remaining scope:

```bash
cat <<'BRIEF' | $LLM_SWARM_DIR/scripts/requeue.sh N -
## Follow-up to your prior work on issue #N

You completed <subset>. The issue scope was <full set> — <remainder> remains:

- <item 1>
- <item 2>
- ...

Same conventions as last time. Stop and ask if any item has unusual
setup. When done, push and open a PR titled "[swarm] <full-scope title>".
BRIEF
```

#### ABANDON → clean removal

```bash
# single
$LLM_SWARM_DIR/scripts/kill-worktree.sh N

# batch
for issue in <list>; do
    $LLM_SWARM_DIR/scripts/kill-worktree.sh "$issue"
done
```

`kill-worktree.sh` prints `<commits ahead, M uncommitted>` before deletion, and saves anything not already on a remote (unpushed commits as a git bundle, edits as a patch, untracked files as a tarball) to `<project>/.swarm/reaped/iss-N-<UTC>.*` with a `.saved.txt` manifest holding the restore commands. Restore:

```bash
git fetch <project>/.swarm/reaped/iss-N-<UTC>.bundle refs/heads/fix/issue-N:refs/heads/rescue/issue-N
git worktree add ../rescue-issue-N rescue/issue-N      # or: worktree add -b rescue/issue-N ../rescue-issue-N <head from .saved.txt>
git -C ../rescue-issue-N apply <project>/.swarm/reaped/iss-N-<UTC>.patch
tar -xzf <project>/.swarm/reaped/iss-N-<UTC>.untracked.tgz -C ../rescue-issue-N
```

The watcher's autoclose keeps a worktree that has such work for `SWARM_REAP_GRACE_SECS` (default 4h) before removing it; `kill-worktree.sh N --now` removes it at once.

### Reviving listeners after a tmux session is killed

When the tmux session dies, worktrees survive but listeners don't. To pick up where you left off — remembering that swarm sessions live on the **per-project socket** (`-L swarm-<project>`), so bare `tmux` commands against your default server won't see them:

```bash
cd /opt/work/myproject
SOCKET="swarm-$(basename $PWD)"
SESSION="llm-$(basename $PWD)"

# 1. Recreate the session if needed (status-only prompt — read-only).
#    A leftover ORPHAN socket file from the dead server is fine: llm-start.sh
#    targets the socket itself, and tmux unlinks a stale socket on server start.
tmux -L "$SOCKET" has-session -t "$SESSION" 2>/dev/null || \
    NON_INTERACTIVE=1 $LLM_SWARM_DIR/llm-start.sh \
        "Status check ONLY — list worktrees and recent outcomes."

# 2. Spawn a listener window per worktree you'll act on
for issue in <list>; do
    WT=$(dirname $PWD)/wt-issue-$issue
    [ -d "$WT" ] || continue
    tmux -L "$SOCKET" list-windows -t "$SESSION" -F '#W' 2>/dev/null | grep -qx "iss-$issue" || \
        tmux -L "$SOCKET" new-window -d -t "$SESSION" -n "iss-$issue" \
            "$LLM_SWARM_DIR/sandbox.sh $WT listener"
done

# 3. Verify
tmux -L "$SOCKET" list-windows -t "$SESSION"
```

Now `requeue.sh <issue> -` drops will be picked up within ~2 seconds.