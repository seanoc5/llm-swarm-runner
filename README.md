# LLM Swarm Runner

*Multi-agent dev sandbox orchestrating coding agents in parallel tmux panes and isolated git worktrees.*

[![CI](https://github.com/seanoc5/llm-swarm-runner/actions/workflows/tests.yml/badge.svg)](https://github.com/seanoc5/llm-swarm-runner/actions/workflows/tests.yml) [![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

**TL;DR:** llm-swarm-runner points Claude Code, Gemini CLI, Codex CLI, or Antigravity CLI at your GitHub issue backlog and lets a pool of sandboxed agents chew through it in parallel — each in its own git worktree, each in a Docker container, all visible live in tmux. You stay in the driver's seat; the swarm handles the parallelism, the isolation, and the bookkeeping.

A local-first **Claude Code swarm runner** for your own GitHub backlog.

A coordinator agent — a persistent interactive Claude REPL by default, one-shot for Codex or headless Claude/Gemini runs — triages open issues, provisions isolated workers in **git worktrees**, and an event-driven watcher tops the swarm up as issues finish. Workers run in Docker sandboxes with `--network host`, so they can talk to your local Postgres, Spring Boot, etc. exactly as you do. Tmux gives you live observation of every worker.

Also works as a single-agent sandbox if you don't want the swarm — `sandbox.sh <project> codex` gives you a safer shell around one agent. Supports **Claude Code**, **Gemini CLI**, **Codex CLI**, **Antigravity CLI**, and **promptfoo**.

## Show me first

> A ~75–90 second demo lives in [`scripts/demo-driver.sh`](./scripts/demo-driver.sh) — it
> spawns a clean swarm against this repo's own backlog so you can see the
> coordinator-worker pattern run end-to-end (dispatch → worker code → 🟢 low self-merge → PR list)
> without setting up your own project.

> ⚠️ **This is NOT a security boundary against a hostile / compromised agent.**
> The container runs with `--network host`, mounts `/var/run/docker.sock` for Docker-out-of-Docker, mounts `~/.claude` and `~/.codex` rw (plus `~/.ssh` ro only with `SANDBOX_SSH=1`), and the agents run with backend-specific auto-approval flags. A sufficiently-capable agent inside the container can spawn sibling containers with `-v /:/host`, exfiltrate your gh token, push to your repos, etc. Treat the agents as **trusted-but-fallible**, not as adversaries. See [`docs/security.md`](./docs/security.md) for blast-radius details.

## Who this is for / not for

**For you if:**
- You already use Claude Code, Gemini CLI, or Codex CLI and want to run several in parallel against real backlogs.
- You'd rather observe workers live in tmux than rely on a hosted dashboard.
- You're OK accepting "trusted-but-fallible agent" as the threat model (see [`docs/security.md`](./docs/security.md)).

**Not for you if:**
- You need agent isolation strong enough to run untrusted / adversarial models.
- You want a managed or hosted orchestrator — this is local-first and BYO-machine.
- You don't already have Docker running and `gh` authenticated on the host.


## Why this instead of Claude Code's built-in swarms?

Fair question — Claude Code ships subagents, workflow orchestration, and
cloud agents natively, and for a single-repo burst of parallel work inside
one session, **native is simpler and you should use it**. This project is
the layer *above* sessions:

- **The queue is GitHub, not a context window.** Issues in, risk-rated PRs
  out. Coordinator, watcher, and every worker can die or be upgraded
  mid-flight; the state survives because it was never in anyone's context.
- **Workers are full sessions, not subagents** — own context, own lifetime,
  attachable in tmux mid-task, running for days across multiple projects on
  one subscription.
- **Integration is human-gated by protocol**: 🟢/🟡/🔴 blind-merge risk
  ratings, fresh-context self-review, reviewer≠author separation, explicit
  merge verbs.
- **Workers are cross-vendor** (Claude Code, Gemini CLI, Codex CLI under one
  coordinator) and their behavior is plain versioned text you can tune
  (`prompts/worker.md`, `.swarm-policy.md`).

The honest trade-off: this costs infrastructure (tmux, Docker, watchers)
and carries TUI-scraping brittleness that native capabilities don't have.
Full evaluation, including the claims that did **not** survive scrutiny:
[ADR 0004](./docs/adr/0004-positioning-vs-native-claude-code-swarms.md).

---

## Contents

- [Why this instead of Claude Code's built-in swarms?](#why-this-instead-of-claude-codes-built-in-swarms)
- [Documentation Index](#documentation-index)
- [Requirements](#requirements)
- [Quick Start](#quick-start)
  - [Prerequisites](#1-prerequisites)
  - [Install](#2-install)
  - [Run Autonomous Swarm (Recommended)](#3-run-autonomous-swarm-recommended)
  - [Run Manual Sandbox (Single Agent)](#4-run-manual-sandbox-single-agent)
- [Features at a glance](#features-at-a-glance)

---

## 📚 Documentation Index

For deep-dives into specific topics, please refer to the reference documentation:
- 🏗️ [**Architecture & Orchestration**](./docs/architecture.md) - Learn how the Coordinator -> Worker pattern uses Git worktrees to run multiple agents in parallel.
- ⚙️ [**Advanced Usage**](./docs/advanced-usage.md) - Manual worktree setup, Testcontainers, `.sandbox-env`, and custom bind mounts.
- 🛡️ [**Security Considerations**](./docs/security.md) - Understand the blast radius and the risks of `--yolo` / Docker-out-of-Docker.
- 🚑 [**Troubleshooting**](./docs/troubleshooting.md) - Fix common SSH, `gh` auth, and networking errors.
- 🪟 [**tmux Cheatsheet**](./docs/tmux-cheatsheet.md) - Attach/detach, multi-client handling, capture-pane for diagnostics, and other commands you'll actually use with the swarm.
- 🐱 [**Terminal Emulators**](./docs/terminal-emulators.md) - Which terminal to attach with, and why it matters. kitty (or ghostty/wezterm) is recommended — it's the only way to get Shift+Enter as a newline in Claude workers, plus desktop notifications and OSC 52 over SSH. Covers the config, and an honest look at the kitty/tmux feature overlap: kitty's author considers multiplexers an anti-pattern, but tmux's session persistence across disconnects is exactly what the swarm is built on.
- 🌿 [**Git & GitHub Tips**](./docs/VCS/git-github.md) - Crib sheet for swarm-flavored git/`gh`: resolving conflicts when merging worker PRs, recovery recipes, pointers to authoritative references (ohshitgit, Pro Git, etc.). Aimed at users whose git skills are thinner than their swarm-orchestration skills.
- 🗺️ [**Level-5 Roadmap**](./docs/level-5-roadmap.md) - Phased plan for hardening the swarm toward fully autonomous "level 5" agentic workflows: structured project capabilities, judge workers, dependency graphs, sandbox profiles. Pairs with [PRD 0001](./docs/prd/0001-structured-capabilities.md) and [ADR 0003](./docs/adr/0003-capabilities-yaml.md).
- 🎬 [**Demo Recording**](./docs/demo-recording.md) - End-to-end recipe for capturing the ~75-second demo with SimpleScreenRecorder: capture-rect setup, pre-flight, recording steps, post-processing via `scripts/edit-demo.sh`. Run `scripts/demo-record-setup.sh` once to tune SSR settings. Current shot list + narration: [demo-script-2026-08.md](./docs/demo-script-2026-08.md).

---

## Requirements

Host-side tools you'll need before running the swarm:

- `tmux` — session multiplexer (for live observation of workers)
- `gh` — GitHub CLI, authenticated
- `docker` — for sandboxed workers
- One of `claude` (Claude Code), `gemini`, or `codex` CLI — for the coordinator
- `git` — >= 2.20 for worktree support

---

## 🚀 Quick Start

### 1. Prerequisites
- Docker installed and running.
- `gh` CLI authenticated on the host.

### 2. Install
```bash
git clone git@github.com:seanoc5/llm-swarm-runner.git
cd llm-swarm-runner
scripts/build-image.sh   # docker build with a Dockerfile-hash label (see sandbox.sh drift warning)

# One-time host-side setup (idempotent; re-run after gemini-cli upgrades).
# At the end it prints the recommended LLM_SWARM_DIR + PATH exports for
# your shell rc — copy them into ~/.bashrc / ~/.zshrc.
./scripts/setup.sh
```

The clone path is up to you — every script self-locates via `BASH_SOURCE`, so `git clone … && cd … && ./llm-start.sh` works from anywhere. Setting `LLM_SWARM_DIR` in your shell rc is only needed when you run scripts from outside the repo or via wrappers that don't preserve the path.

`scripts/setup.sh` symlinks the system `rg` into the path `@google/gemini-cli` looks for (the npm package omits its bundled binary). Without it gemini logs `Ripgrep is not available. Falling back to GrepTool.` on every run and uses a slower built-in matcher.

For tab-completion of `llm-start.sh` flags (and the helper scripts), add this line to your `~/.bashrc`:

```bash
. "$LLM_SWARM_DIR/completions/llm-swarm-runner.bash"
```

`setup.sh` prints this hint at the end of its run.

### 3. Run Autonomous Swarm (Recommended)
Let the coordinator triage your backlog and provision worker agents.

```bash
# Navigate to any project you want to work on
cd /opt/work/myproject

# Bootstrap the coordinator (claude default; COORDINATOR_CMD=codex to use Codex)
# First time in a project (no .swarm/ yet)? Add --init. Target another repo root with -C <dir>.
$LLM_SWARM_DIR/llm-start.sh --init "Optional initial prompt; default: run startup checklist"
```
The target must be a git repo root; a missing `.swarm/` without `--init`, a non-git dir or a subdirectory exits 2 before anything starts.
This creates a dedicated `tmux` session, runs the coordinator in Window 1 with the prompt you supplied (default: survey GitHub issues + provision workers), and spawns isolated worker agents in dockerized git worktrees, one per dispatched issue.

**Common CLI flags** (full list in `./llm-start.sh --help`):

```bash
./llm-start.sh -w                            # one-shot + auto top-up watcher
./llm-start.sh --yolo                        # unattended sprint mode (see --help)
./llm-start.sh --max-workers 8 --watch       # 8 workers with watcher
./llm-start.sh --include-others              # claim teammates' tickets too
./llm-start.sh --target-available 0          # disable auto-issue-creation
./llm-start.sh -h                            # full reference
```

Precedence is the standard chain: **flag > shell env > `<project>/.swarm/.env` > `<sandbox>/.env` > `<sandbox>/.env.example`**. Anything you can do via flag is also doable via env var (and vice-versa for the cap/filter subset). Flags exist for ergonomics; env vars exist for durability + subprocess inheritance.

**Common env-only knobs** (no flag equivalent — set per-invocation or in shell rc):

```bash
# Run the claude coordinator one-shot (-p, exits after each prompt) instead
# of the default resident interactive REPL
COORDINATOR_HEADLESS=1 ./llm-start.sh "..."

# Use the gemini coordinator instead of the claude default (strips
# ANTHROPIC_API_KEY for claude so Max OAuth is used; N/A for gemini)
COORDINATOR_CMD=gemini ./llm-start.sh "..."

# Run a one-shot Codex coordinator; model defaults to your Codex CLI config
COORDINATOR_CMD=codex ./llm-start.sh "..."

# Use Codex workers behind any coordinator
WORKER_CMD=codex WORKER_HEADLESS=1 ./llm-start.sh "..."

# Use Antigravity CLI for either role. Workers need GEMINI_API_KEY in the
# environment or <project>/.sandbox-env; the image sets its Gemini provider.
COORDINATOR_CMD=agy COORDINATOR_HEADLESS=1 WORKER_CMD=agy WORKER_HEADLESS=1 ./llm-start.sh "..."

# Override the coordinator model (defaults: claude -> opus, an alias that
# tracks the newest Opus;
# gemini -> gemini-2.5-flash; gemini-3-flash-preview is known-broken for
# the coordinator's multi-step tool use, don't use it here)
COORDINATOR_MODEL=claude-sonnet-5 ./llm-start.sh "..."
```

Full env-var reference in [`docs/llm-swarm-runner-overview.md`](./docs/llm-swarm-runner-overview.md#env-vars).

#### How the coordinator works

The coordinator is a lightweight triage agent, not a supervisor daemon. Codex
and headless Claude/Gemini runs are one-shot; interactive Claude is the default
and accepts follow-up prompts in its existing REPL:

1. You invoke `llm-start.sh "<what you want done>"` (or no prompt for the default checklist).
2. The coordinator reads project state (`git`, `gh`) and provisions any workers needed.
3. Workers continue asynchronously in their own `tmux` windows — they don't need the coordinator alive to do their work.
4. When you want a status check or another action, **invoke `llm-start.sh` again** with a follow-up prompt — e.g. `llm-start.sh "Check worker progress and review any open PRs"`.

Codex intentionally uses one-shot `codex exec` coordination. It re-derives
state from disk on every wake, which keeps repeated watcher-triggered runs
focused and scriptable.

##### Automating the loop

The sandbox ships a built-in event-driven supervisor: `coordinator-watch.sh`. It's **on by default** — `llm-start.sh` spawns it as a second pane in the always-created `util` window (next to a bare shell), watching every worker's `.swarm/tasks/done/` dir and waking the coordinator each time an outcome JSON appears (debounced by `DEBOUNCE_SECS`). Set `WATCH=0` to disable it.

```bash
./llm-start.sh                   # coordinator + watcher in one session (default)
WATCH=0 ./llm-start.sh           # coordinator only, no watcher pane
```

The watcher's default wake prompt is **top-up mode**: triage finished work, then refill alive workers toward `MAX_WORKERS` from the AVAILABLE backlog. To revert to the conservative "triage-only, don't dispatch" behavior, set `WAKE_PROMPT="..."` to your own text.

Beyond wake-on-finish, the watcher runs several other default-on behaviors — each with an env var to turn it off:

| Feature | Env var (default) | What it does |
|---|---|---|
| Finalized-worker autoclose | `WATCHER_AUTOCLOSE=1` | Reaps (window + worktree + branch) workers whose PR is MERGED (or MERGED/CLOSED with `WATCHER_AUTOCLOSE_MODE=finalized`) before each wake, plus a 60s poll backstop and a 1hr orphan-worktree sweep. |
| Check-on-done | `WATCH_CHECK_ON_DONE=1` | Runs the project's acceptance check in a pane of the worker's `iss-N` window the moment it signals done. One check per issue; the pane closes on pass and stays on fail. Logs in `.swarm/checks/`. |
| Coordinator auto-compact | `AUTO_COMPACT=1` | Injects a real `/compact` into a long-lived coordinator pane before waking it, once it's over `AUTO_COMPACT_THRESHOLD_TOKENS`. |
| Worker auto-compact | `WORKER_AUTO_COMPACT=1` | Same idea, generalized to every idle `iss-*` worker window over threshold. |

Full knob reference (including `WATCH_PR_POLL_SECS`, `WATCH_ORPHAN_SWEEP_SECS`, and the `*_COMPACT_*` family) is in [`docs/llm-swarm-runner-overview.md`](./docs/llm-swarm-runner-overview.md#coordinator-watchsh--event-driven-coordinator-wake-ups).

Other automation paths if you want them:

- **Time-based:** add a `cron` / `systemd --user` timer running `llm-start.sh "Check status; advance any stalled workers"` every 15min — usually unnecessary if the watcher is on.
- **Nightly full tests:** `scripts/nightly-full-tests.sh` runs each project's slow lanes (integration, e2e, …) serially in a throwaway clone of origin's default branch, pauses new spawns host-wide while it runs, and files failures to a per-repo tracking issue. Lanes go in `nightly-repos.conf` (template: `examples/nightly-repos.conf.example`); timer units are in `examples/systemd/`. The timer is `Persistent=true`: a night missed because the host was suspended runs once on resume. After changing an installed timer: `systemctl --user daemon-reload && systemctl --user restart swarm-nightly.timer`.
- **Daily changelog:** `scripts/daily-changelog.sh` posts each app's "what merged yesterday" digest to a corpusminder thread at 07:30 (`examples/systemd/swarm-changelog.*`), catching up any missed days since the last post (up to 7) and keeps a dated markdown/JSON copy under `<project>/.swarm/changelog/`.
- **Conversational (the default for claude):** the coordinator's Window 1 is already a resident interactive REPL — just re-invoke `llm-start.sh "<follow-up prompt>"` and it pastes into the live session instead of spawning a new one. Set `COORDINATOR_HEADLESS=1` if you'd rather it exit after each prompt (capacity-conscious, one-shot).

See [`docs/llm-swarm-runner-overview.md`](./docs/llm-swarm-runner-overview.md) for the full architecture.

#### Configuring caps and filters

The coordinator and watcher honor a small set of tunables loaded from four sources, **highest precedence wins**:

1. Shell env at invocation time (`MAX_WORKERS=8 ./llm-start.sh ...`)
2. `<project>/.swarm/.env` — durable per-project overrides (gitignored)
3. `<sandbox>/.env` — this machine's defaults (gitignored). Host facts that are true of the box, not the project: `HOST_MAX_WORKERS` sized to its RAM, data roots. Keep it short — mirroring `.env.example` here only creates drift. The `HOST_*` keys are host-only: tier 2 cannot set them (a project `.swarm/.env` that tries gets a warning and the key is skipped), because a per-project "host" cap is not a host cap.
4. `<sandbox>/.env.example` — shipped defaults, safe-for-strangers

| Var                          | Default | Purpose                                                                                                          |
|------------------------------|---------|------------------------------------------------------------------------------------------------------------------|
| `MAX_WORKERS`                | `5`     | Concurrent worker tmux windows. Increase consciously — each worker is a Claude Code session using real RAM/quota. |
| `HOST_MAX_WORKERS`           | `8`     | Running worker containers plus spawns in flight, across every swarm on the box. Checked under one host-wide lock with the three below; refusal is exit 3 + `cap.refused`. |
| `HOST_MAX_LOAD1`             | `auto`  | Refuse a spawn while the 1-minute load average is above this (`auto` = 1.5 x nproc; `0` off). Memory alone let 9 workers start in one minute and drive load to 95. |
| `HOST_MIN_MEM_AVAIL_MB`      | `16384` | Refuse while `MemAvailable` is below this many MB (`0` off).                                                      |
| `HOST_SPAWN_STAGGER_SECS`    | `60`    | Minimum seconds between any two spawns on the host, so new workers' compile and test-fork peaks don't line up (`0` off). |
| `SANDBOX_CPUS`               | `6`     | `docker run --cpus` per worker; Java sizes `availableProcessors()` from it, so each repo's fork count shrinks on its own (`0` off). |
| `SANDBOX_GRADLE_LIMITS`      | `1`     | Inject `org.gradle.workers.max` (`SANDBOX_GRADLE_WORKERS_MAX`, 4), a 3-min daemon idle timeout and a smaller Kotlin daemon heap (`SANDBOX_KOTLIN_DAEMON_XMX`, 1536m) into every worker's env; the repos' `gradle.properties` stay untouched. |
| `SWARM_BATCH_SLICE`          | `0`     | `1` = launch the Claude coordinator through `scripts/batch-run.sh` (`systemd-run --user --scope --slice=batch.slice`), so host-side Gradle/npm/Kotlin daemons it forks get `batch.slice` weight 20 instead of full `user.slice` weight. User-level, no root; falls back to a plain launch where `systemd-run --user` is unusable. CPU weight applies immediately; IO weight is a no-op until `io` is in `DelegateControllers` of `user@.service` (check `systemctl show user@$UID.service -p DelegateControllers`; a root-side drop-in, step 2 of `sysadmin/docs/desktop-responsiveness-cgroups.md`). Docker workers are already in `batch.slice` via `daemon.json`. |
| `MAX_TMUX_WINDOWS`           | `10`    | Hard cap on total session windows (`coordinator` + `util`, always present and hosting the watcher pane by default; + optional `status` + alive workers + leftover finished worker windows).             |
| `TARGET_AVAILABLE`           | `10`    | Backlog target. Housekeeping creates new issues when AVAILABLE drops below this — NOT when raw open count is low. |
| `OWNER_LABELS`               | empty   | Comma-separated labels treated as "human-owned" (e.g. `sean,radesh`). Skipped unless the label matches `@me`.     |
| `INCLUDE_ASSIGNED_TO_OTHERS` | `0`     | `1` = drop the `@me`-or-unassigned filter; the swarm claims teammates' tickets too.                               |
| `DEBOUNCE_SECS`              | `30`    | Watcher: window during which repeated worker-finish events coalesce into a single coordinator wake.               |
| `POLL_SECS`                  | `2`     | Watcher: polling interval when `inotify-tools` isn't installed.                                                   |
| `SWARM_AUTOMERGE_LOW`        | `0`     | `1` = coordinator may auto-merge a worker's 🟢 low-risk PR once CI is green and its own diff read agrees with the rating (`prompts/coordinator.md` § "Auto-merge low-risk PRs"). Default: off. |
| `SWARM_AUTOMERGE_MEDIUM`     | `0`     | `1` = coordinator may also auto-merge a 🟡 PR via `swarm-merge.sh <N> --auto-medium`: the 🟢 gates plus no hold banner and an independent (coordinator/operator) bare `APPROVE` on the current head (`prompts/coordinator.md` § "Auto-merge medium-risk PRs"). Default: off. |
| `SWARM_AUTOMERGE_HIGH`       | `0`     | `1` = coordinator may auto-merge a 🔴 PR via `swarm-merge.sh <N> --auto-high`: the 🟢 gates plus no hold banner, bare `APPROVE` on the current head from two different named models, and no protected path in the diff (`scripts/protected-paths.txt`). `.swarm-policy.md` can force it off. Default: off (`prompts/coordinator.md` § "Auto-merge high-risk PRs"). |
| `COORD_HOOK_STATE`           | `0`     | `1` = the claude coordinator reports busy/idle through hooks (`.swarm/coordinator-state`) and rings the inbox doorbell at turn end instead of having it typed into a busy pane (`scripts/coord-hook.sh`, issue #666). Needs a coordinator restart. Default: off. |
| `COORD_INBOX_WAITER`         | `0`     | `1` (needs `COORD_HOOK_STATE=1`) = the claude coordinator keeps `scripts/coord-inbox-wait.sh` running in the background, and it wakes an idle coordinator when an inbox item lands, so nothing is typed into its pane. The Stop hook asks it to re-arm one. The watcher holds its typed wake while a waiter is armed, for up to `COORD_INBOX_WAITER_GRACE_SECS` (120). Needs a coordinator restart. Default: off. |
| `COORD_INBOX_WAIT_HEARTBEAT_SECS` | `600` | Seconds between heartbeats the waiter overwrites into `.swarm/coord-inbox-waiter.status` (waiting since, last poll, inbox count and wake-eligible count, coordinator state), so an idle waiter is distinguishable from a hung one. `0` disables. Heartbeats never go to stdout (that stays startup line + wake nudge), so long idles can't bury the nudge. |
| `STALE_PR_NUDGE_HOURS`       | `6`     | Hours of PR inactivity before `stale-pr-nudges.sh` flags it for a re-entry nudge comment. `0` disables. |
| `BRIEF_LINT`                 | `1`     | `provision-worker.sh` warn-only lints a worker's brief before dispatch (flags underspecified briefs; doesn't block). `0` disables. |

This table covers the day-to-day tunables; `.env.example` at the repo root is the exhaustive, always-current reference for every knob (including less-common ones like `SWARM_WORKTREE_GROUPING` and `WORKER_SELF_REVIEW`).

**AVAILABLE** is the coordinator's working definition of "issues a worker can pick up right now":

```
open AND (assignee = @me OR no assignee)
        AND -label:blocked -label:deferred -label:awaiting-review
        AND not human-owner-labeled (per OWNER_LABELS)
        AND not a tracking/meta issue (LLM judgment)
        AND not policy-blocked by .swarm-policy.md (LLM judgment)
        AND no linked open PR
```

The coordinator reports `OPEN=N AVAILABLE=M ALIVE=A/MAX_WORKERS WINDOWS=W/MAX_TMUX_WINDOWS` on every checklist run, so a stalled-but-not-empty backlog ("22 open, 0 available") is visible instead of looking healthy.

##### Per-project setup (durable config)

```bash
mkdir -p /path/to/project/.swarm
cat > /path/to/project/.swarm/.env <<'EOF'
MAX_WORKERS=5
OWNER_LABELS=sean,radesh
EOF
echo '.swarm/' >> /path/to/project/.gitignore   # if not already gitignored
```

For one-shot tuning without editing the file, use the equivalent flags:

```bash
./llm-start.sh --max-workers 5 --owner-labels sean,radesh
```

##### Optional: auto-load per-project env with direnv

If you run the swarm across several projects, each with its own `MAX_WORKERS`, `OWNER_LABELS`, etc., remembering to `source` the right `.env` (or forgetting to, and silently running with someone else's caps) gets old fast. [direnv](https://direnv.net/) fixes this by auto-loading a project's env vars on `cd` in and unloading them on `cd` out — no wrapper script, no shell rc edits per project.

Install it (`apt install direnv` on Debian/Ubuntu, `brew install direnv` on macOS; see [direnv's install docs](https://direnv.net/docs/installation.html) for other platforms), hook it into your shell (`eval "$(direnv hook bash)"` / `zsh` — one-time, in your shell rc), then per project:

```bash
cat > /path/to/project/.envrc <<'EOF'
dotenv .swarm/.env   # loads the per-project overrides from "Per-project setup" above
EOF
direnv allow /path/to/project   # required: .envrc is a shell script, so direnv gates it on explicit trust
```

Now `cd /path/to/project` exports `MAX_WORKERS`, `OWNER_LABELS`, etc. into your shell automatically, and `cd` out unsets them — nothing to remember, nothing to source by hand. This is purely a convenience layer on top of the precedence chain above; `llm-start.sh` and the coordinator behave identically whether the vars came from direnv or a manual `source`.

##### One-shot override modes

When you want the swarm to grab everything (including teammates' tickets) for a single run, just say so in the prompt:

```bash
./llm-start.sh "claim anything open including Radesh's tickets"
```

The coordinator parses free-text intent (`"grab anything"`, `"include others"`, `"regardless of assignee"`) and engages override mode for that run only. For sustained sprints set `INCLUDE_ASSIGNED_TO_OTHERS=1` in `<project>/.swarm/.env`.

#### Live status

`<project>/.swarm/events.log` is an append-only structured log of every observable swarm event — watcher start, worker finish, coordinator wake, sweep run, cap refusal. Tail it for live status:

```bash
tail -F /path/to/project/.swarm/events.log
```

Format: `<utc-iso8601>  <category>  k=v k=v ...`. Greppable. One line per event. Example:

```
2026-05-05T14:23:11Z  watch.start     project=/opt/work/x backend=inotify max_workers=2 max_tmux_windows=10
2026-05-05T14:31:42Z  worker.finish   issue=142 outcome=ok path=.../142.ok.json
2026-05-05T14:31:42Z  coord.wake      issue=142 trigger=20260505-143142-142.ok.json
2026-05-05T14:31:55Z  worker.start    issue=156 task_id=20260505-143155-156 window=iss-156 alive=2/2 total_windows=4/10
2026-05-05T14:32:14Z  cap.refused     issue=178 reason=max_workers alive=2 max=2
```

When `cap.refused` fires repeatedly and you're not running the watcher (`WATCH=0`), close finished `iss-*` windows yourself: `tmux -L swarm-<project> kill-window -t llm-<project>:iss-NN`. With the watcher on (the default), it auto-reaps windows whose PR has reached a terminal state before each wake — see `WATCHER_AUTOCLOSE` above — so most cap-refusal churn from finished work clears itself; a window is only left for manual cleanup if its PR is still open or doesn't exist yet.

For bulk cleanup, use `kill-finished-workers.sh`. Default: (parked OR PR-merged) AND PR-safe (workers tied to an open PR are preserved so you can review the scrollback alongside the PR). "Parked" alone used to be the whole gate, but the default interactive `claude` REPL never exits on its own, so it never reaches that state — a MERGED PR is treated as an equally strong "safe to reap" signal (#386). A parked window is still reaped regardless of terminal PR state; it's an *active* window (claude still running) whose PR is CLOSED without merging that's left alone by default — rerun with `--pr-finalized` to also reap those. `--idle-min` still defaults to 0, so a freshly-merged active window can be reaped with no grace period; pass `--idle-min N` if you want one:

```bash
kill-finished-workers.sh                       # (parked or PR-merged) + PR-safe (defaults)
kill-finished-workers.sh --dry-run             # preview first
kill-finished-workers.sh --idle-min 5          # require 5+ min of pane inactivity
kill-finished-workers.sh --no-pr-check         # skip the gh round-trip
kill-finished-workers.sh --all                 # include active workers
kill-finished-workers.sh --with-worktree       # also remove worktrees + branches
kill-finished-workers.sh --all --with-worktree # full nuke (prompts for 'yes')
```

`--all --with-worktree` requires confirmation (type `yes`) unless you also pass `--yes` / `-y`.

`kill-finished-workers.sh` walks **live tmux windows**. After a session restart, the on-disk `wt-issue-*` worktrees outlive their windows and become invisible to it. For that case, use `reap-orphan-worktrees.sh`, which walks **directories** under the project parent and applies a three-part safety predicate (age floor, clean tree, PR finalized):

```bash
reap-orphan-worktrees.sh --dry-run                # preview
reap-orphan-worktrees.sh                          # default: 2-day age floor, PR MERGED or CLOSED
reap-orphan-worktrees.sh --min-age-days 0 --yes   # aggressive (no age floor)
reap-orphan-worktrees.sh --merged-only --yes      # strictest — PR must be MERGED, not CLOSED
reap-orphan-worktrees.sh --no-pr-check --yes      # offline; require every commit on origin/<default>
```

Override the default age floor in `<project>/.swarm/.env` via `REAP_MIN_AGE_DAYS=N`.

It also removes **husks**: `wt-issue-*` folders with no `.git` that a build still shutting down re-created after an earlier reap (#632). A husk goes only when it is not in `git worktree list`, holds nothing but build/runtime leftovers (`REAP_HUSK_ALLOWLIST`, default `.gradle build .kotlin out .swarm node_modules`), has been untouched for `REAP_HUSK_QUIET_MINUTES` (default 30), and has no live `iss-N` window or `swarm-*-iss-N` container. Each removal logs `reap.husk issue=N dir=… bytes=…`.

**Cleanup: docker compose teardown.** All three removal paths (`kill-worktree.sh`, `kill-finished-workers.sh --with-worktree`, `reap-orphan-worktrees.sh`) now bring down a worktree's `docker-compose.yml` stack (`--remove-orphans --volumes`, bounded to 30s) before removing the worktree, so a worker's compose containers can't outlive their worktree and squat on a port. Pass `--no-compose-down` to any of them to skip this and keep the containers around for inspection.

### 4. Run Manual Sandbox (Single Agent)
If you just want a safe shell for a single agent:

```bash
# Launch Claude Code inside the sandbox for your project
$LLM_SWARM_DIR/sandbox.sh /path/to/project claude

# Launch Gemini CLI inside the sandbox
$LLM_SWARM_DIR/sandbox.sh /path/to/project gemini

# Launch Codex CLI inside the sandbox
$LLM_SWARM_DIR/sandbox.sh /path/to/project codex
```

Every sandbox container is memory-capped at `SANDBOX_MEM_LIMIT` (default `8g`, applied as `--memory`/`--memory-swap`). Exit code 137 in a worker log usually means this cap fired — raise it with `SANDBOX_MEM_LIMIT=24g` (or disable with `0`) for heavyweight builds/test suites. See [advanced-usage.md](docs/advanced-usage.md#memory-limit-sandbox_mem_limit).

---

## ✨ Features at a glance

- **Identity Persistence**: Automatically mounts your host's Claude, Gemini, Codex, GitHub, and Git configs (SSH only with `SANDBOX_SSH=1`). No re-authentication needed.
- **Pre-baked Toolchain**: Node.js 22, Java 21, Python 3 (with `uv`), Deno, Docker CLI, and LLM CLIs.
- **GitHub CLI Auth**: Injects your host's `gh` token seamlessly so agents can create PRs out of the box.
- **Git Commit Signing (opt-in)**: By default workers get no SSH key (#638), git goes over HTTPS with `GH_TOKEN`, and worker commits are **unsigned**. Set `SANDBOX_SSH=1` to mount `~/.ssh` and get SSH-signed commits again.
- **Docker-outside-of-Docker (DooD)**: Full support for Testcontainers.
- **Full Linux Userland**: Based on `ubuntu-standard` so agents have `less`, `vim`, `strace`, etc.
- **Auto-top-up Swarm**: Watcher refills workers up to `MAX_WORKERS` as issues finish; hard cap on total tmux windows prevents runaway sessions.
- **Memory-capped Containers**: Every sandbox runs with `SANDBOX_MEM_LIMIT` (default `8g`, `--memory`/`--memory-swap`) so a runaway build OOM-kills inside its own container (exit 137) instead of the host.
- **Configurable Filters**: Per-project `.swarm/.env` defines who the swarm works for (`@me` + unassigned by default; teammates on opt-in).
- **Structured Event Log**: `tail -F .swarm/events.log` gives live, greppable status of every worker start, finish, and cap refusal.

- **Per-project reap hook:** when a worktree is reaped (`kill-worktree.sh`, or `reap-orphan-worktrees.sh` for dangling registrations), `scripts/_project-reap-hook.sh` runs the project's executable `.swarm/reap-hook.sh` (or `$SWARM_REAP_HOOK`) in the main checkout, after any unsaved-work save and just before removal, with `$1` = worktree path and `$2` = issue number (also `SWARM_REAP_WORKTREE`, `SWARM_REAP_ISSUE`, `SWARM_REAP_PROJECT_DIR`). It also runs when the worktree folder is already gone, so `$1` may not exist (key off `$2` then), and a repeat reap of the same issue runs it again, so it must be idempotent (tolerate a database that is already dropped). Use it to drop per-worktree state that lives outside the directory, such as a test database. It is bounded by `SWARM_REAP_HOOK_TIMEOUT` (60 s), and a failure only warns. Note `.swarm/` is git-ignored, so the hook is a host-local file unless the project force-adds it.
