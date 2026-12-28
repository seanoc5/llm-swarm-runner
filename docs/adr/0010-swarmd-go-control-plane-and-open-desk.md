# ADR 0010: Replace tmux/Bash watcher control plane with Go `swarmd` + SQLite and Open Desk protocol

- **Status:** Accepted (settled after Round 1 crosscheck on CorpusMinder topic #583)
- **Date:** 2026-12-28
- **Supersedes (in part):** [ADR 0005](./0005-coordinator-messaging-without-send-keys.md), [ADR 0006](./0006-split-coordinator-work-runs-and-conversation.md), [ADR 0009](./0009-lean-runner-corpusminder-ui-split.md) (keeps ADR 0009's runner/UI split; replaces incremental Bash watcher decomposition with a single Go daemon)
- **Related issues:**
  - `llm-swarm-runner`: #1225 (runner emits facts, CorpusMinder owns wording), #1226–#1233 (Phase 1 build slices), #792 (grokkability), #257 (`coordinator-watch.sh` decomposition)
  - `corpusminder-spring`: #3620 (reversed: runner stays small & separate, CorpusMinder owns wording/screens), #4637 (shared GitHub sync), #3701 (desk actions), #2773 (swarm-hands), #5278 (GET /api/questions)
- **Rollback baseline:** Tag `pre-swarmd-rewrite` (`e1a0c92`), branch `legacy/tmux-bash`, Docker image `llm-swarm-runner:pre-swarmd`

## Context

By 2026-12-27 (`e1a0c92`), `llm-swarm-runner` had grown to ~42.6k lines of Bash, 81 env vars, 133 KB of prompts, and 1,088 lines of regex prose lints across 10 live swarms. `scripts/coordinator-watch.sh` reached 13,832 lines (214 functions, 8 background loops per swarm), `.swarm/events.log` grew to 918k lines (68 MB, 99.99% `*.skip` churn in the last 20k lines), and Replay #768 showed stateless `COORD_MODE=split` wakes cost 1.5×–1.9× more dollars than resident wakes because routine orchestration was still waking an LLM.

Meanwhile, the deterministic execution and safety primitives (`sandbox.sh`, `risk-floor.sh`, `migration-collision-check.sh`, `protected-paths.txt`, `coord-deploy.sh`, `swarm-merge.sh`) proved solid. The root failure mode is the tmux + Bash control plane simulating a database, state machine, and human UI inside terminal panes and shell scripts.

## Decision

1. **Build `swarmd` inside `llm-swarm-runner` (`go.mod`, `cmd/swarmd/`, `internal/`):**
   One Go daemon with a local SQLite (WAL) database manages all coding swarms on the host, replacing 10 separate `coordinator-watch.sh` processes, 35+ `.swarm/` marker/lock files, and 81 env vars (replaced by `~/.config/swarm/host.yml` + `<repo>/.swarm/config.yml`).
2. **Headless streaming workers, zero tmux:**
   Run `claude` (Phase 1) and `agy` (Phase 3) in headless streaming mode inside Docker, reading validated `.swarm/result.json` outputs. Replace tmux inspection with `swarm tail`, `swarm shell`, and `swarm resume`.
3. **Deterministic FSM + ~1¢ low-risk sanity check + lean prompts:**
   Routine issue/PR state transitions run in Go (0 LLM calls). Low-risk auto-merge keeps a ~1¢ fail-closed fast-model sanity check on top of deterministic gates. `automerge.high` is forced `false` in code during Phases 1–2 (every red PR routes to the operator) until two-family reviews (`claude` + `agy`) land in Phase 3. Worker prompts shrink from 565 lines to ~45 lines; all regex prose lints are deleted from `swarmd`.
4. **Clean facts-vs-wording split via Open Desk HTTP/SSE protocol:**
   `swarmd` pushes raw JSON facts/decisions outbound to `swarm-desk` (CorpusMinder on `kdeyoga`, movable via URL swap, and extractable as a reusable standalone library/UI) and pulls human-approved, SHA-pinned commands over SSE. `swarm-desk` owns all manager-friendly prose, Manager Desk screens, and PR-body rewrites. Authoritative safety state (`risk_effective`, `hold_reason`) moves into `swarmd`'s SQLite DB + GitHub `swarm-hold:*` labels *before* PR-body rewrites are enabled in Phase 2.
5. **Security from Day 1 (two explicit tiers):**
   - Per-repo short-lived GitHub App tokens (`swarm-runner[bot]`) with `workflows: write` permanently OFF. Any `.github/workflows/` edits detected in a worker worktree are exported to `.swarm/patches/<issue>.patch` and routed as a `workflow_patch` Decision for human application; `.github/workflows/` is added to `scripts/protected-paths.txt`.
   - Two explicit sandbox tiers: `no-dood`/`no-net` (no Docker socket = real host & repo containment) vs `standard` (mounts `/var/run/docker.sock` for Testcontainers = accident prevention only until Phase 2/3 socket-proxy or rootless-Docker hardening).
6. **Strangler-fig pilot order:**
   Pilot #1 is `publicdocs-harvest-py` (`no-dood`, seeded with 3–5 small `night-ok` issues); Pilot #2 is `SAMlytics` (`standard`, Testcontainers). Other swarms remain untouched on Bash until proven. Non-coding repos like `sysadmin` stay off `swarmd` and use plain CorpusMinder ticket APIs directly.

## Consequences

- **Deleted (Phase 4, once all coding swarms run 7+ clean days on `swarmd`):** `coordinator-watch.sh` (13.8k lines), `worker-listener.sh` (1.8k lines), 1,088 lines of prose lints, tmux/composer glue, legacy `cminder-*.sh` & `needs-you.sh`, and legacy CorpusMinder `swarm-wake-decisions`/`swarm-shadow`/`swarm-events` tables.
- **Safety:** Never weakened. `no-dood` isolation and single-repo App tokens strengthen security on Day 1; `automerge.high` forced off in Phases 1–2 prevents regressions before `agy` lands; moving safety flags out of PR prose prevents silent merge breakage under CorpusMinder rewrites.
- **Rollback:** At any step in Phases 1–3, stop `swarmd` and run `llm-start.sh` on the migrated repo(s), or check out `pre-swarmd-rewrite` / `legacy/tmux-bash`.

## Amendment (2026-12-28 — Phase 2 Simplified to GitHub-as-the-Only-Bus)

Following Phase 1 completion (PRs #1234, #1235, #1237, #1238), Sean approved simplifying the Phase 2 Runner ↔ Desk boundary to **GitHub-as-the-Only-Bus** (maximum separation of concerns):

- **`swarmd` (on `minti9`, SQLite-only)** communicates **only** with GitHub (plus its local Unix-socket CLI and optional `http://127.0.0.1:7777` standalone reference web UI). It emits `swarm:*` labels (`swarm:needs-decision`, `swarm-hold:*`) and dedicated `swarm-runner[bot]` structured JSON fact comments (`SWARM_FACTS_V1`, never inside editable PR descriptions per C3), and accepts SHA-pinned commands posted only by `seanoc5` or CorpusMinder's separate `desk[bot]` GitHub App.
- **`swarm-desk` (open-sourceable Kotlin/Spring library bundled inside CorpusMinder on `kdeyoga` or future GCP)** communicates **only** with GitHub: it ingests rolling 30-day + all new Epics, Issues, PRs, bodies, and non-bot comments (re-fetching on `updatedAt` change) into Postgres for nightly qualitative text analysis, keeps ingested GitHub content strictly separate from Manager Desk `Items`, and executes operator clicks via `SwarmHands` (`corpusminder-spring#2773`).
- **Result:** Zero direct `minti9 ↔ kdeyoga` network, Postgres, or Open Desk HTTP/SSE coupling; `swarm-desk` moves freely between `minti9`, `kdeyoga`, and GCP with zero changes to `swarmd`. A direct channel remains an optional Phase 3+ add-on only if phone-side live worker logs or phone-triggered `kdeyoga` prod deploys are later wanted.
