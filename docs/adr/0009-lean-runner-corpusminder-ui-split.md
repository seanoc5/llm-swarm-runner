# ADR 0009: Keep the runner's execution bones; move UI & judgment into CorpusMinder and retire resident-TUI control plane

- **Status:** Proposed (architectural findings & alignment guide; no runtime behavior changed yet)
- **Date:** 2026-12-03
- **Related issues:**
  - `corpusminder-spring`: [#3620](https://github.com/seanoc5/corpusminder-spring/issues/3620) ("all in" incremental migration into `minti9 personal`), [#3625](https://github.com/seanoc5/corpusminder-spring/issues/3625) / PR #3628 (Swarm Wake Gate, merged), [#3629](https://github.com/seanoc5/corpusminder-spring/issues/3629) (`swarm` user + GitHub App bot identity), [#2995](https://github.com/seanoc5/corpusminder-spring/issues/2995) (Manager Desk UI), [#2772](https://github.com/seanoc5/corpusminder-spring/issues/2772) (swarm integration epic)
  - `llm-swarm-runner`: [#1087](https://github.com/seanoc5/llm-swarm-runner/issues/1087) / PR #1090 (wake-gate consumer, merged), [#1112](https://github.com/seanoc5/llm-swarm-runner/issues/1112) (extend wake gate to `COORD_MODE=split`), [#1083](https://github.com/seanoc5/llm-swarm-runner/issues/1083) / PR #1104 (split-mode quiet tmux signal, merged), [#1066](https://github.com/seanoc5/llm-swarm-runner/issues/1066) (runner feeds Manager Desk), [#1051](https://github.com/seanoc5/llm-swarm-runner/issues/1051) (78 automated wakes burying operator questions), [#792](https://github.com/seanoc5/llm-swarm-runner/issues/792) (grokkability), [#257](https://github.com/seanoc5/llm-swarm-runner/issues/257) (`coordinator-watch.sh` decomposition)
- **Builds on:** [ADR 0005](./0005-coordinator-messaging-without-send-keys.md), [ADR 0006](./0006-split-coordinator-work-runs-and-conversation.md), [ADR 0007](./0007-deterministic-checks-first.md), [coordinator-watch decomposition assessment](./coordinator-watch-decomposition-assessment.md)

## Context

`llm-swarm-runner` has grown to over 40k lines of shell scripts (backed by 158+ test files in `tests/`). A structural review of both `llm-swarm-runner` and `corpusminder-spring` shows a sharp split in codebase health:

1. **The execution and safety "bones" (~65–70% of the repo) are ~85–90% solid.** Worktree lifecycle, Docker sandboxing, CI polling, Flyway migration collision checks, PR readiness/self-review, and merge gates encode hard-won production edge cases and are well tested.
2. **The control-plane / human-in-the-loop layer (~30–35% of the repo) carries almost all of the complexity and churn.** [scripts/coordinator-watch.sh](../../scripts/coordinator-watch.sh) alone has grown **4×** since the August 2026 assessment (from 3,431 lines / 44 functions to **13,705 lines / 211 functions** at `11ee759`, spawning 8 background loops plus the foreground inotify/poll loop). Much of that growth exists solely to manage an interactive tmux REPL acting as both human chat and automated daemon (`send-keys` timing, `composer_dirty`, `/compact` chrome scraping, doorbell deferrals, transcript approval scraping, and reply-prose linting).
3. **Why UI-only migration is necessary but not sufficient — and why a full rewrite is counterproductive:**
   - Moving Needs-you and recaps into CorpusMinder fixes the human reading/acting surface (`#2995`/`#1066`), **but** leaving a resident interactive coordinator woken by `coordinator-watch.sh` still burns tokens and maintenance effort on the 13.7k-line watcher and TUI workarounds.
   - Notably, `#1087` / PR #1090 ([scripts/cminder-wake-gate.sh](../../scripts/cminder-wake-gate.sh)) currently **only gates resident `claude`/`agy` doorbells** (via `coord_wake_hold_reason` and `llm-start.sh`), explicitly skipping `COORD_MODE=split` and `COORDINATOR_HEADLESS=1`. Extending the wake gate to `coord_split_decide` / `coord-work-run.sh` is an important next step so split mode and the wake gate compound rather than working past each other.
   - Conversely, `corpusminder-spring#3620` (decided 2026-12-02) sets the longer-term direction to migrate brain and hands incrementally into `corpusminder-spring`, so a ground-up rewrite of `llm-swarm-runner` would duplicate effort on parts slated to move.

## Decision / Alignment

Adopt a **~25–35% targeted rearchitecture** in `llm-swarm-runner` paired with extending the UI and judgment surface into CorpusMinder:

1. **Preserve the execution & isolation bones (do not rewrite):**
   Keep [sandbox.sh](../../sandbox.sh), [entrypoint.sh](../../entrypoint.sh), [scripts/provision-worker.sh](../../scripts/provision-worker.sh), [scripts/kill-worktree.sh](../../scripts/kill-worktree.sh), [scripts/kill-finished-workers.sh](../../scripts/kill-finished-workers.sh), [scripts/reap-orphan-worktrees.sh](../../scripts/reap-orphan-worktrees.sh), [scripts/swarm-merge.sh](../../scripts/swarm-merge.sh), [scripts/pr-ready.sh](../../scripts/pr-ready.sh), [scripts/ci-wait.sh](../../scripts/ci-wait.sh), [scripts/_ci-fallback.sh](../../scripts/_ci-fallback.sh), [scripts/migration-collision-check.sh](../../scripts/migration-collision-check.sh), [scripts/self-review-pr.sh](../../scripts/self-review-pr.sh), and the `.swarm/` file/event contracts as deterministic CLI primitives.
2. **Shift coordinator judgment and operator UI to CorpusMinder:**
   - Use CorpusMinder's Wake Gate (`#1087` ↔ `corpusminder-spring#3625`/`#3628`) so CorpusMinder classifies event batches (`RECORD` / `WAKE` / `ASK_OPERATOR`), and extend gating to `COORD_MODE=split` (`coord_split_decide`).
   - Feed CorpusMinder's Manager Desk (`#1066` ↔ `corpusminder-spring#2995`) for persistent panels, stable `<number><letter>` sub-items, wake recaps, and GitHub/inbox button actions.
   - Follow [ADR 0007](./0007-deterministic-checks-first.md) and `#3620`: stop adding coordinator judgment or terminal-prose rules in Bash prompts/lints; keep `llm-swarm-runner` focused on deterministic execution, state emission, and fail-open local safety.
3. **Decouple the coordinator from interactive tmux (`COORD_MODE=split` + wake gate) and prune/modularize `coordinator-watch.sh`:**
   Once wake-gated `COORD_MODE=split` (`scripts/coord-work-run.sh`) + CorpusMinder Manager Desk are validated on one swarm, **retire** the resident-TUI driving machinery rather than carrying or decomposing dead code.

---

## First Step: Cluster Audit of `scripts/coordinator-watch.sh` & Companion Scripts

Line numbers below reflect [scripts/coordinator-watch.sh](../../scripts/coordinator-watch.sh) (13,705 lines) at commit `11ee759`.

### A. Keep & Modularize (Core Watcher, Lifecycle, Checks, Bridge, Split Scheduler)

| Cluster | Approx. lines in `coordinator-watch.sh` | Key functions / companion scripts | Role under the aligned split |
|---|---|---|---|
| **Preamble, env & lifecycle** | 1–2060, 3808–4358, 4640–4814 | `log_event`, `cleanup_on_exit`, `watcher_code_mtime`, `run_stale_check_loop` | Keep; split config defaults alongside extracted modules. |
| **Worktree & outcome/inbox dispatch** | 4359–4600, 11766–12531, 13348–13628 | `is_our_worktree`, `dispatch_outcome`, `dispatch_message`, `on_outcome`, `on_message`, `on_inbox_drop`, `on_activity`, `run_inotify`, `run_poll` | Keep core file/event dispatch; simplify `on_*` handlers to write inbox items and let `coord_split_tick` + CorpusMinder wake gate decide whether to run a coordinator turn. |
| **PR polling, autoclose & sweeps** | 4601–6965 (excl. `cminder_events_pass`) | `cleanup_eligible_workers`, `pr_poll_pass`, `orphan_sweep_pass`, `stale_checkout_pass`, `ready_sweep_pass`, `activity_poll_pass`, `worktree_vanish_sweep_pass`, `pr_status_sweep_pass`, `runner_health_sweep_pass`, `sideline_*`, `bg_violation_sweep_pass`, `timeout_retry_sweep_pass` | Keep & extract as modular sweep library (`watch-lib-reap.sh` / `watch-lib-sweeps.sh`); these emit deterministic events and reap finished worktrees. |
| **Acceptance checks (check-on-done)** | 6966–7490 | `status_poll_pass`, `maybe_run_check`, `execute_check`, `reconcile_missing_outcome`, `record_check_result` | Keep & extract (`watch-lib-checks.sh`). |
| **CorpusMinder bridge & wake gate** | 6320–6355 | `cminder_events_pass`, [scripts/cminder-events.sh](../../scripts/cminder-events.sh), [scripts/cminder-answers.sh](../../scripts/cminder-answers.sh), [scripts/cminder-wake-gate.sh](../../scripts/cminder-wake-gate.sh), [scripts/needs-you.sh](../../scripts/needs-you.sh) | Keep & extend: gate `coord_split_decide` in addition to resident doorbells, and wire `#1066` recap/sub-item bridge. |
| **Split-mode work-run scheduler** | 10460–10518, 12584–12831 | `coord_inbox_write`, `coord_split_active`, `coord_split_tick`, `coord_split_decide`, `coord_split_start_run`, `run_split_loop`, [scripts/coord-work-run.sh](../../scripts/coord-work-run.sh), [scripts/_coord-split.sh](../../scripts/_coord-split.sh), [scripts/operator-signal.sh](../../scripts/operator-signal.sh) | **Primary coordinator execution path** alongside CorpusMinder UI (`coord-work-run.sh` is 218 lines, single-flight locked, no `send-keys`). |
| **Night-queue & capacity event emitters** | 12832–13344 | `dispatch_pause_active`, `host_load_wake_pass`, `idle_capacity_*`, `blocked_pr_sweep_pass`, `run_capacity_wake_loop` | Keep event detection; let CorpusMinder's wake gate decide `WAKE` vs `RECORD`. |
| **Worker brief delivery & stall tracking** | 9091–10164 | `worker_pending_brief_path`, `maybe_worker_deliver_brief`, `worker_deliver_*` | Keep while workers remain tmux-hosted sessions; candidate to simplify if workers later move to bounded headless runs (`#3620`). |

### B. Candidate to Retire / Deprecate (Resident-TUI & Keyboard-Box Workarounds)

Once **wake-gated `COORD_MODE=split` + CorpusMinder Manager Desk (`#1066`/`#2995`)** are proven on a pilot swarm and replace resident-pane waking:

| Cluster | Scope to retire | Why it becomes obsolete |
|---|---|---|
| **Coordinator auto-compact & chrome scraping** | `coordinator-watch.sh` lines 7839–8576 (`coordinator_pane_*`, `probe_ctx_*`, `compact_replay_detected`, `compact_retract_queued`, `maybe_auto_compact`, `run_auto_compact_poll_loop`) + [scripts/_pane-composer.sh](../../scripts/_pane-composer.sh) (103 lines) | Already skipped in `split` mode (`! coord_split_active`); fresh `coord-work-run.sh` invocations start clean without `/compact` TUI injection. |
| **Coordinator session recycling** | `coordinator-watch.sh` lines 8577–8764 (`coord_recycle_*`, `run_coord_recycle_loop`) | Already skipped in `split` mode; stateless work runs don't age out a resident REPL. |
| **Doorbell deferral, human-presence & `send-keys` retries** | `coordinator-watch.sh` lines 3463–3711 & 10519–11765 & resident branch of `coord_ring_doorbell` (12532–12583) + [scripts/coord-inbox-wait.sh](../../scripts/coord-inbox-wait.sh) (138 lines) + [scripts/coord-doorbell.sh](../../scripts/coord-doorbell.sh) (157 lines) | Replaces ~1,500+ lines of `composer_dirty`, paste-epoch scraping, waiter holds, and retry queues whose sole purpose was typing into a shared REPL. |
| **Transcript-scraped approval flags & terminal viewer** | `coordinator-watch.sh` lines 7559–7672 (`coord_last_assistant_turn`, `coord_approval_flag_pass`) + [docs/coordinator-viewer.md](../coordinator-viewer.md) + [scripts/coordinator-layout.sh](../../scripts/coordinator-layout.sh) + [scripts/_coord-layout.sh](../../scripts/_coord-layout.sh) | CorpusMinder's Needs-you queue and Manager Desk panels hold operator decisions directly in structured state rather than scraping coordinator JSONL. |
| **Resident reply-prose enforcement loops** | Resident ring/lint branches in [scripts/coord-hook.sh](../../scripts/coord-hook.sh) & [scripts/lint-coordinator-reply.sh](../../scripts/lint-coordinator-reply.sh) | Structured recaps (`#1066`) and CorpusMinder UI formatting replace prose-policing Stop hooks on terminal replies. |
| **Worker auto-compact via TUI `/compact`** *(longer-term)* | `coordinator-watch.sh` lines 8765–9090 & 10165–10459 (`worker_pane_*`, `worker_compact_*`, `maybe_worker_compact`, `worker_compact_pass`) | **Keep for now** while workers are interactive tmux sessions; retire only if workers move to bounded/headless `claude -p --output-format stream-json` invocations (`#3620`). |

Retiring the **coordinator-side** resident-TUI machinery alone eliminates **~2,200+ lines** inside `coordinator-watch.sh` and **~1,000+ lines** of companion scripts, plus removes the source of the wake-bookkeeping churn measured in [ADR 0006](./0006-split-coordinator-work-runs-and-conversation.md).

---

## Phased Execution Plan

1. **Phase 1 — Trial Wake Gate + Split Mode + Manager Desk (`#1087` + `#1112` + `COORD_MODE=split` + `#1066`):**
   - Measure `#1087` (`cminder-wake-gate.sh`) on the `corpusminder` swarm.
   - Close the split-mode gap (`#1112`): let `coord_split_decide` consult CorpusMinder's wake gate too (so `COORD_MODE=split` benefits from `RECORD` / `ASK_OPERATOR` filtering without needing a resident pane).
   - Land `#1066` / `corpusminder-spring#2995` so the operator reads/acts in CorpusMinder instead of tmux scrollback.
2. **Phase 2 — Prune Resident-TUI Dead Weight & Modularize Watcher:**
   - Do **not** decompose resident-TUI clusters only to delete them. Retire or quarantine the Section B coordinator-TUI clusters once split + CorpusMinder UI is the default path, then execute the [decomposition plan](./coordinator-watch-decomposition-assessment.md) on the remaining ~9–10k lines (or replace just the watcher loop with a small typed Python supervisor that shells out to the existing Bash execution primitives).
3. **Phase 3 — Track `#3620` Slices Without Duplication:**
   - As `corpusminder-spring` absorbs hands/process supervision (`#3629` `swarm` user, worker start, merges), retire the corresponding runner glue slice-by-slice while keeping deterministic safety checks intact.
