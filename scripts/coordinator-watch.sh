#!/usr/bin/env bash
#
# coordinator-watch.sh — wake the coordinator on worker-finished events.
#
# Long-running daemon. Watches every worker's `.swarm/tasks/done/` dir
# under the given project. When a new outcome JSON appears there (i.e. a
# worker finished a task), wakes the coordinator via `llm-start.sh` so
# it can triage / re-dispatch / merge / etc.
#
# Pairs with the queued protocol from worker-listener.sh — proves the
# "event-driven coordinator" upgrade path described in the README.
#
# Usage:
#   coordinator-watch.sh [project-dir]
#   coordinator-watch.sh --check-stale [project-dir]
#                           (issue #296) Cheap, one-shot: print this
#                           project's watcher state (pid, start time, script
#                           path, script mtime at launch vs. now) and exit
#                           0 FRESH (a live watcher, on-disk script unchanged
#                             since it started),
#                           1 STALE (a live watcher, but the on-disk script
#                             has changed since it started — see
#                             WATCHER_STALE_CHECK below for why this happens
#                             and for the self-check that normally catches
#                             it without needing this command run by hand),
#                           2 no state file at all (no watcher has ever run
#                             for this project-dir), or
#                           3 NOT RUNNING (a state file exists, but its
#                             recorded pid isn't alive — the watcher exited
#                             since it last wrote that file, e.g. ONCE=1, a
#                             crash, or WATCHER_STALE_CHECK's own shutdown;
#                             the state file is never removed on exit, so
#                             this liveness check is what keeps a corpse
#                             from reading as FRESH).
#                           Reads <project-dir>/.swarm/coordinator-watch.state,
#                           written by a live watcher at startup — no tmux,
#                           only a `kill -0` liveness probe (no signal sent,
#                           just existence), never touching the running
#                           daemon's actual behavior.
#
# Env vars:
#   DEBOUNCE_SECS=30        Window during which repeated events coalesce
#                           into a single coordinator wake. Prevents runaway
#                           when many workers finish near-simultaneously.
#   DRY_RUN=0               Set to 1 to log what would happen without
#                           actually invoking llm-start.sh.
#   ONCE=0                  Set to 1 to exit after first successful wake.
#                           Useful for smoke-testing.
#   LLM_START=<path>        Override path to llm-start.sh.
#   WAKE_PROMPT=<text>      Prompt sent to the coordinator on wake.
#   WATCH_OUTBOX=1          (issue #129) Also watch every worker's
#                           `.swarm/tasks/outbox/` dir. When a worker drops
#                           a message file (`*.md`, atomic mktemp+mv) there,
#                           wake the coordinator with a message-triage prompt
#                           instead of the outcome top-up prompt. This is the
#                           worker→coordinator mid-task channel: workers
#                           can't reach the coordinator's tmux socket (not
#                           mounted — docs/tmux-as-channel.md §2a), so the
#                           outbox file + this doorbell is how a worker says
#                           anything before its terminal outcome lands.
#                           Messages the coordinator has handled are archived
#                           to `outbox/processed/` (never re-triggers). Set
#                           to 0 to disable outbox watching entirely.
#   OUTBOX_WAKE_PROMPT=<text>
#                           Override the coordinator prompt used for outbox
#                           wakes. Default (built per-event) names the
#                           triggering message path and instructs a full
#                           scan of $WORKSPACE/wt-issue-*/.swarm/tasks/outbox/
#                           — so messages coalesced away by the debounce
#                           window are still picked up on the next wake.
#   POLL_SECS=2             Polling interval (used only in polling-mode
#                           fallback when inotifywait is unavailable).
#   POST_OUTCOMES=0         Set to 1 to also run sweep-swarm-outcomes.sh
#                           on each detected outcome. Posting is naturally
#                           idempotent via .posted markers, so this fires
#                           outside the wake-debounce window — every
#                           outcome gets audit coverage even when wakes
#                           are coalesced. Honors $OUTCOME_HOOK; falls
#                           back to dry-run stub if unset.
#   SWEEP=<path>            Override path to sweep-swarm-outcomes.sh.
#   WATCHER_AUTOCLOSE=1     Set to 0 to disable automatic cleanup of
#                           finalized workers before each coord.wake. When
#                           enabled (default), invokes kill-finished-workers.sh
#                           with --with-worktree --yes plus a PR-state flag
#                           chosen by WATCHER_AUTOCLOSE_MODE (below) so
#                           eligible workers fully reap (window + worktree +
#                           local branch) and free their slot. OPEN PRs and
#                           "no PR yet" cases are always left untouched,
#                           regardless of mode.
#   WATCHER_AUTOCLOSE_MODE=merged
#                           (issue #237) Which terminal PR states count as
#                           "eligible to reap" for WATCHER_AUTOCLOSE, applied
#                           consistently at both autoclose call sites (the
#                           outcome-triggered cleanup_eligible_workers call
#                           and the WATCH_PR_POLL_SECS pr_poll_pass backstop
#                           below):
#                             merged     (default) STRICT — only a MERGED PR
#                                        is reap-eligible
#                                        (kill-finished-workers.sh --merged-only).
#                                        A CLOSED-without-merge PR is left
#                                        alone entirely: window, worktree, and
#                                        branch all stay put, and pr_poll_pass
#                                        doesn't even log terminal_pr_detected
#                                        for it — a closed-without-merge PR is
#                                        a rejection/oddity the operator likely
#                                        wants to inspect, not a clean success
#                                        like a merge.
#                             finalized  MERGED *or* CLOSED is reap-eligible
#                                        (kill-finished-workers.sh
#                                        --pr-finalized) — this is the
#                                        behavior WATCHER_AUTOCLOSE had before
#                                        this knob existed. CLOSED PRs are
#                                        treated as terminal — the user said
#                                        no — but origin/fix/issue-N is
#                                        preserved by kill-worktree.sh, so
#                                        accidental closures are recoverable
#                                        via `gh pr reopen N`.
#                           The WATCH_ORPHAN_SWEEP_SECS orphan sweep below is
#                           NOT gated by this knob — it always runs
#                           reap-orphan-worktrees.sh --pr-finalized. That
#                           sweep only ever reaches worktrees whose tmux
#                           window is already gone (see its own header
#                           comment), so there's no live window/scrollback
#                           left to preserve for operator inspection either
#                           way — the "leave it for review" motivation behind
#                           this knob doesn't apply there.
#
#   WATCH_PR_POLL_SECS=60   (issue #119) The outcome-driven trigger above
#                           only fires when a NEW outcome.json appears —
#                           but outcome.json is written once, usually
#                           right after the PR is opened. A PR that merges
#                           later (parked interactive worker, or the user
#                           batch-merging while away) never produces a
#                           second outcome.json, so the reap pass never
#                           re-runs for it. This knob starts an independent
#                           background timer that, every N seconds, runs a
#                           single `gh pr list --state all` call across all
#                           worker branches and re-fires the WATCHER_AUTOCLOSE
#                           reap pass if any tracked worktree's PR has gone
#                           MERGED/CLOSED. Set to 0 to disable (falls back to
#                           the original outcome-only behavior). Gated by
#                           WATCHER_AUTOCLOSE — if that's 0, detection still
#                           logs but no reap fires. Same poll also powers the
#                           check-on-done PR-open backstop (see
#                           WATCH_CHECK_ON_DONE).
#
#                           (issue #225) A terminal PR only becomes a
#                           reap_hit here if a LIVE iss-N tmux window
#                           actually exists — kill-finished-workers.sh
#                           (invoked by cleanup_eligible_workers) iterates
#                           live windows only, so a worktree that outlived
#                           its window (session restart, docker daemon
#                           restart — cf. #217) can never be reaped by that
#                           path. Such window-less worktrees are logged
#                           once (not every poll) as watch.pr_poll
#                           reason=orphan_no_window and left to the slower
#                           WATCH_ORPHAN_SWEEP_SECS sweep below, which
#                           walks worktree DIRECTORIES instead of tmux
#                           windows and can actually clear them.
#   WATCH_ORPHAN_SWEEP_SECS=3600
#                           (issue #225) Independent, much slower timer
#                           that runs reap-orphan-worktrees.sh --pr-finalized
#                           --yes to clear worktrees whose tmux window is
#                           already gone but the directory + local branch
#                           survive with a finalized (MERGED/CLOSED) PR —
#                           exactly the case WATCH_PR_POLL_SECS's
#                           kill-finished-workers.sh pass can't reach. Runs
#                           from the same background timer loop, gated by
#                           WATCHER_AUTOCLOSE (set that to 0 to disable all
#                           auto-reaping, including this). Set to 0 to
#                           disable just the orphan sweep while keeping the
#                           window-based reap on WATCH_PR_POLL_SECS. Honors
#                           DRY_RUN. Override REAP_ORPHAN to point at a
#                           non-standard reap-orphan-worktrees.sh.
#                           Like WATCH_PR_POLL_SECS, the first sweep fires on
#                           the timer loop's very first tick (not one full
#                           interval after startup) — every coordinator-watch
#                           restart runs one immediately. This is a real
#                           (non-dry-run, --yes) reap-orphan-worktrees.sh
#                           pass, not just a detection poll; its own
#                           min-age-days/clean-tree/PR-finalized predicate is
#                           what keeps this safe on a frequent-restart dev
#                           loop, not sweep timing.
#   WATCH_BG_VIOLATION_SWEEP_SECS=60
#                           (issue #298) Fallback layer for the foreground-
#                           only rule (prompts/worker.md § "Run long commands
#                           in the foreground"). sandbox.sh's
#                           CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 (#301) is
#                           the primary, mechanical enforcement for claude
#                           workers, but a project can opt out of it
#                           (SANDBOX_ALLOW_BACKGROUND_TASKS=1) and gemini/
#                           codex have no equivalent switch at all — for
#                           those the prompt rule remains the only guard.
#                           This sweep runs from the same background timer
#                           loop as pr_poll_pass/orphan_sweep_pass above
#                           (cheap: local capture-pane only, no gh/network
#                           calls) and greps every iss-* window's rendered
#                           pane, PLUS the coordinator's own window (issue
#                           #385 — #383/#384 closed the mechanical switch for
#                           claude coordinators, but this sweep is the
#                           backstop for gemini/codex coordinators and any
#                           future path that reopens the door, and the #298
#                           incident that motivated this whole sweep was
#                           itself a coordinator pane, not a worker one), for
#                           WATCH_BG_VIOLATION_PATTERN — the background-shell
#                           UI markers Claude Code leaves behind ("Running in
#                           the background", "N shells still running" at
#                           rest). A NEW sighting (edge-triggered via the
#                           BG_VIOLATION_LOGGED dedup map, so a still-open
#                           background shell doesn't re-fire every sweep) is
#                           delivered per role: a worker window gets a
#                           `kind: fyi` message dropped into that worker's
#                           own .swarm/tasks/outbox/ — reusing the existing
#                           WATCH_OUTBOX wake path (on_message) instead of
#                           inventing a second one, so the violation reaches
#                           the coordinator's wake report the same way a
#                           worker-authored outbox message does; the
#                           coordinator window has no outbox of its own, so
#                           it gets only a watch.bg_violation events.log line
#                           and relies on prompts/coordinator.md's per-wake
#                           self-check to surface it on the next wake digest
#                           (issue #385's chosen delivery — no new wake
#                           plumbing). Set to 0 to disable. See
#                           bg_violation_sweep_pass for the detection logic
#                           and prompts/coordinator.md's existing "If a
#                           worker backgrounds anyway" / bg-violation
#                           self-check guidance for what the coordinator does
#                           once it sees this (flag it — never autoremediate
#                           a possibly mid-task worker; for its own pane,
#                           just report the finding, since there's no other
#                           agent to hand it to).
#   WATCH_BG_VIOLATION_PATTERN
#                           (issue #298) Override the grep -E pattern
#                           bg_violation_sweep_pass matches against each
#                           iss-* window's cleaned (ANSI-stripped) pane text.
#                           Defaults to the two Claude Code UI markers named
#                           above.
#   WATCH_TIMEOUT_RETRY_SWEEP_SECS=60
#                           (issue #467) Mechanical backstop for the
#                           prompts/worker.md § "Stop after two timeouts on
#                           the same command" rule — a command that can
#                           never finish inside the timeout it's wrapped in
#                           looks, on every single tick, like an active,
#                           healthy worker ("Running…"); nothing distinguishes
#                           a 9th doomed retry from a 1st legitimate one
#                           until an operator notices the step has run for
#                           hours (the fand-etl#1010 incident this issue
#                           documents: 9 attempts, 2h40m, before anyone
#                           asked). Runs from the same background timer loop
#                           as bg_violation_sweep_pass above (cheap: local
#                           capture-pane only) and counts
#                           WATCH_TIMEOUT_RETRY_PATTERN hits in each iss-*
#                           window's last 200 captured lines — the worker
#                           rule above asks a worker to echo a
#                           WATCH_TIMEOUT_HIT marker every time a command it
#                           ran exits 124. A count at or above
#                           WATCH_TIMEOUT_RETRY_MIN_COUNT fires a NEW sighting
#                           (edge-triggered via the TIMEOUT_RETRY_LOGGED
#                           dedup map, cleared once the count drops back
#                           under the threshold — e.g. the markers scroll
#                           out of the 200-line capture, or the worker
#                           actually stops), delivered as a `kind: fyi`
#                           outbox message (same WATCH_OUTBOX path
#                           bg_violation_sweep_pass uses) plus a
#                           watch.timeout_retry events.log line either way.
#                           Detection only — never kills a window or touches
#                           the worktree; prompts/coordinator.md names the
#                           sighting as a reason to inspect the pane, not
#                           something to report as progress. Counting within
#                           a fixed 200-line capture instead of a real
#                           60-minute clock is a deliberate approximation
#                           (capture-pane has no reliable per-line
#                           timestamps to window on) — NOT a guaranteed
#                           tighter-or-equal match for "3 in 60 minutes" in
#                           either direction (a self-review finding:
#                           redirecting each attempt's own output to a
#                           file, per worker.md's own rule, means each
#                           attempt leaves only a handful of pane lines, so
#                           200 lines can span many hours of quiet
#                           scrollback — looser than 60 minutes, not
#                           tighter). Combined with the per-pane-not-
#                           per-command gap below, this sweep can fire on
#                           markers from unrelated episodes hours apart.
#                           Accepted: same "backstop for the common case,
#                           not a hard guarantee" trade-off as the marker
#                           format below, and still detection-only — a
#                           false positive costs the coordinator one look
#                           at a pane, not an action. Set to 0 to disable.
#                           See timeout_retry_sweep_pass.
#   WATCH_TIMEOUT_RETRY_PATTERN
#                           (issue #467) Override the grep -E pattern
#                           timeout_retry_sweep_pass matches against each
#                           iss-* window's cleaned pane text. Defaults to the
#                           WATCH_TIMEOUT_HIT marker named above OR the Bash
#                           tool's own kill text "Command timed out after N"
#                           (issue #599: a tool-killed command never reaches
#                           the marker echo). Not
#                           line-anchored: Claude Code renders a Bash tool's
#                           stdout indented under a `⎿` glyph, not at column
#                           0, so an anchor would never match the real echo
#                           either (a self-review finding — tried and
#                           reverted). A worker's own prose naming the
#                           marker (e.g. narrating a decision-needed message)
#                           is instead excluded by a self-match guard in
#                           timeout_retry_sweep_pass, the same mechanism
#                           bg_violation_sweep_pass already uses.
#   WATCH_TIMEOUT_RETRY_MIN_COUNT=3
#                           (issue #467) Minimum WATCH_TIMEOUT_RETRY_PATTERN
#                           hits within the capture window before
#                           timeout_retry_sweep_pass fires (the issue's "3 or
#                           more" threshold).
#   WATCH_OOB_MERGE_ALERT=1 (issue #1203, default on) Alert when a PR merges into the
#                           default branch WITHOUT going through swarm-merge.sh
#                           or worker-merge.sh. Nothing on GitHub stops a raw
#                           `gh pr merge` (workers hold the operator's gh token;
#                           private free-plan repos have no branch protection),
#                           so detection is the safety net. Each pass lists PRs
#                           merged into the default branch since its cursor and
#                           alerts on any with no `merge.done pr=<N>` event in
#                           events.log and no SWARM_WORKER_MERGE audit comment
#                           (worker-merge.sh runs in the sandbox and cannot log
#                           events; read per PR only when it is about to alert). The alert is one urgent coord-inbox note
#                           (kind oob_merge) plus one Needs-you item naming who
#                           merged it and the head sha. A merge the operator made
#                           in the GitHub web UI alerts too; the note says so, so
#                           the operator can dismiss it. 0 disables.
#   WATCH_OOB_MERGE_SWEEP_SECS=300
#                           (issue #1203) How often the pass above runs. 300, not 60:
#                           ~10 swarms share one 5,000-point hourly GraphQL budget
#                           (exhausted 2026-12-19, issues #1209/#1210). The list query
#                           fetches no comments; a PR's comments are read only when it
#                           has no merge.done event and is about to alert.
#   WATCH_OOB_MERGE_GRACE_SECS=120
#                           (issue #1203) A merge younger than this is not judged
#                           yet: swarm-merge.sh logs merge.done and worker-merge.sh
#                           posts its audit comment only AFTER gh pr merge returns.
#   WATCH_ACTIVITY_POLL_SECS=300
#                           (issue #392) Every wake trigger above — the
#                           outcome-driven backend, WATCH_PR_POLL_SECS,
#                           WATCH_ORPHAN_SWEEP_SECS — either reacts to a file
#                           a WORKER wrote, or only looks at PRs/worktrees
#                           this swarm still has a live tmux window or
#                           worktree directory for. An operator who resolves
#                           something entirely out-of-band — merging or
#                           closing a PR, or closing an issue, straight in
#                           the GitHub web UI, for a worker that was reaped
#                           long ago — produces none of those: no new
#                           outcome.json, no live window, no worktree left to
#                           poll from. The coordinator can sit there
#                           reporting a decision as "pending your call" for
#                           however long it takes a human to next look at the
#                           pane, because nothing ever tells it the human
#                           already acted (the incident this closes: PR
#                           #1070 merged / #1064 closed in the web UI,
#                           coordinator still parked on both ~35 minutes
#                           later — issue #392).
#
#                           This runs on its own timer, independent of every
#                           reap pass above: two `gh ... list --search
#                           "<field>:>=<cursor>"` calls per tick (PRs merged,
#                           issues closed since the last tick), where the
#                           cursor is simply "when did we last check" —
#                           advanced ACTIVITY_POLL_OVERLAP_SECS BEHIND the
#                           actual query time (issue #392 self-review: gh's
#                           search index can lag the real merge/close by a
#                           few seconds, so cutting the cursor exactly at
#                           query time risks permanently skipping an item
#                           that isn't indexed yet). That overlap means the
#                           same item can appear in two consecutive polls —
#                           the ACTIVITY_ANNOUNCED_PR/_ISSUE maps (process-
#                           local, reset on watcher restart, same as every
#                           other timer-loop dedup state here) skip anything
#                           already announced. A hit wakes the coordinator
#                           (its own debounce clock, LAST_ACTIVITY_WAKE, so
#                           it can't be swallowed by an unrelated outcome/
#                           outbox wake, or swallow one) with a message
#                           naming what changed — see activity_poll_pass/
#                           on_activity. Set to 0 to disable.
#
#                           Concurrency (issue #392 self-review): unlike
#                           every prior wake trigger, on_activity fires from
#                           run_watch_timer_loop's own backgrounded subshell
#                           — a genuinely separate OS process from the main
#                           watcher process that on_outcome/on_message run
#                           in. llm-start.sh's live-REPL reprompt path
#                           (reprompt_inject) pastes through one FIXED,
#                           otherwise-unlocked tmux buffer name — safe only
#                           because every prior caller ran serialized in the
#                           same process. All three wake functions now flock
#                           COORD_WAKE_LOCK around their llm-start.sh call so
#                           at most one is ever in flight; see that lock's
#                           own header comment.
#
#                           Noise control, two checks (both applied to the
#                           merged-PR loop AND the closed-issue loop — a
#                           merged PR with "Closes #N" auto-closes issue #N
#                           too, so a merge already suppressed by either
#                           check would otherwise still slip through as a
#                           same-event "issue closed" line):
#                             - reason=skipped_self_reaped: a reap.window
#                               event for this issue number is logged at or
#                               after the poll's cursor — this swarm's OWN
#                               pr_poll_pass/cleanup_eligible_workers
#                               pipeline already reaped it in the same
#                               window, so it already knows.
#                             - reason=skipped_worktree_live (issue #392
#                               self-review): $WORKSPACE/wt-issue-<N> still
#                               exists — there's a real gap between a
#                               swarm-driven merge and reap.window's log
#                               line landing (up to WATCH_PR_POLL_SECS,
#                               longer if the kill gate defers), and a
#                               still-live worktree means pr_poll_pass's own
#                               reap machinery just hasn't reached this one
#                               yet, not that an operator acted out-of-band
#                               — exactly the case this feature (workers
#                               "reaped long ago") isn't meant to cover;
#                               left for pr_poll_pass's own next tick.
#                           Either way, this poll skips announcing it rather
#                           than waking the coordinator over its own action.
#   ACTIVITY_POLL_OVERLAP_SECS=30
#                           (issue #392) How far behind the actual query
#                           time to advance activity_poll_pass's cursor —
#                           see WATCH_ACTIVITY_POLL_SECS's header comment for
#                           why. The ACTIVITY_ANNOUNCED_PR/_ISSUE dedup maps
#                           make raising this safe against the resulting
#                           overlap; it should track how long gh's search
#                           index can realistically lag, not how noisy a
#                           larger value would be.
#   ACTIVITY_WAKE_PROMPT=(built-in)
#                           (issue #392) Override the coordinator prompt used
#                           for an activity-poll wake. Default names what
#                           activity_poll_pass found and asks the coordinator
#                           to reconcile its own picture of outstanding
#                           decisions/PRs against it.
#   WATCH_WORKTREE_SWEEP_SECS=60
#                           (issue #439) Detects a worktree that vanished
#                           without going through any blessed reap path — the
#                           SAMlytics incident: a bare `git worktree remove`
#                           (or `rm -rf`) run outside kill-worktree.sh and
#                           its callers destroys any brief still queued in
#                           that worktree's .swarm/tasks/{inbox,processing,
#                           outbox}/ with no salvage and no record at all,
#                           and today nothing notices. Every one of the
#                           three sites in this codebase that actually
#                           remove a worktree — kill-worktree.sh (covering
#                           this script's callers), reap-orphan-worktrees.sh's
#                           reap_dangling, and swarm-merge.sh's fallback
#                           removal (issue #446; see kill-worktree.sh's own
#                           header comment for the full topology) — now logs
#                           a `reap.worktree` event on a successful removal,
#                           so this sweep can diff `git
#                           worktree list` against its own in-memory
#                           inventory (seeded on the first tick — a worktree
#                           already gone before the watcher started is never
#                           flagged) and treat a disappearance with no
#                           matching reap.worktree event logged since it was
#                           last confirmed present as unblessed
#                           (deliberately NOT reap.window too — see
#                           wt_reap_event_since's own header comment).
#                           Local-only (git + events.log, no
#                           network), so this runs on the same cheap cadence
#                           as WATCH_BG_VIOLATION_SWEEP_SECS. The runtime
#                           analog of llm-start.sh's stranded-worktree
#                           warning (issue #376), which only ever fires once
#                           at session/watcher startup. A hit writes a
#                           coord-inbox entry (issue #430 idiom: durable, no
#                           doorbell — the worktree is already gone, so
#                           nothing here is urgent enough to interrupt a live
#                           turn) pointing at .swarm/salvaged/ and this
#                           issue's PR history. Set to 0 to disable. See
#                           worktree_vanish_sweep_pass.
#   WATCH_PENDING_BRIEF_SWEEP_SECS=300
#                           (issue #439) Backstop for requeue.sh's
#                           `SWARM_PENDING_BRIEF: queued` PR marker
#                           (notify_pr_pending_brief), which can only post
#                           at the moment a brief is queued — if the target
#                           branch has no PR yet (the SAMlytics timeline: a
#                           follow-up queued at 18:36, PR opened at 18:45),
#                           the marker never posts, and nothing ever catches
#                           up once the PR exists. On this timer, every own
#                           worktree with a real (non-tmp) file sitting in
#                           .swarm/tasks/inbox/ (worker_pending_brief) and an
#                           OPEN PR whose latest SWARM_PENDING_BRIEF marker
#                           isn't already "queued" gets one posted now — same
#                           anchor comment and idempotency contract as
#                           requeue.sh's own marker, so worker-listener.sh's
#                           clear_pr_pending_brief_marker clears it exactly
#                           the same way once the queue drains. Does real
#                           `gh` calls per own worktree, so this runs on a
#                           slower cadence than the local-only sweep above —
#                           comparable to WATCH_ACTIVITY_POLL_SECS. Set to 0
#                           to disable. See pending_brief_marker_sweep_pass.
#   SWARM_PR_STATUS=1 / WATCH_PR_STATUS_SWEEP_SECS=60
#                           (issue #536) On this timer, post a `swarm/worker`
#                           commit status on the head SHA of every open PR whose
#                           branch is an own worker worktree's branch: pending
#                           "working: iss-N, busy as of HH:MM" / "idle: waiting
#                           on review/input" / "held by coordinator" (COORDINATOR
#                           HOLD banner), failure "no worker attached" (draft, no
#                           iss-N window), success "ready" (not draft). Reposts
#                           only when (sha, state, description) changes (the
#                           "as of" time is not part of the comparison). Needs a
#                           token with statuses:write; an API error logs
#                           pr.status.skip reason=api_error and backs off 4x the
#                           interval. SWARM_PR_STATUS=0 or SECS=0 disables. See
#                           pr_status_sweep_pass.
#   WATCH_STRANDED_BRIEF_SWEEP_SECS=60
#                           (issue #448) Generalizes llm-start.sh's
#                           warn_stranded_worktree_briefs (issue #376) from a
#                           one-shot session-start check into a periodic,
#                           mid-session sweep. That startup check only ever
#                           runs once, when a tmux session is (re)created —
#                           real incident, fand-app 2026-09-20: window
#                           iss-1112 was reaped in parked/window-only mode
#                           (kill-finished-workers.sh, no --with-worktree —
#                           deliberately keeps the worktree, so nothing here
#                           is a salvage concern) while a claimed brief from
#                           the previous day still sat in the worktree's
#                           .swarm/tasks/processing/. With no live iss-1112
#                           window left to drain it and no session restart in
#                           sight, the brief was invisible from the moment of
#                           the reap until whenever the swarm next happened to
#                           restart — it was only found by a manual
#                           cross-swarm audit. On this timer, for every own
#                           worktree (own_worktree_dirs_for_scan, the #357-safe
#                           enumeration every other sweep here uses) with a
#                           real (non-tmp) file in .swarm/tasks/inbox/ or
#                           processing/ and no live iss-N window
#                           (has_live_window), writes ONE coord-inbox entry
#                           (issue #430 idiom: durable, no doorbell — a brief
#                           that has already been sitting there survives one
#                           more sweep interval fine) naming the worktree, the
#                           queued file(s), and their age. STRANDED_BRIEF_LOGGED
#                           dedups per issue so an already-reported strand
#                           doesn't re-ring every tick (mirrors ORPHAN_PR_LOGGED's
#                           pattern in pr_poll_pass); it's cleared the moment
#                           either condition resolves — a live window reappears
#                           (re-provisioned) or the queue empties (archived) —
#                           so a future re-strand of the same issue number
#                           reports again. Detection only: never respawns a
#                           worker or moves a brief — the coordinator judges
#                           relevance (the PR may already be merged) exactly as
#                           it does for worktree_vanish_sweep_pass's findings.
#                           Local-only (filesystem + `tmux list-windows`, no
#                           network), so this runs on the same cheap cadence as
#                           WATCH_WORKTREE_SWEEP_SECS. Set to 0 to disable. See
#                           stranded_brief_sweep_pass. Worktrees carrying a
#                           .swarm/sidelined marker (issue #622) are skipped:
#                           sideline_wake_pass owns their queued briefs.
#   WATCH_SIDELINE_SECS=1800 (issue #622, default on since #841) Sideline a worker whose iss-N window
#                           has printed nothing for this many seconds (tmux
#                           window_activity), whose pane is not mid-turn
#                           (worker_pane_busy) and whose inbox is empty:
#                           sideline-worker.sh stops the window and container
#                           (freeing its MAX_WORKERS and HOST_MAX_WORKERS
#                           slot) and keeps worktree, branch and PR. Reason
#                           is finished (nothing claimed), stalled (a brief
#                           still in processing/) or waiting (also an
#                           unprocessed decision-needed outbox message); the
#                           last two write a coord-inbox note, since only a
#                           new brief brings that worker back. 0 = off
#                           e.g. 3600 in <project>/.swarm/.env.
#   WATCH_SIDELINE_SWEEP_SECS=60
#                           (issue #622) Cadence of sideline_idle_pass and
#                           sideline_wake_pass. The wake pass runs even with
#                           WATCH_SIDELINE_SECS=0, so a by-hand
#                           sideline-worker.sh is woken too: a sidelined
#                           worktree with a brief in inbox/ (requeue.sh) is
#                           re-spawned via `provision-worker.sh --wake`,
#                           which runs the usual caps and host admission —
#                           a cap refusal (issue #664; except spawn_stagger/host_load, #758) is not retried every tick: it
#                           waits until the iss-* window set changes or
#                           WATCH_WAKE_BACKOFF_SECS=300 passes. Exit 6 (slow start, issue #1304)
#                           waits WATCH_WAKE_SLOW_GRACE_SECS=600 for the brief to be
#                           claimed. Other failures write one coord-inbox note per issue.
#                           0 disables both passes.
#   COORD_WAKE_RETRY_SECS=15
#                           (issue #422, #366 part B) llm-start.sh's
#                           reprompt_inject refuses to paste a wake over a
#                           coordinator composer that holds an unsubmitted
#                           human draft — it defers instead (exit 3) rather
#                           than risk pasting mid-sentence into someone's
#                           in-progress message (the corpusminder-spring
#                           incident, 2026-09-14, that prompted this: a
#                           default WAKE_PROMPT landed mid-draft and got
#                           Enter'd before the operator could stop it).
#                           on_outcome/on_message/on_activity all persist a
#                           deferred prompt to COORD_WAKE_PENDING_FILE
#                           (coord_wake_set_pending) instead of dropping
#                           it, and this timer — same gate-inside-the-
#                           tighter-loop shape as WATCH_PR_POLL_SECS —
#                           retries it (coord_wake_retry_pass) until the
#                           composer clears and the prompt actually lands.
#                           Set to 0 to disable retrying (a deferred wake
#                           then just stays deferred).
#   COORD_WAKE_DEFER_WARN_SECS=300
#                           (issue #422) How long a wake can sit deferred
#                           before coord_wake_retry_pass logs one loud WARN
#                           (repeated at this same interval, not every
#                           retry tick) rather than retrying in total
#                           silence. The retry itself never gives up — a
#                           deferred wake must not be dropped — but a
#                           composer that reads dirty on every single retry
#                           is itself worth a human's attention, especially
#                           given reprompt_composer_dirty's one known
#                           false-positive source (Claude Code's dimmed
#                           autofill suggestion reads identically to a real
#                           draft in a plain-text capture-pane — see that
#                           function's header comment in llm-start.sh).
#   COORD_INBOX_DIR=(auto)  (issue #430) <project>/.swarm/coord-inbox/ — every
#                           outcome/outbox/activity-poll wake writes its full
#                           payload here (mktemp+mv, mirroring the worker
#                           outbox convention) BEFORE any doorbell is even
#                           considered, so a lost or deferred doorbell paste
#                           never loses the content itself — only the nudge
#                           to go look. prompts/coordinator.md's "Inbox"
#                           section has the coordinator-side triage contract
#                           (scan at the start of every turn and after
#                           finishing an operator request; archive handled
#                           items to coord-inbox/processed/). Not itself
#                           overridable — derived from PROJECT_DIR, same as
#                           COORD_WAKE_PENDING_FILE.
#                           (issue #461) Both backends also watch this
#                           directory itself (inotify: a case arm on the
#                           same recursive $WORKSPACE watch, plus a
#                           startup drain before it attaches; poll: its
#                           own scan_inbox_drops/dispatch_inbox_drops,
#                           re-run every tick with no baseline — see that
#                           function's header for why it is deliberately
#                           NOT folded into scan_outcomes), dispatching
#                           any *.md arrival through on_inbox_drop. Before
#                           this fix, a file written here by something
#                           OTHER than this watcher's own coord_inbox_write
#                           calls — a util-pane driver script dropping a
#                           done-note, the sanctioned no-polling way to
#                           signal completion into the inbox — triggered no
#                           dispatch path at all, so it could sit unnoticed
#                           indefinitely if no unrelated outcome/outbox/
#                           activity wake happened to also fire (observed:
#                           2h23m, coordinator idle with zero workers).
#                           on_inbox_drop runs the same debounce/hold-gate/
#                           llm-start path as on_outcome/on_message/
#                           on_activity the first time it sees a given
#                           file; for a file one of THOSE just wrote (they
#                           always land here too), or one it already
#                           decided on an earlier pass while the note sat
#                           still unprocessed, it instead no-ops via the
#                           COORD_INBOX_SELF_DIR marker — see on_inbox_
#                           drop's own header comment for why that
#                           marker, not a timing assumption about the
#                           shared debounce clock, is what keeps this from
#                           racing the original caller's own retry/ceiling
#                           handling for the same wake, and from
#                           redeciding the same still-pending note on
#                           every later tick.
#   WATCH_SIBLING_SWEEP_SECS=300
#                           (issue #756) Every this many seconds, run
#                           watcher-check.sh --siblings: sibling projects
#                           (next to this one, plus WATCH_SIBLING_ROOTS) whose
#                           watcher is dead, not stopped on purpose, and that
#                           started a worker within WATCH_SIBLING_RECENT_SECS
#                           (default 3 days) get ONE coord-inbox note
#                           (kind watcher_dead, urgent), deduped until that
#                           sibling's watcher is alive or silenced again. It
#                           covers a swarm whose own coordinator never wakes
#                           to run its own check. A watcher stopped with
#                           Ctrl-C / `kill` writes .swarm/watcher-stopped,
#                           and `watcher-check.sh --pause <dir>` writes
#                           .swarm/watcher-paused; either silences the note
#                           for WATCHER_PAUSE_MAX_SECS (default 3 days), and
#                           starting a watcher clears both. 0 disables.
#   WATCH_RUNNER_HEALTH_SECS=300
#                           (issue #899) Every this many seconds, run
#                           ci-runner-health.sh for this project's GitHub repo
#                           (override: CI_HEALTH_REPOS, space separated). A
#                           self-hosted runner that is offline while a job has
#                           queued longer than CI_HEALTH_QUEUE_MINS (default 10)
#                           writes ONE coord-inbox note (kind runner_offline,
#                           urgent) carrying the exact restart command, plus a
#                           watch.runner_offline events.log line. Deduped per
#                           repo+runner until the finding clears, so a long
#                           outage is one note, not one per tick. warn findings
#                           (queue-long, runner-offline) only get a
#                           watch.runner_health events.log line. Listing runners
#                           needs repo-admin rights: set CI_HEALTH_GH_TOKEN if
#                           the watcher's own gh token gets HTTP 403 (logged
#                           once as watch.runner_health_error). 0 disables.
#   COORD_QUIET_WAKES=1     (issue #730) master switch for quiet wakes: 1 = batch non-urgent
#                           inbox kinds (COORD_INBOX_BATCH_SECS) and add "Woke for: <kinds>."
#                           to the nudge, which cues the coordinator's quiet-reply rule;
#                           0 = every item wakes, no suffix, full digest every time.
#   COORD_INBOX_BATCH_SECS=900  (issue #730) with COORD_HOOK_STATE=1 AND COORD_INBOX_WAITER=1: non-urgent inbox
#                           kinds (idle_capacity, ok outcomes, fyi outbox,
#                           dispatch_pause_lifted) wake the coordinator at most once per
#                           this many seconds; urgent kinds (deliver_stall, stranded_brief,
#                           worktree_vanished, sidelined_worker, failed outcomes,
#                           decision-needed / red-CI outbox, unknown kinds) wake at once
#                           and flush the queue. 0 = every item wakes. The typed
#                           waiter_armed fallback waits GRACE + BATCH secs only while
#                           everything pending is non-urgent; urgent keeps GRACE.
#                           (issue #743) With no armed waiter (background tasks off)
#                           the watcher itself holds an all-non-urgent typed doorbell
#                           for the same window (hold reason batch_window) and adds
#                           "Woke for: <kinds>." to the nudge.
#   COORD_INBOX_NUDGE_TEMPLATE=(built-in)
#                           (issue #430) The ONE-LINE doorbell text pasted
#                           into the coordinator's composer once the wake is
#                           allowed to fire — replaces the old practice of
#                           pasting the FULL WAKE_PROMPT/OUTBOX_WAKE_PROMPT
#                           text directly (that text is now the inbox
#                           file's content instead, read on the
#                           coordinator's own schedule). "%N" is substituted
#                           with the current count of unprocessed
#                           coord-inbox/*.md files at paste time.
#   COORD_WAKE_BUSY_RETRY_SECS=30
#                           (issue #430) coordinator_pane_busy() gate on the
#                           doorbell: on_outcome/on_message no longer paste
#                           a wake into a coordinator pane that's mid-turn —
#                           doing so used to let Claude Code queue the paste
#                           and deliver it as an unrelated ❯ user turn
#                           spliced into the middle of whatever the
#                           coordinator was already doing (the fand-app
#                           swarm PR #1108 merge-turn incident, 2026-09-16,
#                           that prompted this issue). A busy pane instead
#                           marks coord_wake_hold_retry_pass (below
#                           on_activity, ticked from run_watch_timer_loop on
#                           this interval) to keep checking; the doorbell
#                           fires as soon as the pane goes idle, or once
#                           COORD_WAKE_BUSY_CEILING_SECS is reached,
#                           whichever comes first. 0 disables this gate
#                           entirely — on_outcome/on_message revert to the
#                           pre-#430 behavior of pasting immediately
#                           regardless of busy state (an explicit rollback
#                           switch, not a recommended setting). Deliberately
#                           a SEPARATE pending file/gate from
#                           COORD_WAKE_PENDING_FILE's dirty-draft deferral
#                           above: a busy pane is safe to force a paste into
#                           (Claude Code queues it) so it gets a ceiling; an
#                           unsubmitted human draft is NOT safe to paste
#                           over at any age, so that one never forces and
#                           only ever warns (COORD_WAKE_DEFER_WARN_SECS).
#   COORD_WAKE_BUSY_CEILING_SECS=900
#                           (issue #430) How long (15 minutes by default)
#                           coord_wake_hold_retry_pass will keep deferring a
#                           busy-pane wake before delivering it anyway
#                           (coord.wake.defer_ceiling) so a long-running
#                           coordinator turn can never starve a wake
#                           forever. 0 disables the ceiling — a busy-deferred
#                           wake then waits indefinitely for the pane to go
#                           idle on its own, same posture as the dirty-draft
#                           case.
#   COORD_HUMAN_IDLE_SECS=600
#                           (issue #459) Hold EVERY doorbell while the
#                           operator has typed into the coordinator's own
#                           Claude Code session within this many seconds.
#                           The #430 gate above only covers a pane that is
#                           mid-turn; a pane BETWEEN turns reads idle, which
#                           is precisely when a human is sitting there
#                           reading and thinking. The operator-reported
#                           symptom this exists for: seven doorbells landing
#                           in twelve minutes while they were working through
#                           a request with the coordinator, each a
#                           legitimately new worker outcome.
#
#                           Unlike every other hold, this one has NO CEILING.
#                           A busy pane is safe to force a paste into
#                           eventually (Claude Code queues it); a session
#                           someone is actively working in is not — forcing
#                           there IS the interruption. Nothing is lost by
#                           waiting: inbox payloads are written
#                           unconditionally (#430), so only the regenerable
#                           nudge waits, and it renders a live count when it
#                           finally rings.
#
#                           0 disables the gate (pre-#459 behavior).
#
#                           Detection is NOT simply "read the last user turn"
#                           — see coord_human_present / human_typed_since. A
#                           pasted doorbell is recorded in the transcript
#                           with origin {kind: human} and promptSource
#                           "typed", identical in shape to a human typing it
#                           (verified on live fand-app transcripts,
#                           2026-09-23). The watcher's own pastes have to be
#                           subtracted, or the gate reads itself as a present
#                           human and mutes the swarm permanently.
#   WORKER_HUMAN_IDLE_SECS=300
#                           (issue #459) Same gate, applied to any of this
#                           project's OWN worker sessions (scoped via the
#                           #357 enumeration, never a flat glob, so a sibling
#                           project's swarm can't hold this one's doorbells).
#                           An operator driving a worker pane by hand is
#                           still the operator being present, and a
#                           coordinator that wakes and re-dispatches
#                           underneath them is the same interruption. Shorter
#                           window than the coordinator's because direct
#                           worker interaction is usually a quick look, not a
#                           conversation. In practice nearly always false,
#                           and costs one mtime check per worktree.
#                           0 disables.
#   COORD_HUMAN_PASTE_GRACE_SECS=15
#                           (issue #459) How far either side of a paste into
#                           the COORDINATOR's own pane the watcher recorded
#                           in its own events.log a typed turn may land and
#                           still be attributed to that paste rather than to
#                           a human. See human_typed_since for why this
#                           correlation is needed alongside the text match,
#                           and why erring large is the safe direction (a
#                           turn misread as machine means the doorbell
#                           rings, never that the swarm goes quiet). Kept
#                           tight because a coord.wake paste is near-instant
#                           (issue #497 self-review, round 10) — see
#                           WORKER_HUMAN_PASTE_GRACE_SECS below for the
#                           much slower worker-spawn path this is
#                           deliberately NOT shared with.
#   WORKER_HUMAN_PASTE_GRACE_SECS=45
#                           (issue #497) Same idea, for a paste into a
#                           WORKER's own pane (its initial brief or a
#                           mid-session redelivery) — wider because that
#                           path spans container/sandbox boot plus agent
#                           launch, not a same-tick paste+Enter.
#   WAKE_DEFER_ON_SWARM_BUSY=0
#                           (issue #459) Opt-in: also hold doorbells while
#                           any own worker is mid-turn or has a brief queued
#                           and unclaimed in its tasks/inbox/.
#
#                           OFF by default, deliberately. Holding doorbells
#                           on worker BUSYNESS was considered for #459 and
#                           rejected: the moment one worker finishes while
#                           others churn, it parks idle needing a top-up, and
#                           this gate suppresses precisely the wake that
#                           would dispatch its next brief. On a long run the
#                           swarm never goes fully quiet, so triage never
#                           re-engages and worker slots bleed. Human presence
#                           is the lever that matches the reported problem;
#                           this knob exists for operators who want the
#                           stricter whole-swarm quiescence rule anyway, and
#                           is ceilinged like pane_busy so it can't starve a
#                           wake forever.
#
#                           Note the asymmetry in what counts as busy: a
#                           brief ALREADY WRITTEN into a worker's inbox and
#                           not yet claimed is busy (dispatched; nothing owed
#                           by the coordinator). A worker parked with an
#                           EMPTY inbox is the opposite — idle and demanding
#                           attention — and never registers as busy here.
#   WATCH_CHECK_ON_DONE=1   Set to 0 to disable check-on-done. When enabled,
#                           the watcher treats a worker as "done" via either
#                           signal: (a) a `.swarm/tasks/status/<id>.json`
#                           file with state "ready-for-review" (fast path,
#                           polled every 2s), or (b) a PR appearing on
#                           fix/issue-N with no status file (backstop, via
#                           the WATCH_PR_POLL_SECS poll). On first done
#                           signal per task (atomic claim via mkdir — losing
#                           path no-ops), resolves the same acceptance check
#                           worker-listener.sh would (brief marker ->
#                           .swarm/check.sh -> WORKER_CHECK_CMD) and runs it
#                           once in a visible tmux pane (issue #561: split into
#                           iss-N, chk-N window fallback, one per issue), recording
#                           the result to `<id>.check.json` and events.log.
#                           (issue #181) If the PR is already MERGED/CLOSED
#                           by the time the claim is won, the check is
#                           skipped entirely (merge already validated the
#                           work) and recorded as state=skipped. The claim
#                           dir doubles as a reap-side guard — see
#                           kill-worktree.sh, which defers removing a
#                           worktree while its check-claim is unexpired —
#                           and is released the moment the check reaches a
#                           terminal outcome, or after CHECK_CLAIM_STALE_SECS
#                           (default WORKER_CHECK_TIMEOUT+300s) if the check
#                           process itself crashed without releasing it.
#   WATCH_SYNTH_OUTCOME     REMOVED (issue #451, α of #450's finding 1). Used
#                           to (issue #314) fabricate a done/<id>.ok.json the
#                           moment maybe_run_check won a check-claim for a
#                           done signal, because the coordinator's
#                           worker-finished wake only triggers on a NEW
#                           done/<id>.{ok,err}.json and default interactive
#                           workers park at the claude REPL indefinitely
#                           without ever making worker-listener.sh write one.
#                           That fix worked but put FIVE independent places
#                           in a position to each decide a task was "done"
#                           and write their own outcome file under a
#                           different task_id — status_poll_pass's real
#                           task_id, pr_poll_pass's invented
#                           "pr-issue-$issue" fallback, and (once the
#                           listener eventually did exit) worker-listener.sh
#                           itself — the same completion recorded 2-3x, each
#                           copy independently re-triggering worker.finish +
#                           coord.wake (#450's corpusminder #708 case: four
#                           ok.json files over 15 minutes for one finish).
#                           Fixed at the source instead: the worker now
#                           writes its own outcome via scripts/task-done.sh
#                           as the mandatory last step of every task
#                           (prompts/worker.md § "Task completion") — that
#                           file lands in the SAME watched path a listener
#                           write always did, so the existing inotify/poll
#                           pickup -> worker.finish -> autoclose ->
#                           debounced coord.wake pipeline fires unmodified,
#                           with no coordinator-side synthesis needed.
#                           maybe_run_check now calls
#                           reconcile_missing_outcome() where synth_outcome
#                           used to fire — it only logs watch.reconcile and
#                           never writes done/*.json. See task-done.sh's own
#                           header for the pre-#451-worktree migration
#                           story. (An earlier version of this PR also had
#                           reconcile_missing_outcome() drop a one-time
#                           inbox reminder brief — removed on self-review:
#                           that file is indistinguishable from a real task
#                           brief to claim_next_task()/WORKER_AUTO_DELIVER,
#                           so it could get "claimed" and dispatched as a
#                           full extra agent session, and a synthesized
#                           "pr-issue-N" task_id in its instructions would
#                           defeat on_outcome's issue-number parser. Pure
#                           logging fully closes the duplicate-record gap
#                           this issue exists for; a safer proactive nudge
#                           is future scope.)
#   CHECK_RUNNER=<path>     Test-only override: when set, check-on-done runs
#                           `$CHECK_RUNNER <worktree> <check_cmd>` synchronously
#                           instead of spawning a real tmux window. Lets tests
#                           exercise the claim/resolve/record logic without a
#                           live tmux session.
#   CHECK_PASS_CLOSE_SECS=10 (issue #561) seconds a passing check pane stays
#                           visible before closing itself.
#   SESSION_NAME=<name>     tmux session check-on-done spawns check panes
#                           in. Default: llm-$(basename PROJECT_DIR), matching
#                           kill-finished-workers.sh / provision-worker.sh.
#   WATCHER_QUIET=0         (issue #38) Set to 1 to suppress the human-
#                           readable pane echo below, restoring silent-
#                           stdout (banner only) — for headless runs or
#                           when piping the watcher's own stdout elsewhere.
#   WATCHER_STALE_CHECK=1   (issue #296) This script's functions are parsed
#                           into the running bash process's memory once, at
#                           startup — a watcher pane, once spawned, keeps
#                           running whatever code existed at that moment
#                           forever, even after a fix lands on disk and is
#                           pulled into the checkout. This is exactly how
#                           issues #265 and #274 both got silently
#                           un-fixed in production: a watcher launched
#                           2026-08-08 misfired a spurious /compact at 16%
#                           context into a live worker pane on 2026-08-16,
#                           despite both issues having been closed days
#                           earlier — the running process simply never
#                           picked up either fix. With this on, a background
#                           loop (run_stale_check_loop) periodically compares
#                           this process's own script file's mtime, as it
#                           was at launch, against its CURRENT on-disk
#                           mtime. A mismatch means a fix (or any other
#                           change) landed since this daemon started; there
#                           is no way to make an already-running bash
#                           process start executing a function body it
#                           already parsed differently, so instead this logs
#                           watch.stale_daemon loudly and shuts the whole
#                           daemon down (all timer loops, not just this
#                           one) via an uncatchable SIGKILL to its process
#                           group — see watcher_check_staleness()'s own
#                           header comment for why a plain SIGTERM (or
#                           Ctrl-C's SIGINT) does NOT reliably work here,
#                           confirmed by code review: this script's own
#                           EXIT/INT/TERM trap catches it and never calls
#                           `exit`, so the poll backend's bare `while true`
#                           loop just keeps looping past it. When
#                           WATCHER_STALE_RESPAWN=1 (the default, see below)
#                           and this pane's identity is known, the shutdown
#                           asks tmux to respawn this same pane before the
#                           kill lands, so the gap is bounded to seconds, not
#                           however long it takes a human to notice. Failing
#                           that (respawn disabled, not running under tmux,
#                           or the respawn attempt itself fails), a human (or
#                           the coordinator) needs to notice the dead pane
#                           and re-run llm-start.sh (WATCH=1, the default, is
#                           idempotent about spawning the watcher — see that
#                           script's own comment). Use
#                           `coordinator-watch.sh --check-stale` (see USAGE
#                           above) to check this cheaply without waiting for
#                           the periodic sweep. Set to 0 to disable the
#                           self-check entirely.
#
#                           Verified end-to-end against a real tmux pane
#                           (issue #296 code review): the SIGKILL takes the
#                           watcher's whole tmux pane down along with it,
#                           since it's the pane's own foreground process
#                           group — so the human-readable "STALE DAEMON"
#                           banner this prints right before shutting down
#                           may never actually be SEEN in the pane.
#                           events.log's watch.stale_daemon line is the
#                           durable record either way; don't rely on
#                           spotting the banner live.
#   WATCHER_STALE_CHECK_SECS=300
#                           How often the self-check above runs. Kept
#                           independent of every other timer interval in
#                           this file on purpose — this check must keep
#                           running even when every other feature
#                           (WATCH_PR_POLL_SECS, WORKER_AUTO_COMPACT, ...)
#                           is disabled, since a stale daemon can misapply
#                           ANY of this file's logic, not just auto-compact.
#   WATCHER_STALE_RESPAWN=1  (issue #405) A bare self-kill on staleness left
#                           a real swarm (fand-etl) wake-dead for ~2 days:
#                           its tmux session had been up since before the
#                           watcher pane died, so it never got a fresh
#                           `llm-start.sh` run to relaunch the watcher, and
#                           nothing else ever did. With this on (the
#                           default), watcher_check_staleness — after logging
#                           watch.stale_daemon and running cleanup_on_exit as
#                           before — checks $TMUX_PANE (set automatically by
#                           tmux for every process it spawns, including the
#                           `split-window` command llm-start.sh uses to
#                           launch this script) and, when set and a `tmux`
#                           binary is on PATH, runs
#                           `tmux respawn-pane -k -t "$TMUX_PANE"`: this
#                           kills whatever's running in the pane (this
#                           process) and immediately restarts the pane's
#                           ORIGINAL start command — the very
#                           coordinator-watch.sh invocation, with the same
#                           env, that llm-start.sh built — which reparses the
#                           now-current script and starts clean (this
#                           script's state is always re-derived at startup,
#                           same as any fresh watcher launch, so there's
#                           nothing to carry across). This is exactly the
#                           manual recovery issue #405 verified by hand
#                           (`tmux respawn-pane -t <session>:util.<pane>`
#                           immediately drained the backlog: synthesized
#                           outcome files, fired the pending wake) — now
#                           automatic. watch.stale_daemon_respawn is logged
#                           only on that command's SUCCESS (exit 0), not
#                           merely on attempting it — a gone/stale pane id or
#                           a dead tmux server exits non-zero and logs
#                           watch.stale_daemon_respawn_failed instead, so the
#                           events.log distinction actually reflects whether
#                           the pane came back, not just whether a respawn
#                           was tried. The uncatchable SIGKILL below still
#                           always runs right after, unconditionally: it's
#                           the backstop for when TMUX_PANE is unset (not
#                           running under tmux — e.g. these tests), `tmux` is
#                           missing, or the respawn attempt itself fails — in
#                           every one of those cases this still degrades to
#                           the old kill-only behavior, never a hang. Set to
#                           0 to keep the pre-#405 kill-only behavior (a
#                           human or the coordinator must notice and re-run
#                           llm-start.sh).
#   AUTO_COMPACT=1          Before waking a long-lived coordinator (live
#                           claude REPL still in the pane, not a fresh
#                           launch), check its context usage and inject a
#                           real `/compact` — not just text in the input
#                           box, an actual submitted command, the same
#                           load-buffer+paste-buffer+Enter mechanism
#                           llm-start.sh's live-REPL reprompt path uses —
#                           if it's at/above the effective threshold (scaled
#                           to the coordinator's own context window; see
#                           AUTO_COMPACT_PCT below). Blocks (polling
#                           capture-pane) until compaction
#                           visibly starts and finishes before proceeding
#                           to the normal wake. Requires
#                           scripts/statusline-with-context.sh to be
#                           installed as the coordinator's statusLine —
#                           that's this feature's only source of context
#                           data (via the probe file it writes); with no
#                           fresh probe file, this is a no-op (fails open,
#                           never blocks the wake). Set to 0 to disable.
#                           After a confirmed compaction, re-checks the
#                           probe once the statusline has had a moment to
#                           re-render — whether a pasted "/compact" is
#                           truly parsed as the slash command (vs. a plain
#                           chat message) isn't verifiable short of a live
#                           session, and a silent miss would otherwise
#                           repeat every wake with no visible symptom. If
#                           usage didn't drop, logs coord.compact.ineffective
#                           loudly rather than let that happen quietly.
#
#                           (issue #210) This wake-path trigger (called from
#                           on_outcome, right before a coord.wake) is one of
#                           TWO triggers into the same maybe_auto_compact —
#                           see AUTO_COMPACT_TICK_SECS below for the other,
#                           a periodic poll-tick trigger that fires even when
#                           no worker ever finishes. maybe_auto_compact takes
#                           a `trigger` arg (wake|poll, defaults to wake) that
#                           is recorded on every coord.compact* event it logs
#                           — see EVENTS LOG below — but otherwise runs
#                           identical logic either way; this wake-path call
#                           site's behavior is unchanged by that addition.
#   AUTO_COMPACT_TICK_SECS=60
#                           (issue #210) A coordinator that stays busy on a
#                           long, purely interactive stretch — the user
#                           driving it directly, no worker ever finishing —
#                           never reaches on_outcome, so the wake-path
#                           trigger above never runs and context can grow
#                           unbounded until a human notices. This starts an
#                           independent tick, from its own dedicated
#                           background process (run_auto_compact_poll_loop —
#                           NOT WATCH_PR_POLL_SECS's run_watch_timer_loop; a
#                           compaction can block for minutes, and sharing
#                           that loop would stall its status/PR polling for
#                           the duration — same reasoning as
#                           WORKER_AUTO_COMPACT's separate loop, see
#                           run_auto_compact_poll_loop's header comment),
#                           that calls maybe_auto_compact with trigger=poll
#                           every AUTO_COMPACT_TICK_SECS — deliberately its
#                           own interval, not reusing WATCH_PR_POLL_SECS's,
#                           so disabling the PR-poll backstop
#                           (WATCH_PR_POLL_SECS=0) doesn't silently disable
#                           this too. Set to 0 to disable just this trigger
#                           while keeping AUTO_COMPACT=1 for the wake path
#                           (the dedicated process itself only starts when
#                           both AUTO_COMPACT=1 and this is nonzero — see the
#                           loop-startup section near the bottom of the
#                           script). Every other precondition (idle cli pane,
#                           fresh probe, threshold) is identical to the
#                           wake-path trigger — see maybe_auto_compact.
#   AUTO_COMPACT_COOLDOWN_SECS=900
#                           (issue #210) Applies ONLY to the poll-tick
#                           trigger above (never to the wake-path trigger —
#                           that one is already rate-limited by DEBOUNCE_SECS
#                           and only runs when a worker actually finishes, so
#                           it needs no extra guard, and adding one there
#                           would violate "wake-path behavior unchanged").
#                           After a poll-tick call to maybe_auto_compact
#                           actually attempts a compaction (i.e. it got far
#                           enough to log a bare coord.compact event —
#                           whether that attempt then finishes cleanly or
#                           turns out coord.compact.ineffective), the poll-
#                           tick trigger suppresses itself for this many
#                           seconds (logging coord.compact.skip
#                           reason=cooldown trigger=poll each tick it would
#                           otherwise have fired) before trying again.
#                           Without this, a probe that hasn't refreshed yet
#                           post-compact (see AUTO_COMPACT_VERIFY_TIMEOUT_SECS)
#                           would still read as over-threshold on the very
#                           next tick and re-inject /compact into a pane
#                           that may just be idling while its statusline
#                           catches up — an unbounded injection loop. Tracked
#                           in-memory by run_auto_compact_poll_loop's own
#                           process (not a file), so it resets on watcher
#                           restart.
#   AUTO_COMPACT_PCT=75
#   AUTO_COMPACT_THRESHOLD_CAP_TOKENS=250000
#                           (issue #273, follow-up to #259) The fixed
#                           AUTO_COMPACT_THRESHOLD_TOKENS below ignores the
#                           coordinator model's own context window — on a
#                           1M-context coordinator (Fable 5) the flat 150k
#                           default triggered a compact at just 15%
#                           capacity, the exact worker-side waste #259 fixed,
#                           just not yet mirrored on the coordinator side
#                           (see the 2026-08-13 fand-guide incident: threshold
#                           150000, used 150883, on a 1M-window coordinator).
#                           probe_ctx_window() reads the SAME statusline probe
#                           file probe_ctx_used() already reads (the
#                           coordinator's context data comes from that probe,
#                           not a rendered pane statusline the way workers'
#                           does — see AUTO_COMPACT above), pulling
#                           context_window.context_window_size instead of the
#                           used-tokens field, and
#                           coordinator_compact_effective_threshold() computes
#                           the actual trigger as min(AUTO_COMPACT_PCT% of
#                           that window, AUTO_COMPACT_THRESHOLD_CAP_TOKENS) —
#                           falling back to the flat AUTO_COMPACT_THRESHOLD_
#                           TOKENS below when the denominator can't be parsed
#                           (probe missing/stale, or a schema mismatch none of
#                           probe_ctx_window()'s jq paths match). Defaults
#                           yield 150000 on a 200k-window coordinator (today's
#                           behavior, unchanged) and 250000 on a 1M-window
#                           coordinator — same 250k cap and same quality
#                           rationale as WORKER_COMPACT_THRESHOLD_CAP_TOKENS
#                           above, kept identical on purpose rather than
#                           tuned separately, since both knobs bound the same
#                           underlying models' effective context capacity.
#   AUTO_COMPACT_THRESHOLD_TOKENS=150000
#                           Used-token threshold that triggers the above for
#                           a coordinator whose window size can't be parsed
#                           from the probe — see AUTO_COMPACT_PCT above. Also
#                           the threshold used verbatim when AUTO_COMPACT_PCT
#                           scaling is effectively a no-op (e.g. probe has no
#                           context_window_size field yet).
#   AUTO_COMPACT_REQUIRE_WINDOW=1
#                           (issue #296) Refuse to inject /compact whenever
#                           the coordinator's context-window SIZE can't be
#                           confirmed at all (probe_ctx_window() fails: no
#                           fresh probe, schema mismatch) — rather than
#                           silently trusting the flat AUTO_COMPACT_THRESHOLD_
#                           TOKENS fallback the threshold computation above
#                           degrades to in that same situation (see
#                           AUTO_COMPACT_PCT above). That flat number (150000
#                           by default) can be a much lower percentage of
#                           whatever the coordinator's TRUE window actually is
#                           than intended — e.g. only 15% of a 1M-token
#                           window — with no way to tell from here. Logs
#                           coord.compact.skip reason=no_window_for_floor when
#                           it refuses this way.
#
#                           An earlier version of this guard instead compared
#                           the window's OBSERVED percentage against a fixed
#                           floor (e.g. 60%) even when the window WAS
#                           successfully parsed — code review caught that
#                           this actively fights AUTO_COMPACT_PCT/
#                           AUTO_COMPACT_THRESHOLD_CAP_TOKENS's own scaling:
#                           on a 1M-token window the cap intentionally targets
#                           250000 tokens (25%, not 60%) specifically to keep
#                           compaction frequent enough to avoid the model's
#                           quality-degradation zone past ~512k tokens (see
#                           AUTO_COMPACT_PCT's header comment) — a flat
#                           percentage floor would have delayed compaction on
#                           every large-context-window coordinator until 60%
#                           regardless of that tuning. This guard therefore
#                           only ever refuses when the window genuinely can't
#                           be read at all; it never second-guesses a
#                           threshold that WAS successfully computed from a
#                           real window size, since AUTO_COMPACT_PCT/
#                           _CAP_TOKENS already handles that correctly. Set to
#                           0 to restore the pre-#296 behavior of trusting the
#                           flat AUTO_COMPACT_THRESHOLD_TOKENS fallback
#                           verbatim, for a deployment that deliberately
#                           relies on it (e.g. a probe that never reports a
#                           window size).
#
#                           Known consequence (code review): probe_ctx_used()
#                           and probe_ctx_window() try DIFFERENT jq field
#                           paths against the same probe payload, so a probe
#                           whose schema includes a used-tokens field but
#                           never a window-size field is a real, reachable
#                           shape — not just a hypothetical. On that shape,
#                           this guard refuses EVERY attempt for as long as
#                           the probe keeps rendering that way: auto-compact
#                           effectively goes dark for the coordinator's whole
#                           session rather than ever falling back to the flat
#                           threshold. That's the intended trade (see the
#                           2026-08-16 incident above), but it's a real
#                           functional loss for that specific probe shape,
#                           not just a one-time skip — events.log will show
#                           repeating coord.compact.skip reason=
#                           no_window_for_floor lines the whole time; that
#                           repetition is itself the signal to either fix the
#                           probe's schema or set this to 0.
#   AUTO_COMPACT_PROBE=<path>
#                           Path to the statusline probe file. Defaults to
#                           the project+role-scoped path
#                           coordinator-claude.sh sets STATUSLINE_PROBE to
#                           for its own claude invocation
#                           (${XDG_RUNTIME_DIR:-/tmp}/claude-statusline-<project-basename>-coordinator.json)
#                           — deliberately NOT the statusline script's own
#                           generic per-UID default, which any other
#                           interactive `claude` session on the same host
#                           would silently clobber. Override only if
#                           you've set STATUSLINE_PROBE to something else
#                           for the coordinator's session specifically.
#   AUTO_COMPACT_PROBE_MAX_AGE_SECS=120
#                           Probe file older than this (mtime) is treated
#                           as stale — the coordinator may not actually be
#                           rendering right now — and the check is skipped
#                           rather than acted on.
#   AUTO_COMPACT_BUSY_PATTERN
#                           Regex checked against (ANSI-stripped) captured
#                           pane content to tell "claude is mid-turn" from
#                           "claude is idle at its input prompt" — both
#                           states show the same pane_current_command, so
#                           this is the only signal available. (issue #252)
#                           Defaults to the "(esc to interrupt)" hint that
#                           accompanies the spinner line for the ENTIRE
#                           duration of any in-flight turn or compaction —
#                           regardless of which present-tense verb Claude
#                           Code renders that cycle — plus the exit-confirm-
#                           pending prompt, which would misfire on a bare
#                           Enter. This replaced an earlier spinner-verb
#                           list (Considering…, Sautéed for, Cooked for,
#                           Baked for, Simmered for, ✻, ✶ — the same list
#                           check-stuck-workers.sh's detect_state() still
#                           uses for its ACTIVE state) after runtime-log
#                           analysis (#252) showed it failing both
#                           directions at once: newer verbs (e.g. "Cogitated
#                           for") aren't in any fixed list, so a live turn
#                           could read as idle, while a *finished* turn's
#                           past-tense summary line ("Simmered for 12s") can
#                           stay visible on screen and falsely read as busy.
#                           issue #266: Claude Code 2.1.x REMOVED the "(esc to
#                           interrupt)" hint entirely, so that alternation
#                           silently stopped matching anything — a live
#                           worker read as idle, and /compact got injected
#                           mid-turn and then queued/repeated. Two more
#                           alternations were added to restore coverage on
#                           2.1.x: the spinner's "· ↓ <n> tokens" download
#                           counter (present only while a turn/compaction is
#                           actually running — the finished-turn summary line
#                           "✻ Churned for 13s" has no token counter, so this
#                           doesn't false-positive on completed turns left on
#                           screen) and the "Press up to edit queued messages"
#                           marker shown while input is queued behind a live
#                           turn. issue #274: none of the above anchors
#                           cover an in-flight COMPACTION specifically — 2.1.x
#                           renders that as "Compacting conversation…
#                           (<elapsed>)" plus a progress bar, sharing no text
#                           with the turn-streaming anchors above. Without a
#                           dedicated anchor, coordinator_pane_busy/
#                           worker_pane_busy read idle for a compaction's
#                           entire duration, so maybe_auto_compact/
#                           maybe_worker_compact's start-wait loop never sees
#                           busy and logs a false phase=start timeout even
#                           though the compaction is genuinely running (see
#                           #274's incident: a real 1m49s compaction, still
#                           logged as a 16s start timeout) — which in turn
#                           makes compact_retract_queued's Escape/Backspace
#                           fire into a session that is actively compacting.
#                           A "Compacting conversation" alternation was added
#                           to close that gap. The "(esc to interrupt)" and
#                           Ctrl-C alternations are kept for ≤2.0.x
#                           compatibility. This is still TUI chrome, not a
#                           documented API — it needs no maintenance for
#                           verb-wording changes, but MUST be re-verified
#                           against real panes after
#                           every Claude Code CLI upgrade, since #266 shows
#                           the chrome itself (not just the verbs) can change
#                           out from under it. Keep in sync with
#                           WORKER_COMPACT_BUSY_PATTERN if you touch either
#                           (check-stuck-workers.sh's separate pattern is out
#                           of scope for #252/#266 and still uses the verb
#                           list).
#   AUTO_COMPACT_START_TIMEOUT_SECS=15
#                           Max wait for the busy indicator to APPEAR after
#                           sending /compact (confirms the CLI actually
#                           picked it up). Giving up here just skips ahead
#                           to the normal wake — never blocks it.
#   AUTO_COMPACT_FINISH_TIMEOUT_SECS=300
#                           Max wait for the busy indicator to clear
#                           (compaction is a real, possibly minutes-long
#                           turn). Giving up here also just proceeds with
#                           the normal wake.
#   AUTO_COMPACT_VERIFY_TIMEOUT_SECS=30
#                           Max wait, after the busy indicator clears, for
#                           the probe file's mtime to actually advance past
#                           its pre-compaction value — confirms the
#                           statusline genuinely re-rendered with fresh
#                           data before trusting it for the ineffective-
#                           compaction check above. If it never refreshes
#                           in time, that's inconclusive (logged as
#                           coord.compact.verify_skip), not a failure —
#                           the wake still proceeds either way.
#   AUTO_COMPACT_POLL_SECS=2
#                           capture-pane / probe-mtime polling interval for
#                           all of the waits above.
#
#   WORKER_AUTO_COMPACT=1   (issue #226) Same idea as AUTO_COMPACT, generalized
#                           to every `iss-*` worker window in the session.
#                           Motivation: a worker running a model with a
#                           native 1M context window (e.g. Sonnet 5) can
#                           cruise past 400k+ tokens without Claude Code's
#                           built-in auto-compact ever firing — that trigger
#                           keys off *window fill*, not absolute token count,
#                           so a 1M-window model stays deep in the quality
#                           "dumb zone" (roughly 150k+) far longer than a
#                           200k-window model would. Workers idle at their
#                           REPL prompt between turns the same way the
#                           coordinator does (interactive mode — see
#                           worker-listener.sh's header comment), so the same
#                           between-turn injection pattern applies.
#                           Context source differs from the coordinator's: a
#                           worker's statusline probe file is written INSIDE
#                           its docker container, to a path the host can't
#                           see (no /tmp or $XDG_RUNTIME_DIR bind-mount — see
#                           sandbox.sh's MOUNTS array). Instead this parses
#                           the rendered statusline text straight out of
#                           `tmux capture-pane` output (the same
#                           statusline-with-context.sh output the coordinator
#                           uses, "ctx: <used>/<total> (<pct>%)" — installed
#                           per-user in ~/.claude/settings.json, which
#                           sandbox.sh bind-mounts into every worker
#                           container too). No probe file, no staleness
#                           check needed — whatever's currently on screen IS
#                           current. See worker_pane_ctx_used().
#                           A background pass (worker_compact_pass(), run
#                           from its OWN dedicated loop — run_worker_compact_
#                           loop, on its own WORKER_COMPACT_SCAN_SECS
#                           interval, deliberately NOT sharing the existing
#                           WATCH_PR_POLL_SECS/status-file timer loop — see
#                           run_worker_compact_loop's header comment for why)
#                           enumerates every `iss-*` window each cycle and,
#                           for any that's idle (cli foreground, not
#                           mid-turn) and over threshold, injects /compact
#                           the same way maybe_auto_compact does for the
#                           coordinator, then sends a short "continue" nudge
#                           once compaction finishes. Fails open exactly
#                           like AUTO_COMPACT: a busy pane, an unparseable
#                           statusline, or any timeout just skips that
#                           window this cycle. A single compaction can block
#                           for minutes (see WORKER_COMPACT_FINISH_TIMEOUT_
#                           SECS below) — this never blocks the coordinator-
#                           watch.sh outcome/status/PR-poll machinery
#                           because it runs in its own process, but it DOES
#                           mean other over-threshold windows in the same
#                           sweep queue up behind it (serial, not parallel).
#                           Known limitation: a single marathon turn offers
#                           no idle window until it ends — this only catches
#                           workers idling BETWEEN turns, not mid-turn (that
#                           would be a much riskier Esc-to-interrupt "Tier B"
#                           this issue deliberately does not build — see
#                           worker_compact_pass()'s header comment).
#                           Set to 0 to disable.
#                           (issue #252) Before injecting, maybe_worker_compact
#                           now also skips (worker.compact.skip
#                           reason=task_done) any window whose CURRENT task
#                           has already finished — see worker_task_done().
#                           Runtime-log analysis found 13/88 real injections
#                           landing within 3 minutes of the same worker's
#                           finish event: the pre-#252 wrap-up-threshold
#                           guard (WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS
#                           above) loses this race because the status file's
#                           "pr" field is written LAST in worker-listener.sh's
#                           wind-down, well after the pane already shows the
#                           final summary. worker_task_done checks three
#                           signals, earliest-available first: (a) an outcome
#                           file already in the worktree's
#                           `.swarm/tasks/done/` (the on_outcome/
#                           WATCHER_AUTOCLOSE reap path will pick this window
#                           up shortly, so compacting it first is pure waste);
#                           (b) the status file's `state` at "ready-for-review"
#                           or "done-no-pr" (NOT "blocked" — a blocked worker
#                           is idle awaiting a decision but may still resume,
#                           so it's still a normal compact candidate); (c) the
#                           pane itself showing worker-listener.sh's
#                           print_completion_block output (the "TASK
#                           COMPLETE"/"TASK FAILED" banner) — the only signal
#                           available during the roughly one-minute window
#                           before (a) or (b) land. A compacted-then-reaped
#                           worker gains nothing from compaction: it just
#                           burns a ~150k-token summarization pass and risks
#                           the post-compact nudge waking an already-finished
#                           worker for a pointless turn. Signals (a) and (b)
#                           are themselves guarded on `.swarm/tasks/
#                           processing/` being empty — old done/status files
#                           never get cleaned up, so a worktree reused via
#                           requeue.sh would otherwise read as permanently
#                           task_done from its first-ever completed task
#                           onward, silently disabling this feature for
#                           every later follow-up. See worker_task_done's
#                           own header comment for the full reasoning.
#                           NOTE: because worker_has_open_pr's "pr" field is
#                           only ever non-null together with state=
#                           "ready-for-review" (see the schema in
#                           worker.md), this done-guard fires for
#                           essentially the SAME condition
#                           WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS below was
#                           written to raise the bar for, and fires first
#                           (skip, not "raise the threshold to 300k") — so
#                           in practice a worker with an open PR is no
#                           longer compacted via the wrap-up path at all —
#                           worker_task_done's status check and
#                           worker_has_open_pr key off the same "pr" field,
#                           so WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS is now
#                           effectively unreachable code in normal
#                           operation. That's an intentional consequence of
#                           the corpus evidence motivating #252 (zero of the
#                           20 completed compactions in the analyzed logs
#                           were confirmed effective — raising the
#                           threshold was never actually buying anything),
#                           not an oversight, and left in place rather than
#                           deleted since it's still a well-defined,
#                           independently-tested fallback if a future change
#                           narrows worker_task_done's status check (e.g.
#                           back to done-no-pr only).
#   WORKER_COMPACT_PCT=75
#   WORKER_COMPACT_THRESHOLD_CAP_TOKENS=250000
#                           (issue #259, follow-up to #252) The fixed
#                           WORKER_COMPACT_THRESHOLD_TOKENS below ignores the
#                           worker model's own context window — on a 1M-
#                           context worker (Sonnet 5's statusline reads
#                           "ctx: 259k/1M (26%)") the 150k default triggered
#                           a compact at just 15% capacity: pure waste, since
#                           compaction is lossy and costs a summarization
#                           pass plus re-reading turns. worker_pane_ctx_window()
#                           parses the SAME statusline text worker_pane_ctx_
#                           used() already reads ("ctx: <used>/<window>
#                           (<pct>%)") for its denominator, and
#                           worker_compact_effective_threshold() computes the
#                           actual trigger as min(WORKER_COMPACT_PCT% of that
#                           window, WORKER_COMPACT_THRESHOLD_CAP_TOKENS) —
#                           falling back to the flat WORKER_COMPACT_THRESHOLD_
#                           TOKENS below when the denominator can't be parsed
#                           (statusline not installed/rendered yet, or the "?"
#                           JSON-schema-mismatch fallback). Defaults yield
#                           150000 on a 200k-window worker (today's behavior,
#                           unchanged) and 250000 on a 1M-window worker. The
#                           250k cap (not a bare 75% = 750k) is deliberate:
#                           long-context quality research reviewed 2026-08-10
#                           (Chroma "context rot", NoLiMa, Fiction.LiveBench,
#                           LOCA-bench, MRCR-v2 on 2026 frontier models) shows
#                           effective capacity for the best models is roughly
#                           50-65% of nominal, with measurable degradation
#                           cliffs by ~512k and agent-task degradation
#                           starting earlier — 250k keeps workers in the
#                           high-quality zone while roughly halving compaction
#                           frequency vs. 150k on 1M models. This is a quality
#                           decision, not a pricing one (Anthropic bills the
#                           full window at standard per-token rates on
#                           ≥4.6-era models — no >200k premium tier).
#   WORKER_COMPACT_THRESHOLD_TOKENS=150000
#                           Used-token threshold that triggers the above for
#                           a worker with no PR open yet (still mid-task —
#                           plenty of work likely remains, so compact now
#                           rather than let it degrade further). Also the
#                           fallback used verbatim when the window denominator
#                           can't be parsed — see WORKER_COMPACT_PCT above.
#   WORKER_COMPACT_REQUIRE_WINDOW=1
#                           (issue #296) Worker-side twin of
#                           AUTO_COMPACT_REQUIRE_WINDOW above — see that
#                           knob's header comment for the full rationale,
#                           including why this is a narrower "refuse only
#                           when the window can't be read at all" check
#                           rather than a fixed percentage floor (a flat
#                           floor would fight WORKER_COMPACT_PCT/
#                           _CAP_TOKENS's own scaling for large windows the
#                           same way it would on the coordinator side).
#                           Refuses (worker.compact.skip
#                           reason=no_window_for_floor) whenever
#                           worker_pane_ctx_window() can't parse a window
#                           size from the rendered statusline — the same
#                           helper worker_compact_effective_threshold() uses,
#                           so this only ever fires when that threshold
#                           computation ALSO had to fall back to the flat
#                           WORKER_COMPACT_THRESHOLD_TOKENS default. In
#                           practice this is unreachable today:
#                           worker_pane_ctx_used() and worker_pane_ctx_window()
#                           parse numerator and denominator off the SAME
#                           rendered "ctx: N/N (N%)" line, so if one parses
#                           the other does too — kept for symmetry with the
#                           coordinator side (whose probe file genuinely CAN
#                           have one field present without the other) and as
#                           a backstop against a future statusline format
#                           change decoupling them. Set to 0 to restore the
#                           pre-#296 behavior of trusting the flat
#                           WORKER_COMPACT_THRESHOLD_TOKENS fallback verbatim.
#   WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS=300000
#                           Raised threshold used instead of the above once
#                           the worker's worktree has an open PR (per its
#                           `.swarm/tasks/status/<task_id>.json`, the same
#                           file worker-listener.sh's completion block reads
#                           — see worker.md's status-file convention). A
#                           worker that's already at PR-open, wrap-up phase
#                           may be about to land; compacting a worker that's
#                           only slightly over the lower threshold and about
#                           to finish just costs a needless pause. The gap
#                           between the two thresholds is deliberate
#                           hysteresis — it takes real, sustained context
#                           growth after PR-open to trigger a compact, so
#                           this can't flap back and forth as the PR-open
#                           signal itself doesn't change turn to turn. That
#                           gap (WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS minus
#                           WORKER_COMPACT_THRESHOLD_TOKENS, 150000 by
#                           default) is preserved verbatim on top of the
#                           scaled base threshold above — e.g. a 1M-window
#                           worker's effective wrap-up threshold is 250000 +
#                           150000 = 400000, not the fixed 300000 that would
#                           otherwise leave only 50000 of headroom above the
#                           scaled 250000 base.
#   WORKER_COMPACT_BUSY_PATTERN
#                           Same purpose and default as AUTO_COMPACT_BUSY_PATTERN,
#                           applied per iss-* window instead of the
#                           coordinator window — see that entry above.
#   WORKER_COMPACT_START_TIMEOUT_SECS=15
#   WORKER_COMPACT_FINISH_TIMEOUT_SECS=300
#   WORKER_COMPACT_VERIFY_TIMEOUT_SECS=30
#   WORKER_COMPACT_POLL_SECS=2
#                           Same purpose as their AUTO_COMPACT_* counterparts,
#                           applied per worker window.
#   WORKER_COMPACT_SCAN_SECS=30
#                           How often worker_compact_pass() sweeps every
#                           iss-* window, from its own dedicated background
#                           loop (run_worker_compact_loop). Deliberately
#                           coarser than the 2s status-file poll — each
#                           sweep is one capture-pane per live worker, and
#                           injecting /compact is a rare event gated by the
#                           threshold, not something that benefits from 2s
#                           responsiveness the way status_poll_pass's
#                           done-detection does.
#   WORKER_COMPACT_NUDGE_PROMPT=Continue your task from where you left off.
#                           Text submitted (as a real turn, same paste-buffer
#                           +Enter mechanism as /compact itself) right after
#                           a worker's compaction finishes — /compact alone
#                           leaves the agent sitting idle with a summarized
#                           context; without a nudge it would just wait at
#                           the prompt indefinitely instead of resuming work.
#   WORKER_COMPACT_BACKOFF_SECS=600  (issue #252) Runtime-log analysis found
#                           one worker taking ~10 injections over ~30 minutes
#                           while its context climbed 161k -> 275k — every
#                           single attempt logged worker.compact.timeout or
#                           worker.compact.ineffective, meaning the injected
#                           text was never actually being recognized as a
#                           slash command by that pane. Each swallowed
#                           injection can cost a full worker turn at 160k+
#                           context, far more expensive than the problem
#                           compaction was meant to solve. After a
#                           maybe_worker_compact attempt for a window ends in
#                           `timeout` (either phase) or `ineffective` — see
#                           worker_compact_record_failure() — that window is
#                           skipped (worker.compact.skip reason=backoff,
#                           logged every sweep it would otherwise have
#                           fired, same as coord.compact.skip reason=cooldown
#                           above) until this many seconds have passed since
#                           the failure. A verify_skip verdict (inconclusive
#                           — the pane's ctx reading just never refreshed in
#                           time) does NOT count as a failure and starts no
#                           backoff; only a definite timeout or a confirmed-
#                           unchanged ctx reading does. A later attempt that
#                           actually succeeds (worker_compact_record_success)
#                           clears the backoff and the consecutive-failure
#                           count below immediately.
#   WORKER_COMPACT_MAX_FAILURES=3  (issue #252) After this many CONSECUTIVE
#                           timeout/ineffective verdicts for the same window
#                           (the backoff above resets between attempts but
#                           the failure count doesn't, until a success does),
#                           maybe_worker_compact gives up on that window
#                           entirely: logs one worker.compact.giving_up
#                           warning and, from then on, returns silently
#                           without even attempting the backoff-cooldown
#                           check — no repeated warnings every sweep. Both
#                           the backoff timestamp and the failure count are
#                           in-memory associative arrays (WORKER_COMPACT_
#                           LAST_FAIL / WORKER_COMPACT_FAIL_COUNT /
#                           WORKER_COMPACT_GAVE_UP), not files — scoped to
#                           run_worker_compact_loop's own dedicated
#                           background process, same as LAST_AUTO_COMPACT_
#                           POLL_TRIGGER and ORPHAN_PR_LOGGED elsewhere in
#                           this file — so a watcher restart clears them and
#                           gives every window a fresh start.
#
#   WORKER_AUTO_DELIVER=1  (issue #313) Fixes the "parked interactive worker
#                           never gets its requeue.sh follow-up" gap.
#                           worker-listener.sh's interactive mode dispatches
#                           the agent as a FOREGROUND process
#                           (dispatch_agent) and blocks on it until the
#                           agent exits (/quit) — only then does the
#                           listener's own bash loop return to
#                           claim_next_task and notice anything new in
#                           inbox/. A worker that finishes its task and
#                           parks at rest INSIDE that still-running agent
#                           session (never running /quit) is invisible to
#                           its own listener: a coordinator follow-up
#                           dropped via requeue.sh just sits in inbox/
#                           until a human attaches and quits the session by
#                           hand (see the fand-etl incident this issue was
#                           filed from — two briefs sat unclaimed for 2.5+
#                           hours). Distinct from, and complementary to,
#                           task-done.sh (issue #451, above): that script
#                           records the done/*.json outcome for a parked
#                           worker's CURRENT (already finished) task, for
#                           coordinator-wake/monitoring purposes — it does
#                           nothing about a NEW brief waiting behind that
#                           still-live session, which is this feature's
#                           entire job. This reuses the SAME
#                           background sweep as
#                           WORKER_AUTO_COMPACT (worker_compact_pass(), see
#                           above) rather than a dedicated loop — same
#                           per-window capture-pane cost, same cadence
#                           (WORKER_COMPACT_SCAN_SECS) is plenty since this
#                           is a correctness backstop, not something that
#                           benefits from sub-second responsiveness (the
#                           inbox write itself is instant; only the STUCK
#                           case this exists for is slow). For any `iss-*`
#                           window that is (a) a live agent session
#                           (worker_pane_state == cli, not the listener's
#                           own idle bash shell — that case already self-
#                           heals via run_idle_shell, issue #43), (b)
#                           genuinely idle (NOT worker_pane_busy — never
#                           interrupt a live turn), (c) has a real brief
#                           waiting in its inbox/ (worker_pending_brief),
#                           (d) has POSITIVELY CONFIRMED its current task
#                           already reached a terminal status —
#                           "ready-for-review" or "done-no-pr", never
#                           "blocked" or no status at all — via
#                           worker_current_task_terminal() (self-review
#                           finding: a `blocked` worker awaiting a decision
#                           is idle/cli/composer-empty too, and ending ITS
#                           session would make worker-listener.sh record a
#                           false "ok" outcome for a task that never
#                           actually finished — see that function's header
#                           comment for the full incident), (e) has a
#                           rendered statusline confirming a real
#                           interactive TUI is actually on screen
#                           (worker_pane_ctx_used — self-review finding: a
#                           WORKER_HEADLESS=1 `claude -p` run renders no busy
#                           chrome at all, so it can otherwise sit in state
#                           "cli" with worker_pane_busy() never true for its
#                           whole run; this is the same structural guard
#                           maybe_worker_compact already gets from its own
#                           ctx-parsing requirement), and (f) has nothing
#                           unsubmitted sitting in its composer
#                           (compact_composer_clear — see the observed
#                           composer-suggestion case in issue #313's
#                           constraints), maybe_worker_deliver_brief()
#                           pastes "/quit" and Enter, the same injection
#                           mechanism as maybe_worker_compact's /compact.
#                           This does NOT paste the brief's own text —
#                           requeue.sh already wrote it to inbox/ atomically;
#                           ending the session is the only missing step, and
#                           once the agent exits, worker-listener.sh's
#                           existing claim_next_task/dispatch_agent/
#                           write_outcome path runs exactly as it does for
#                           any other follow-up, so done/*.json outcomes and
#                           status/*.json files keep working unchanged for
#                           this class of task too.
#                           Deliberately claude-only in effect, though not
#                           gated on agent identity (the pane alone doesn't
#                           reliably reveal which CLI is running — see
#                           worker_pane_state()): "/quit" is claude's own
#                           documented exit command (worker-listener.sh's
#                           header comment: "/quit (claude) or Ctrl-D
#                           (gemini)"). Against a gemini/codex pane this
#                           fails safe — the text is typed but not
#                           recognized as an exit command, the session stays
#                           "cli", the WORKER_DELIVER_END_TIMEOUT_SECS wait
#                           below times out, and the per-window backoff
#                           kicks in exactly like a failed /compact
#                           injection. Never sends anything more aggressive
#                           than a slash-command paste + Enter.
#                           Known limitation: a worker parked `blocked`
#                           (asked a decision-needed question, awaiting the
#                           coordinator's answer) is deliberately NOT
#                           released by this feature (see gate (d) above) —
#                           only a task that already reached a terminal
#                           status. Answering a blocked worker still needs
#                           the manual path (attach and type the answer
#                           directly, continuing that same conversation) or
#                           a future feature that delivers an answer as a
#                           continuing chat turn instead of ending the
#                           session outright.
#                           Set to 0 to disable; requeue.sh's own hint text
#                           documents the manual fallback (attach and
#                           /quit).
#   WORKER_DELIVER_POLL_SECS=2
#                           capture-pane polling interval while waiting for
#                           the injected /quit to actually end the session.
#   WORKER_DELIVER_END_TIMEOUT_SECS=15
#                           Max wait for worker_pending_brief to go false
#                           (claim_next_task's atomic mv out of inbox/) after
#                           injecting /quit. Deliberately NOT keyed on
#                           worker_pane_state flipping "cli" -> "shell"
#                           (issue #344): worker-listener.sh can claim the
#                           brief and dispatch_agent() re-launch claude
#                           within the SAME poll window the old session
#                           ended in, so the pane goes cli -> shell -> cli
#                           again entirely between two WORKER_DELIVER_POLL_
#                           SECS polls and a pane-state-only check would
#                           misread that normal success as a timeout —
#                           worst case then running compact_retract_queued's
#                           Escape/BSpace against the just-relaunched
#                           session's live first turn. Giving up here just
#                           leaves the brief queued for the next sweep (or a
#                           human) — never blocks anything.
#   WORKER_DELIVER_BACKOFF_SECS=600
#   WORKER_DELIVER_MAX_FAILURES=3
#                           Same shape as WORKER_COMPACT_BACKOFF_SECS/
#                           WORKER_COMPACT_MAX_FAILURES above, own in-memory
#                           associative arrays (WORKER_DELIVER_LAST_FAIL/
#                           FAIL_COUNT/GAVE_UP) so a run of failed injections
#                           against one window (e.g. a non-claude agent, or
#                           a composer that never clears) doesn't retry every
#                           sweep forever. issue #600: a timed-out /quit that
#                           caused one of these failures can still take
#                           effect LATE, after the timeout was already
#                           counted — worker_deliver_detect_claim's late=1
#                           observation of that same brief resets this
#                           bookkeeping (worker_deliver_record_success), so
#                           a giving_up this trio reaches is undone the
#                           moment the delivery it was waiting on is actually
#                           confirmed, not just on a watcher restart.
#   WORKER_DELIVER_SHELL_STALL_THRESHOLD=20
#                           (issue #559) A window parked "shell" (worker-
#                           listener.sh's own idle bash loop, issue #43) is
#                           assumed to self-heal onto a pending brief on its
#                           own — but only once something redraws that bash
#                           prompt. A session parked there fully unattended
#                           never gets a redraw, so the brief can sit
#                           invisibly forever. This many consecutive sweeps
#                           with the SAME brief still pending in that state
#                           escalates once (worker.deliver.shell_stall +
#                           coord_inbox_write) rather than ever injecting a
#                           keystroke to force the redraw — there is no
#                           reliable way to confirm an arbitrary shell's
#                           input line is actually empty first.
#   COMPACT_QUEUED_MARKER_PATTERN
#   COMPACT_RETRACT_BACKSPACES=12
#                           (issue #265) Shared by BOTH the coordinator and
#                           per-window retraction paths (see
#                           compact_retract_queued's header comment): when a
#                           phase=start timeout fires, the injected
#                           "/compact" + Enter may simply be sitting queued
#                           behind an already-in-flight turn that AUTO_
#                           COMPACT_BUSY_PATTERN/WORKER_COMPACT_BUSY_PATTERN
#                           failed to recognize as busy (a detection blind
#                           spot — issue #266 was one such regression; issue
#                           #290 was another — see COMPACT_SUBMIT_SETTLE_SECS
#                           below — and this is the safety net for ANY future
#                           one). Left alone, that queued /compact fires
#                           whenever the real in-flight turn eventually ends,
#                           often minutes later against a since-stale
#                           rationale. compact_retract_queued sends one
#                           Escape (clears a QUEUED follow-up without
#                           touching an in-flight turn — no Ctrl-C, ever)
#                           then this many Backspace keystrokes to clear any
#                           stray composer text Escape didn't reach.
#                           issue #290: raised from 3 to 12 — empirically,
#                           Escape does NOT clear the composer (settling the
#                           uncertainty #265/#272's original header comment
#                           flagged); the composer holds "/compact " (9
#                           chars, including the autocomplete menu's
#                           trailing space) at the moment a phase=start
#                           timeout fires, and 3 backspaces reliably left a
#                           "/compa" ghost sitting there — the symptom that
#                           motivated this fix. 12 covers the full 9 with
#                           margin. compact_retract_queued then re-captures
#                           the pane and requires BOTH: COMPACT_QUEUED_
#                           MARKER_PATTERN (same literal embedded in AUTO_
#                           COMPACT_BUSY_PATTERN/WORKER_COMPACT_BUSY_PATTERN
#                           above — kept as its own var since the full busy
#                           pattern also matches spinner/exit-confirm text
#                           irrelevant to "is there still something queued")
#                           gone, AND the composer's own last rendered line
#                           genuinely empty (issue #290 — the marker-only
#                           check could never have caught a partial-clear
#                           ghost, since nothing about a leftover "/compa"
#                           matches the queued-marker text) — NEVER assumes
#                           the keystrokes worked either way. Also refuses to
#                           send Escape/Backspace at all — logging a no-op
#                           instead — when the pane's busy pattern still
#                           matches at retraction time (issue #290's
#                           reconciliation with #274: a phase=start timeout
#                           can be FALSE, e.g. a compaction that's genuinely
#                           running but whose busy anchor a future regression
#                           misses again, and Escape must never fire into a
#                           live compaction). Logs coord.compact.retracted/
#                           retract_failed/retract_skip or worker.compact.
#                           retracted/retract_failed/retract_skip accordingly.
#   COMPACT_SUBMIT_SETTLE_SECS=1
#                           (issue #290) Root cause of the injection never
#                           submitting: pasting text that starts with "/"
#                           opens the CLI's slash-command autocomplete menu,
#                           and an Enter sent immediately afterward (no delay
#                           at all, previously) is consumed by the menu —
#                           accepting the completion, which leaves
#                           "/compact " with a trailing space sitting in the
#                           composer — instead of submitting. maybe_auto_
#                           compact/maybe_worker_compact now sleep this many
#                           seconds after paste-buffer before sending Enter
#                           (lets the menu resolve/auto-close on the exact,
#                           unambiguous "/compact" match), sleep it again,
#                           then re-capture and confirm the Enter actually
#                           submitted — pane already busy, or the composer's
#                           last line no longer holds the pasted text —
#                           retrying the Enter once if not, before falling
#                           through to the normal start-wait loop. Shared
#                           between the coordinator and worker injection
#                           paths; not used by retraction.
#   COMPACT_REPLAY_PATTERN
#                           (issue #292) Transcript-verified 2026-08-16
#                           (corpusminder coordinator, 02:50:04Z): when the
#                           prompt that triggered a compaction was itself
#                           "/compact", the CLI's post-compact continuation
#                           replays that same prompt — {"type":"last-prompt",
#                           "lastPrompt":"/compact"} — producing an immediate,
#                           harmless second execution that renders "Not
#                           enough messages to compact." The watcher's own
#                           finish-wait was still asleep when this fired (no
#                           wake, no human input — the flock was held the
#                           whole time), so this is a genuine CLI quirk, not
#                           anything maybe_auto_compact/maybe_worker_compact
#                           themselves inject. Both functions' post-.done
#                           verify loop now checks for this text; if seen,
#                           the ineffective-compaction check is skipped
#                           entirely (coord.compact.replayed/worker.compact.
#                           replayed logged instead) rather than risking a
#                           misread if the replay's rejection text is still
#                           on screen when used_after is sampled.
#
#                           A second, DISTINCT #292 failure mode — no shared
#                           pattern var, just a compact_composer_clear check
#                           reused at the phase=start timeout site — is the
#                           "delivered as literal text" case: transcript-
#                           verified the same night (01:25:10Z) that an
#                           injected "/compact" can reach the model as a
#                           plain chat message (no command-name execution
#                           pair in the transcript) rather than executing as
#                           a slash command — composer empties, nothing ever
#                           compacts. Because it was queued behind another
#                           turn, the busy indicator this file's start-wait
#                           loop polls for never appeared before
#                           AUTO_COMPACT_START_TIMEOUT_SECS/WORKER_COMPACT_
#                           START_TIMEOUT_SECS elapsed, yet the composer is
#                           ALREADY empty by then (the plain-text message was
#                           accepted and answered, not left sitting
#                           un-submitted) — unlike a genuine non-submit (see
#                           COMPACT_RETRACT_BACKSPACES above), which always
#                           leaves ghost/un-cleared composer text behind at
#                           this same checkpoint. maybe_auto_compact/
#                           maybe_worker_compact now check compact_composer_
#                           clear BEFORE calling compact_retract_queued at a
#                           phase=start timeout: composer already clear ->
#                           log coord.compact.delivered_as_text/worker.
#                           compact.delivered_as_text (no Escape/Backspace —
#                           there is nothing queued left to retract) instead
#                           of the misleading "retracted" verdict the old
#                           code would have logged (retraction "succeeding"
#                           for a reason that has nothing to do with
#                           retraction). Still counts as a failure for the
#                           worker-side backoff (worker_compact_record_
#                           failure) — no compaction ran either way.
#
#   COMPACT_COMPOSER_CHROME_PATTERN
#                           (issue #436) compact_last_pane_line's own
#                           exclusion list (ctx:/shift+tab hint/box-drawing
#                           rule, added for issue #440) didn't cover every
#                           shape of non-input chrome that can render as a
#                           pane's LAST line while the composer itself is
#                           genuinely empty — corpusminder-spring, 2026-09-18/
#                           19: a parked worker's composer read "dirty" on
#                           worker.deliver.skip reason=composer_not_clear
#                           1,812 consecutive times (~14h) with a read-only
#                           capture-worker.sh dump showing an empty `❯`
#                           composer, but a "※ recap:" line, "Baked for 31m"
#                           spinner residue, and a "new task? /clear to save
#                           257.5k tokens" hint also on screen — any one of
#                           which lands as the trimmed last line whenever the
#                           coordinator's own statusline-wrap or a narrower
#                           terminal width splits it off the "ctx: N/M (P%)"
#                           line the existing exclusion already drops whole.
#                           This is the SAME chrome catalog docs/tmux-as-
#                           channel.md §1d and capture-worker.sh's tag_chrome
#                           already tag as non-conversation (recap chrome,
#                           the spinner past/present-tense verb list, and the
#                           "/clear to save Nk tokens" hint) — added here as
#                           its OWN pattern (not folded into AUTO_COMPACT_
#                           BUSY_PATTERN/WORKER_COMPACT_BUSY_PATTERN above)
#                           because those anchor "a turn is actively
#                           running", a different question from "this line
#                           isn't something a human typed", and conflating
#                           the two would make a genuinely busy pane
#                           misread as an idle empty composer. Lines matching
#                           this are dropped by compact_last_pane_line the
#                           same way the ctx:/shift+tab/box-drawing
#                           exclusions already are — never kept-but-
#                           recognized at a call site, so every consumer
#                           (compact_composer_clear, compact_confirm_
#                           submitted, compact_replay_detected, compact_
#                           retract_queued) benefits identically. The verb
#                           list is anchored behind the spinner glyph
#                           (independent-review finding, same PR): see the
#                           variable's own assignment comment below for why
#                           an unanchored substring match would have let a
#                           human draft mentioning one of those phrases
#                           misread as chrome.
#   WORKER_DELIVER_COMPOSER_STALL_THRESHOLD
#                           (issue #436) The composer-clear fix above closes
#                           the false-positive that caused the observed
#                           1,812-skip stall, but a GENUINE stall (a real
#                           human draft sitting in the composer, or a future
#                           unrecognized chrome shape) must not go silent
#                           forever the same way — worker.deliver.skip
#                           reason=composer_not_clear never calls worker_
#                           deliver_record_failure (no /quit was ever
#                           attempted), so it's invisible to the WORKER_
#                           DELIVER_BACKOFF_SECS/MAX_FAILURES machinery that
#                           already escalates every OTHER stuck-delivery
#                           shape. Once the SAME pending brief has racked up
#                           this many reason=composer_not_clear skips —
#                           counted since the brief started stalling, NOT
#                           reset by an intervening sweep that skips for a
#                           DIFFERENT reason (pane_busy, backoff,
#                           task_not_terminal): only a different BRIEF
#                           resets the count, so a genuinely stuck composer
#                           interleaved with the occasional busy/backoff
#                           sweep still escalates on schedule instead of
#                           the threshold silently never being reached —
#                           worker_deliver_record_composer_stall logs one
#                           loud, distinct worker.deliver.composer_stalled
#                           event (never
#                           repeated for the same streak) and durably writes
#                           it to the coordinator inbox (coord_inbox_write,
#                           issue #430) so it surfaces on the coordinator's
#                           NEXT wake — triage per prompts/coordinator.md
#                           "Inbox" — rather than requiring a human to
#                           notice the silent skip lines on their own. Scoped
#                           per (issue, brief) pair, not just per issue: a
#                           NEW brief landing means whatever was stalling
#                           before is moot, so the streak resets rather than
#                           inheriting an unrelated prior count.
#   STALL_WAKE_SECS=0       (issue #366 Part A) Every wake path above is
#                           triggered by something a WORKER did — a swarm
#                           with zero live workers and an idle coordinator
#                           (right after startup, or once everything queued
#                           has finished and nothing new was dispatched)
#                           never reaches any of them and stays silent
#                           forever. Set this to a nonzero number of seconds
#                           (suggested: 3600) to start an independent tick,
#                           own background process (run_stall_wake_loop, same
#                           reasoning as AUTO_COMPACT_TICK_SECS's dedicated
#                           process — see its header comment) that fires a
#                           coordinator wake once no real wake of ANY kind
#                           (outcome, outbox message, or a previous stall
#                           wake) has landed for this long. 0 (the default)
#                           starts no process at all — a swarm that never
#                           sets this sees no behavior change. Goes through
#                           the exact same coord-inbox write + busy/human/
#                           debounce hold gate + llm-start.sh injection every
#                           other wake path uses (stall_wake_pass), so it is
#                           automatically safe against a present operator or
#                           an unsubmitted composer draft (issue #366 Part B,
#                           shipped as #431/#440/#460) with no extra code
#                           here. Deliberately does NOT also require "the
#                           swarm plausibly has outstanding work" — the one
#                           scenario this exists to fix (zero live workers)
#                           has no local signal to check that against without
#                           the watcher computing something AVAILABLE-shaped,
#                           which is explicitly out of scope; the coordinator
#                           judges that for itself once woken, same as the
#                           issue's own "or unconditionally" fallback asks
#                           for. See stall_wake_pass's header comment for the
#                           full design writeup.
#   STALL_WAKE_PROMPT=<text>
#                           Override the instructions written to coord-inbox/
#                           on a stall wake (default: a quiet-period check-in
#                           asking for a wake digest and next steps, or an
#                           explicit "nothing to do"). The pane doorbell
#                           itself is unchanged — the same short, generic
#                           coord_inbox_nudge_text every wake path pastes.
#   SWARM_PARKED_FILE=<project>/.swarm/parked (fixed path, not overridable)
#                           Touch this file to suppress stall wakes without
#                           losing the configured STALL_WAKE_SECS value —
#                           the operator's park switch for a deliberately
#                           idled swarm. Checked by stall_wake_pass and
#                           idle_capacity_wake_pass; every other wake path
#                           (a worker actually finishing something) is
#                           unaffected.
#   WATCH_DISPATCH_PAUSE_WAKE=1
#                           When nightly-full-tests.sh's host-wide
#                           $HOST_STATE_DIR/dispatch-paused marker goes from
#                           present to absent (or expires), write one
#                           dispatch_pause_lifted coord-inbox note ("N slots
#                           free, dispatch ready / night-ok work") and ring
#                           through the usual hold gates. Without it, a
#                           dispatch refused at 02:05 waited for the next
#                           human turn. Skipped when no slot is free. 0=off.
#   WATCH_IDLE_CAPACITY_WAKE_SECS=2700
#                           At most one idle_capacity coord-inbox note per
#                           this many seconds while alive workers < MAX_WORKERS
#                           (and windows < MAX_TMUX_WINDOWS) and
#                           available-issues.sh returns issues with no own
#                           worktree here (the note counts night-ok ones).
#                           Never fires at ready=0: night-ok issues are
#                           already inside the available-issues.sh set.
#                           Never while the coordinator is mid-turn, the swarm
#                           is parked, dispatch is paused, an earlier note is
#                           unprocessed, or a "Pending your approval:" question
#                           has been open for less than this interval. 0=off.
#   WATCH_IDLE_CAPACITY_CHECK_SECS=600
#                           Minimum gap between available-issues.sh (gh)
#                           queries for the check above.
#   WATCH_IDLE_CAPACITY_REPEAT_SECS=21600
#                           While the set of dispatchable issue numbers is
#                           unchanged since the last idle_capacity note, send
#                           no further note for this long (#718). Any change
#                           to the set notes at the next pass that clears the
#                           WAKE_SECS/CHECK_SECS gates. Titles starting
#                           epic/tracking/tracker/fyi never count.
#                           (#1046 A) "Unchanged" means nothing NEW: a set that only
#                           shrank (issues closed or picked up) stays quiet; a newly
#                           listed issue, or a newly night-ok one, notes within one check.
#   WATCH_IDLE_CAPACITY_RETEST_SECS=3600
#                           (#1156) With zero live iss-* workers, the unchanged-set
#                           suppression above lapses this long after the last note, so
#                           an idle swarm with open issues is asked again instead of
#                           staying silent until the next outside event. 0=off.
#                           (#1306) The retest backs off while the set stays unchanged:
#                           1 h, 2 h, 4 h, then REPEAT_SECS (6 h) apart, step kept in
#                           .swarm/idle-capacity-step.last. It returns to 1 h on a new
#                           issue or night-ok label, a worker start, or a merge since the
#                           last note (worker.start / merge.done / oob_merge.detected in
#                           events.log; no gh call). A missing or damaged step file is step 0.
#   WATCH_APPROVAL_REMIND=1 (#1046 B) An open "Pending your approval:" question is
#                           re-pinged to the OPERATOR (not as a coordinator wake) at
#                           approval ages WAKE_SECS x1, x2, x4, x8 (45 min, 1.5 h, 3 h,
#                           6 h), then every 6 h: approval.reminder event,
#                           .swarm/approval-reminders.log, and WATCH_OPERATOR_REMIND_CMD
#                           "<message>" when set (a push/mail hook; run via sh, so it may
#                           carry arguments; failure logs watch.remind_cmd_failed). 0=off.
#   WATCH_BLOCKED_PR_SWEEP_SECS=600
#                           (#1046 C) When PR N of a `blocked:pr-N` issue label is merged,
#                           remove it (and `blocked` once no blocked:pr-* is left) and ring
#                           the coordinator once with a blocked_pr_cleared note. 0=off.
#   WATCH_CAPACITY_POLL_SECS=60
#                           Tick of run_capacity_wake_loop, the own process
#                           running both checks above.
#   AVAILABLE_ISSUES=<path> Override path to available-issues.sh.
#   HOST_STATE_DIR=${TMPDIR:-/tmp}/llm-swarm-host-<uid>
#                           Where the dispatch-paused marker lives; same
#                           default as provision-worker.sh.
#
# Watch backend (auto-detected):
#   - inotifywait (preferred): instant response. Install with:
#       sudo apt install inotify-tools
#     and bump inotify watches if you watch large repos:
#       sudo sysctl fs.inotify.max_user_watches=524288
#   - polling find (fallback): ~2s latency. No dependencies.

set -Eeuo pipefail

# --- Help / usage ---
case "${1:-}" in
    -h|--help)
        cat <<EOF
coordinator-watch.sh — Wake the coordinator on worker-finished events

USAGE
    coordinator-watch.sh [project-dir]

ARGUMENTS
    project-dir     Path to project root (default: \$PWD)

DESCRIPTION
    Long-running daemon. Watches every worker's .swarm/tasks/done/ dir
    under the workspace (parent of project-dir). When a new outcome JSON
    appears, wakes the coordinator via llm-start.sh so it can triage,
    re-dispatch, and top up workers. Also watches every worker's
    .swarm/tasks/outbox/ dir (WATCH_OUTBOX, issue #129): a message file
    dropped there by a worker wakes the coordinator with a message-triage
    prompt — the worker→coordinator mid-task channel.

CONFIG  (precedence: shell env > <project>/.swarm/.env > <sandbox>/.env.example)
    DEBOUNCE_SECS       30        coalesce window for repeat events
    POLL_SECS           2         poll-mode latency (when inotify absent)
    DRY_RUN             0         log triggers, don't invoke llm-start.sh
    ONCE                0         exit after first wake (smoke-test)
    LLM_START           (auto)    override path to llm-start.sh
    WAKE_PROMPT         (top-up)  what the coordinator does on wake
    WATCH_OUTBOX        1         wake on worker outbox messages (issue #129); 0=off
    OUTBOX_WAKE_PROMPT  (scan-all) what the coordinator does on an outbox wake
    POST_OUTCOMES       0         run sweep-swarm-outcomes.sh per outcome
    OUTCOME_HOOK        (none)    path to per-outcome poster
    SWEEP               (auto)    override sweep-swarm-outcomes.sh path
    WATCHER_AUTOCLOSE   1         reap eligible workers (window+worktree+branch) before wake; see WATCHER_AUTOCLOSE_MODE
    WATCHER_AUTOCLOSE_MODE merged which terminal PR states are reap-eligible: merged (MERGED only, default) | finalized (MERGED or CLOSED)
    WATCH_PR_POLL_SECS  60        periodic gh-poll backstop reap (0=off); see header comment
    WATCH_TIMER_TICK_SECS 2      seconds between timer-loop ticks (tests shorten it; issue #823)
    WATCH_ORPHAN_SWEEP_SECS 3600  periodic reap-orphan-worktrees.sh sweep for window-less worktrees (0=off); see header comment
    WATCH_CONFLICT_BRIEF 1       an open PR (draft or ready, sidelined worker included; coordinator-held drafts excluded) that turns CONFLICTING gets swarm-merge.sh's resolve-conflicts brief, once per head commit (0=off; issues #656, #1081)
    WATCH_SIDELINED_CI_NOTE 1    a ready PR with red CI whose worker is sidelined gets one ci_failing inbox note per head commit (0=off; issue #1081)
    WATCH_READY_SWEEP_SECS 300   periodic ready-sweep.sh: re-run pr-ready.sh on drafts refused only for CI pending/unreadable (0=off; issue #602)
    WATCH_STALE_WAIT_CHECK 1     ready-sweep also flags drafts whose **Next:** line waits on an already-merged #N; one coord-inbox note each (0=off; issue #635)
    WATCH_STALE_CHECKOUT_SECS 3600  warn (coord-inbox note) when the runner checkout this watcher executes from is behind origin/<default>; local ref only, no fetch (0=off; issue #641)
    WATCH_BG_VIOLATION_SWEEP_SECS 60  periodic sweep for backgrounded-shell UI markers on iss-* panes + the coordinator pane (0=off); see header comment
    WATCH_BG_VIOLATION_PATTERN    (auto)  grep -E pattern for the sweep above
    WATCH_TIMEOUT_RETRY_SWEEP_SECS 60  periodic sweep for a worker stuck retrying a command that always hits its timeout (0=off); see header comment (issue #467)
    WATCH_TIMEOUT_RETRY_PATTERN    (auto)  grep -E pattern for the sweep above
    WATCH_TIMEOUT_RETRY_MIN_COUNT  3      min hits within the capture window before it fires
    WATCH_ACTIVITY_POLL_SECS 300  periodic gh poll for PRs/issues resolved out-of-band, e.g. in the GitHub web UI (0=off); see header comment (issue #392)
    ACTIVITY_POLL_OVERLAP_SECS 30  cursor overlap tolerating gh search-index lag; dedup maps prevent re-announcing
    GITHUB_SOURCE gh  gh|cminder: read PR/issue/CI status from corpusminder github-refs instead of gh; falls back to gh on error/stale (issue #1210)
    GITHUB_CMINDER_MAX_STALE_SECS 300  mirror older than this falls back to gh for that pass
    WATCH_WORKTREE_SWEEP_SECS 60  periodic detection of a worktree removed outside every blessed reap path (0=off); see header comment (issue #439)
    WATCH_PENDING_BRIEF_SWEEP_SECS 300  periodic backstop posting SWARM_PENDING_BRIEF when a queued brief predates its PR (0=off); see header comment (issue #439)
    WATCH_PR_STATUS_SWEEP_SECS 60  periodic swarm/worker commit status on each worker PR; gated by SWARM_PR_STATUS=1 (0=off); see header comment (issue #536)
    WATCH_STRANDED_BRIEF_SWEEP_SECS 60  periodic detection of a queued/claimed brief with no live iss-N window to drain it (0=off); see header comment (issue #448)
    WATCH_SIBLING_SWEEP_SECS 300  warn (coord-inbox watcher_dead) about sibling projects whose watcher died while they had recent workers (0=off); see header comment (issue #756)
    WATCH_RUNNER_HEALTH_SECS 300  flag an offline self-hosted CI runner while jobs queue: one coord-inbox runner_offline note per outage (0=off; issue #899)
    CMINDER_WAKE_GATE   0         1 = ring the coordinator only when corpusminder decides WAKE for the new inbox items (RECORD/ASK_OPERATOR: no doorbell); fails open after CMINDER_WAKE_GATE_TIMEOUT_SECS (300) or on any error (issue #1087, docs/cminder-bridge.md)
    WATCH_CMINDER_EVENTS_SECS 30  pull forum answers into the coord-inbox (NEEDS_YOU_BACKEND=corpusminder; issue #1078) and mirror inbox items + outcomes to the forum (also needs CMINDER_EVENTS=1; issue #862); 0=off, docs/cminder-bridge.md
    COORD_WAKE_LOCK_TIMEOUT_SECS 60  max wait to flock COORD_WAKE_LOCK before a wake gives up (see that lock's header comment)
    COORD_MODE          resident  resident = typed doorbell (default); split = the watcher starts short work runs via scripts/coord-work-run.sh and types nothing (issue #765, ADR 0006)
    COORD_SPLIT_TICK_SECS 5       split mode: how often the batch window / pending inbox is rechecked
    COORD_WORK_RUN_TIMEOUT_SECS 1800  split mode: hard limit per work run (coord-work-run.sh)
    COORD_WORK_RUN_BUDGET_USD 5   split mode: claude --max-budget-usd per work run
    COORD_WORK_RUN_RETRY_SECS 300 split mode: back-off before retrying inbox items a failed/timed-out run never handled
    COORD_WORK_RUN_MAX_RETRIES 3  split mode: consecutive failed runs retried before giving up (a new inbox item still starts a run)
    COORD_WAKE_RETRY_SECS 15      retry interval for a wake llm-start.sh deferred (composer held an unsubmitted human draft, issue #422); 0=off
    COORD_WAKE_DEFER_WARN_SECS 300  loud WARN threshold for a wake still deferred this long (issue #422); retries never stop on their own
    COMPOSER_DIRTY_ALERT_SECS 900   a dirty composer holding wakes this long files a needs-you item + coord.wake.blocked event (issue #973); 0=off
    COMPOSER_DIRTY_BACKOFF_SECS 120 retry interval once that alert has fired (issue #973); 0=keep COORD_WAKE_RETRY_SECS
    COORD_WAKE_BUSY_RETRY_SECS 30  retry interval for a wake deferred because the coordinator pane was mid-turn (issue #430); 0=off (pastes immediately, pre-#430 behavior)
    COORD_WAKE_BUSY_CEILING_SECS 900  deliver a busy-deferred wake anyway after this long (issue #430, 15min); 0=no ceiling; never applies to a human_present hold
    COORD_HUMAN_IDLE_SECS 600     hold every doorbell while the operator has typed into the COORDINATOR session this recently (issue #459); 0=off
    WORKER_HUMAN_IDLE_SECS 300    same, for any of this project's own WORKER sessions (issue #459); 0=off
    COORD_HUMAN_PASTE_GRACE_SECS 15  how close to a coord.wake paste (COORDINATOR's own pane) a typed turn counts as that paste, not a human (issue #459)
    WORKER_HUMAN_PASTE_GRACE_SECS 45  same, for a paste into a WORKER's own pane (initial brief or redelivery) — wider: spans spawn latency, not a same-tick paste (issue #497)
    WAKE_DEFER_ON_SWARM_BUSY 0    also hold doorbells while any worker is mid-turn or has a queued unclaimed brief; OFF by default — see header comment for why worker busyness is the wrong lever (issue #459)
    COORD_INBOX_NUDGE_TEMPLATE (built-in) one-line doorbell text pasted once a wake is allowed to fire; %N = live coord-inbox/*.md count (issue #430)
    ACTIVITY_WAKE_PROMPT (built-in) what the coordinator writes to the inbox on an activity-poll finding (issue #430: inbox-only, no doorbell)
    WATCH_CHECK_ON_DONE 1         run acceptance check when a worker signals done; see header comment
    SESSION_NAME        (auto)    tmux session for chk-N windows (llm-<project-basename>)
    WORKSPACE           (auto)    parent dir for wt-issue-* worktrees
    MAX_WORKERS         5         (referenced by default WAKE_PROMPT)
    MAX_TMUX_WINDOWS    10        (referenced by default WAKE_PROMPT)
    WATCHER_QUIET       0         suppress human-readable pane echo (banner only); see PANE ECHO
    WATCHER_STALE_CHECK 1         periodically self-check for stale on-disk code and shut down if found (issue #296); see header comment
    WATCHER_STALE_CHECK_SECS 300  how often the self-check above runs
    AUTO_COMPACT        1         inject real /compact into a long-lived coordinator before waking it if over threshold; see header comment
    AUTO_COMPACT_PCT                  75      percent of the coordinator's own context window used as the effective threshold; see header comment
    AUTO_COMPACT_THRESHOLD_CAP_TOKENS 250000  cap on the above (250k on a 1M-window coordinator, not 750k)
    AUTO_COMPACT_THRESHOLD_TOKENS     150000  used-token trigger; also the fallback when the window can't be parsed
    AUTO_COMPACT_REQUIRE_WINDOW       1       (issue #296) refuse to inject via the flat-fallback threshold when the coordinator's window size can't be confirmed at all (0=off); see header comment
    AUTO_COMPACT_TICK_SECS            60      periodic poll-tick trigger interval (0=off); catches long interactive stretches with no worker completions; see header comment
    AUTO_COMPACT_COOLDOWN_SECS        900     poll-tick-only cooldown after an attempted compact, before it may re-trigger
    AUTO_COMPACT_PROBE                (auto)  statusline probe file path
    AUTO_COMPACT_PROBE_MAX_AGE_SECS   120     probe staleness cutoff
    AUTO_COMPACT_BUSY_PATTERN         (auto)  capture-pane busy-indicator regex
    AUTO_COMPACT_START_TIMEOUT_SECS   15      max wait for compaction to start
    AUTO_COMPACT_FINISH_TIMEOUT_SECS  300     max wait for compaction to finish
    AUTO_COMPACT_VERIFY_TIMEOUT_SECS  30      max wait for probe to refresh post-compact
    AUTO_COMPACT_POLL_SECS            2       capture-pane/probe poll interval
    WORKER_AUTO_COMPACT               1       same idea as AUTO_COMPACT, generalized to iss-* worker windows; see header comment
    WORKER_COMPACT_PCT                       75      percent of the worker's own context window used as the effective threshold; see header comment
    WORKER_COMPACT_THRESHOLD_CAP_TOKENS      250000  cap on the above (250k on a 1M-window worker, not 750k)
    WORKER_COMPACT_THRESHOLD_TOKENS         150000  used-token trigger (no PR open yet); also the fallback when the window can't be parsed
    WORKER_COMPACT_REQUIRE_WINDOW            1       (issue #296) refuse to inject via the flat-fallback threshold when the worker's window size can't be confirmed at all (0=off); see header comment
    WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS  300000  raised trigger once the worker's PR is open (scales with the base threshold; see header comment)
    WORKER_COMPACT_BUSY_PATTERN             (auto)  capture-pane busy-indicator regex (per iss-* window)
    WORKER_COMPACT_START_TIMEOUT_SECS       15      max wait for compaction to start
    WORKER_COMPACT_FINISH_TIMEOUT_SECS      300     max wait for compaction to finish
    WORKER_COMPACT_VERIFY_TIMEOUT_SECS      30      max wait for the pane's ctx reading to refresh post-compact
    WORKER_COMPACT_POLL_SECS                2       capture-pane poll interval
    WORKER_COMPACT_SCAN_SECS                30      how often its own loop sweeps all iss-* windows
    WORKER_COMPACT_NUDGE_PROMPT       (see header)  text sent to resume the worker after compaction
    WORKER_COMPACT_BACKOFF_SECS             600     cooldown for a window after a timeout/ineffective verdict
    WORKER_COMPACT_MAX_FAILURES             3       consecutive failures before giving up on a window entirely
    WORKER_AUTO_DELIVER               1       (issue #313) end a parked-at-rest interactive worker session (/quit) so its listener claims an already-queued requeue.sh brief; see header comment
    WORKER_DELIVER_POLL_SECS                2       capture-pane poll interval while waiting for the session to end
    WORKER_DELIVER_END_TIMEOUT_SECS         15      max wait for the session to actually end after /quit
    WORKER_DELIVER_LISTENER_WAIT_SECS       900     (issue #1145) total wait when claude exited but the listener is still running its acceptance check / outcome write
    WORKER_DELIVER_BUSY_GRACE_SECS          15      (issue #1301) grace after the listener stops being busy (check done, retry session over) before a timeout can fire
    WORKER_DELIVER_BACKOFF_SECS             600     cooldown for a window after a failed delivery attempt
    WORKER_DELIVER_MAX_FAILURES             3       consecutive failures before giving up on a window entirely
    WORKER_DELIVER_HARD_RESTART_AFTER       1       failed /quit attempts before hard-restarting a clean finished worker (#941)
    WORKER_DELIVER_COMPOSER_STALL_THRESHOLD 20      (issue #436) composer_not_clear skips racked up against the same pending brief (not reset by an interleaved skip for a different reason) before a loud, once-only escalation; see header comment
    WORKER_DELIVER_SHELL_STALL_THRESHOLD    20      (issue #559) same shape as composer_not_clear's threshold above, for a window parked "shell" instead of "cli"; see header comment
    WORKER_DELIVER_TERMINAL_STALL_THRESHOLD 20      (issue #601) same shape again, for reason=task_not_terminal — a worker_current_task_terminal() refusal that never self-heals or escalates on its own otherwise; see header comment
    WORKER_DELIVER_BUSY_STALL_SECS          900     (issue #871) seconds a done worker's brief may be held by reason=pane_busy before one deliver_stall coord-inbox item (names the composer text); 0=off
    WORKER_DELIVER_GAVE_UP_STALL_THRESHOLD  20      (issue #600) same shape again, for a window stuck at the give-up gate (WORKER_DELIVER_GAVE_UP=1) — the one case that otherwise logs nothing at all, every sweep, forever; see header comment
    WORKER_DELIVER_HARD_RESTART             1       (issue #659) at the give-up gate, hard-restart a worker whose worktree is clean (kill window+container, provision-worker.sh --wake) so it claims its queued brief; dirty worktree still escalates; 0=escalate only
    COMPACT_QUEUED_MARKER_PATTERN     (auto)  queued-input marker checked when retracting a stuck phase=start injection; see header comment
    COMPACT_RETRACT_BACKSPACES        12      Backspace keystrokes sent alongside the retraction Escape (coord + worker, shared; issue #265/#290)
    COMPACT_SUBMIT_SETTLE_SECS        1       settle delay around the injection-submit Enter (coord + worker, shared; issue #290); see header comment
    COMPACT_REPLAY_PATTERN            (auto)  post-compact replayed-/compact rejection text tolerated during verify (coord + worker, shared; issue #292); see header comment
    COMPACT_REPLAY_MIN_REAL_SECS      5       min finish-phase duration to trust a detected replay as real (coord + worker, shared; issue #292); see header comment
    COMPACT_COMPOSER_CHROME_PATTERN   (auto)  non-input UI chrome (recap/spinner-verb/"clear to save" hint) excluded from compact_last_pane_line's result (issue #436); see header comment
    STALL_WAKE_SECS     0         (issue #366) periodic quiet-period check-in wake for a fully idle swarm (0=off; suggested 3600); see header comment
    STALL_WAKE_PROMPT   (built-in) coord-inbox instructions written on a stall wake
    SWARM_PARKED_FILE   (auto)    <project>/.swarm/parked — operator park switch, suppresses stall and idle-capacity wakes
    WATCH_DISPATCH_PAUSE_WAKE 1   coord-inbox note + doorbell when the nightly dispatch-paused marker lifts (0=off)
    WATCH_IDLE_CAPACITY_WAKE_SECS 2700  at most one idle-capacity note per interval while slots are free and issues are dispatchable (0=off); see header comment
    WATCH_IDLE_CAPACITY_CHECK_SECS 600  minimum gap between available-issues.sh queries for the above
    WATCH_IDLE_CAPACITY_REPEAT_SECS 21600  no repeat idle-capacity note for an unchanged issue set within this window; also the cap for the zero-worker retest, which doubles per unchanged repeat (#1306)
    WATCH_IDLE_CAPACITY_RETEST_SECS 3600  with zero live workers, note again after this long even if the issue set is unchanged (#1156; 0=off)
    WATCH_DISPATCH_RETRY_TTL_SECS 1200  a spawn_stagger/host_load refusal queued by provision-worker.sh is retried this long, then dropped (#1156; 0=off)
    WATCH_DISPATCH_RETRY_GH_TTL_SECS 5400  same, but once the latest retry found GitHub unreachable or its API limit used up (gh_unavailable, #1323); the limit resets hourly, so this outlasts it; counted from first queue; 0=use the TTL above
    WATCH_CAPACITY_POLL_SECS 60   tick of the loop running both checks above

DEFAULT WAKE_PROMPT (top-up mode)
    Coordinator triages outcomes, then refills workers toward MAX_WORKERS
    (capped by MAX_TMUX_WINDOWS) using the @me-or-unassigned filter.
    Set WAKE_PROMPT explicitly to revert to triage-only behavior.

EVENTS LOG
    Appends to <project>/.swarm/events.log:
      watch.start          boot banner with backend + caps
      coord.pause          watch-pause.sh started a pause (mode, until, reason)
      coord.resume         a pause ended (reason=manual or expired)
      worker.finish        outcome JSON detected (issue, ok|err) — fired only
                           for worktrees registered with this PROJECT_DIR
      worker.finish.skip   outcome JSON detected for a foreign worktree
                           (sibling repo sharing the same WORKSPACE parent)
      worker.finish.corrected  a SECOND outcome JSON for a task_id already
                           announced via worker.finish — a check-fail retry
                           or other write_outcome() reconciliation flipping
                           ok<->err after the first wake already fired
                           (issue #468). Logged and durably recorded (sweep
                           post + coord-inbox write still run) but never
                           fires a second coord.wake — see on_outcome.
      watch.outcome_folded  (issue #1174) an ok outcome whose task already has an
                           unprocessed outbox message (ci-handoff fyi) got no
                           inbox item of its own; task=<id>. err outcomes and
                           ok outcomes with no outbox message are unaffected.
      coord.wake           the one-line inbox nudge was pasted via llm-start.sh
                           (or coord.wake.skip reason=debounce|pane_busy — the
                           latter only on a coord_wake_retry_pass dirty-draft
                           retry finding the pane busy now, issue #430 self-
                           review — or reason=inbox_empty|already_submitted, a
                           coord_wake_hold_retry_pass/coord_wake_retry_pass
                           retry tick finding this pending wake has nothing
                           left to accomplish, issue #497: inbox_empty means
                           coord_inbox_count is now 0 — every payload this
                           wake would have announced was already triaged by
                           the time the retry ran; already_submitted means the
                           coordinator transcript already has a typed turn,
                           newer than the pending file, that itself contains
                           the nudge line AND is at least as new as every
                           CURRENT coord-inbox file (self-review finding: a
                           purely textual match would otherwise sweep in a
                           payload that arrived after that turn) — the
                           operator finished the draft the paste landed in,
                           or otherwise submitted it themselves, before the
                           retry got to it); the FULL
                           payload for this wake already landed in
                           coord-inbox/ beforehand — see coord.inbox.write
                           below (issue #430)
      coord.inbox.write    (issue #430) a wake payload (outcome/outbox/activity-poll)
                           was written to <project>/.swarm/coord-inbox/ as its own
                           .md file — unconditional, fires even when the doorbell
                           itself is about to be debounced/deferred, and (for
                           trigger=activity_poll) with NO accompanying coord.wake at
                           all, since activity-poll findings are inbox-only
      coord.wake.defer     the doorbell paste was held this cycle and marked pending;
                           coord_wake_hold_retry_pass keeps checking every
                           COORD_WAKE_BUSY_RETRY_SECS. reason= says which gate held it:
                             pane_busy     (issue #430) coordinator mid-turn
                             human_present (issue #459) the operator typed into the
                                           coordinator session within COORD_HUMAN_IDLE_SECS,
                                           or a worker session within WORKER_HUMAN_IDLE_SECS
                             debounce      (issue #456) another doorbell rang inside
                                           DEBOUNCE_SECS. Pre-#456 this was a
                                           coord.wake.skip that dropped the doorbell
                                           permanently; it is now held and re-rung
                             swarm_busy    (issue #459) WAKE_DEFER_ON_SWARM_BUSY=1 and a
                                           worker is mid-turn or holds a queued brief
                             waiter_armed  COORD_INBOX_WAITER=1 and the coordinator's
                                           background waiter is running; it rings
                                           (coord.wake.waiter_rang), or after
                                           COORD_INBOX_WAITER_GRACE_SECS the wake is
                                           typed (coord.wake.waiter_overdue)
                             wake_gate_wait   (issue #1087) CMINDER_WAKE_GATE=1 and a new
                                           inbox item has no corpusminder decision yet;
                                           rung anyway after CMINDER_WAKE_GATE_TIMEOUT_SECS
                             wake_gate_record (issue #1087) every new item was decided
                                           RECORD/ASK_OPERATOR; the held wake is dropped
      coord.wake.gate_wake (issue #1087) a doorbell carried corpusminder's WAKE brief
                           (decisions=ids items=N)
      coord.wake.gate_skip (issue #1087) no doorbell: every new item decided RECORD or
                           ASK_OPERATOR (decisions=ids items=N)
      coord.wake.gate_fallback
                           (issue #1087) rung without a WAKE decision: reason=timeout,
                           unreachable, http_<code>, bad_json, gate_off, events_off,
                           cminder_settings_missing, rung_without_wake ...
      coord.wake.defer_ceiling
                           (issue #430) a held wake hit COORD_WAKE_BUSY_CEILING_SECS
                           (15min default) with its gate still closed — delivered anyway
                           so a long coordinator turn can't starve a wake forever.
                           reason= names the gate. NEVER fires for human_present
                           (issue #459): a present operator is never forced over, so
                           that hold has no ceiling and waits them out
      coord.wake.deferred  (issue #422) llm-start.sh reported a dirty coordinator
                           composer (rc 3) instead of pasting — reason=composer_dirty;
                           the prompt is persisted for coord_wake_retry_pass, not dropped
      coord.wake.retry     (issue #422) coord_wake_retry_pass re-attempted a
                           previously-deferred wake (age=Ns since it first deferred)
      coord.wake.deferred_delivered
                           (issue #422/#430) a retried deferred wake finally landed —
                           the dirty-draft pending file is cleared (issue #422), or,
                           for trigger=pane_busy (issue #430), the pane went idle (or
                           the ceiling fired) and coord_wake_hold_retry_pass delivered it
      coord.wake.deferred_stale
                           (issue #422) a wake has been deferred ≥COORD_WAKE_DEFER_WARN_SECS
                           with every retry still reading the composer dirty — loud WARN,
                           not a give-up (retries continue); see that var's header comment
      coord.wake.blocked   (issue #973) a dirty composer has held wakes ≥COMPOSER_DIRTY_ALERT_SECS:
                           state=start (blocked=Ns, needs-you item filed) and, when the
                           pending wake finally clears, state=clear (blocked=total Ns, item
                           closed); sum the pairs for blocked-hours
      sweep.run           sweep-swarm-outcomes.sh fired (when POST_OUTCOMES=1)
      watch.autoclose      kill-finished-workers.sh reaped ≥1 window (trigger=outcome|pr_poll,
                           killed=N); passes that reap nothing are not logged
      reap.window          per-target kill record written by kill-finished-workers.sh
                           (issue, window, branch, reasons, capture=<pane snapshot path>)
      reap.worktree        (issue #439) a worktree was actually removed (issue, branch, dir)
                           — logged, right after the removal SUCCEEDS (issue #446: moved from
                           before to after so a failed removal can't leave a blessed event on
                           record for a still-present worktree), by each of the three sites in
                           this codebase that ever do it: kill-worktree.sh (covering this
                           script and kill-finished-workers.sh's --with-worktree path, its
                           only callers), reap-orphan-worktrees.sh's own dangling-registration
                           path, and swarm-merge.sh's own fallback removal — three call sites,
                           same event shape, so worktree_vanish_sweep_pass below can check for
                           it regardless of which one triggered the removal, before flagging a
                           disappearance as unblessed
      reap.husk            (issue #632) reap-orphan-worktrees.sh removed a .git-less wt-issue-N
                           husk folder (issue, dir, bytes) — never a registered worktree
      reap.worktree.error  (issue #446) the removal at one of those same three call sites
                           failed (issue, branch, dir, reason=remove_failed|rm_failed) — no
                           reap.worktree event was logged for it, so the worktree stays
                           "known" and a later genuine disappearance still gets caught by
                           worktree_vanish_sweep_pass
      watch.timer.start    a background timer loop started — pr-poll/check-on-done
                           timer loop, and/or (issue #226) the separate
                           worker-compact loop, and/or (issue #366 Part A) the
                           separate stall-wake loop (stall_wake_secs=); one line
                           per loop actually started
      watch.stale_daemon   (issue #296) this process's own script changed on disk since it
                           started — logged once, immediately before this daemon shuts itself
                           down entirely (script, launch_mtime, current_mtime, pid, started_at);
                           see WATCHER_STALE_CHECK in the header comment
      watch.stale_daemon_respawn
                           (issue #405) logged right after watch.stale_daemon, only when
                           WATCHER_STALE_RESPAWN=1, this pane's identity (TMUX_PANE) is
                           known, AND `tmux respawn-pane -k` (asked to restart this pane's
                           original command under the now-current code) exited 0 — this is
                           a claim the pane actually came back, not just that a respawn was
                           attempted; see WATCHER_STALE_RESPAWN in the header comment
      watch.stale_daemon_respawn_failed
                           (issue #405) logged instead of watch.stale_daemon_respawn when
                           `tmux respawn-pane -k` exited non-zero (gone/stale pane id, dead
                           tmux server) — the pane may still be dead; the old kill-only
                           recovery (re-run llm-start.sh) applies (pane, pid)
      watch.pr_poll        terminal PR detected via periodic gh poll (reap backstop);
                           reason=stale_pr_ignored when the terminal PR
                           predates the worktree (issue #185 — recycled
                           branch name, not evidence about this worktree);
                           reason=orphan_no_window when the worktree has no
                           live iss-N tmux window for kill-finished-workers.sh
                           to reap (issue #225 — logged once per issue, left
                           to watch.orphan_sweep instead)
      watch.orphan_sweep   reap-orphan-worktrees.sh --pr-finalized sweep ran
                           (issue #225 — reaped=N); passes that reap nothing
                           are not logged (dry runs always are)
      watch.activity_poll  (issue #392) periodic gh-search poll found a PR
                           merged / issue closed with no other wake path —
                           reason=detected (count=N, followed by a
                           coord.inbox.write trigger=activity_poll — issue #430:
                           activity-poll findings are inbox-only, no doorbell,
                           so no coord.wake accompanies this) or a skip
                           (pr, issue — see WATCH_ACTIVITY_POLL_SECS's
                           header comment for the full noise-control
                           rationale): reason=skipped_self_reaped (already
                           covered by this swarm's own reap.window event)
                           or reason=skipped_worktree_live ($WORKSPACE/
                           wt-issue-<N> still exists — pr_poll_pass's own
                           reap machinery just hasn't reached it yet)
      activity_poll.error  (issue #392) gh pr list/issue list failed this
                           cycle (reason=gh_pr_list_failed|gh_issue_list_failed);
                           cursor is NOT advanced on this path, so the next
                           tick retries the same window
      stall.check          (issue #366 Part A) run_stall_wake_loop's tick found the swarm
                           quiet long enough (quiet_secs, threshold=STALL_WAKE_SECS) and is
                           about to write the coord-inbox entry + attempt a wake — followed
                           by the same coord.inbox.write/coord.wake/coord.wake.defer* events
                           every other wake path logs, with trigger=stall
      capacity.pause_lifted  the nightly dispatch-paused marker went away (slots=N;
                           reason=no_free_slots when nothing was written) — followed by
                           coord.inbox.write/coord.wake* with trigger=dispatch_pause_lifted
      capacity.load_cleared  (issue #803) a host_load refusal's marker was cleared because load1 and
                           load5 fell under the ceiling (slots=N; reason=no_free_slots|parked_or_paused
                           when nothing was written) — followed by coord.inbox.write/coord.wake* with
                           trigger=host_load_cleared
      capacity.idle_wake   free slots and dispatchable issues (slots, ready, night_ok) —
                           followed by coord.inbox.write/coord.wake* with trigger=idle_capacity
      capacity.idle_check  the idle-capacity gh query found nothing to wake for
                           (reason=nothing_dispatchable|available_issues_failed)
      dispatch.idle_none   (issue #901) an idle_capacity wake was consumed and no worker window
                           appeared (reason=none_started|note_unprocessed; night_ok=N is logged beside it)
      watch.worktree_vanished  (issue #439) a tracked worktree disappeared with no
                           reap.worktree event logged for it since it was last
                           confirmed present (issue, dir, reason=no_reap_event) — the
                           signature of a bare `git worktree remove`/`rm -rf` run outside
                           every blessed reap path; followed by a coord.inbox.write
                           trigger=worktree_vanished (no doorbell — the worktree is already
                           gone, nothing here is urgent)
      watch.pending_brief_sweep  (issue #439) pending_brief_marker_sweep_pass posted a
                           SWARM_PENDING_BRIEF: queued PR comment for an own worktree whose
                           inbox/ has a real unclaimed brief and whose PR's marker wasn't
                           already "queued" (pr, dir, reason=posted) — the backstop for a
                           brief queued before its PR existed, so requeue.sh's own marker
                           post never fired
      pr.status.post       (issue #536) pr_status_sweep_pass posted the swarm/worker commit status
                           (pr, sha, state=pending|failure|success, desc)
      pr.status.skip       (issue #536) no post this cycle (pr, reason=unchanged|no_sha|api_error)
                           (issue #1144: *.skip lines log only when the reason changes per subject, or hourly: SKIP_LOG_REPEAT_SECS)
      watch.check_on_done  check-on-done result (issue, task_id, result=running|pass|fail|skipped)
      watch.reconcile      (issue #451, superseded issue #314's watch.outcome.synth
                           — see WATCH_SYNTH_OUTCOME's removal note below) a
                           done-ish signal (ready-for-review status, or a PR
                           appearing) was seen with no completion record for
                           that task_id yet (issue, task_id, reason=
                           status_ready_no_outcome|pr_open_no_outcome). Never
                           writes done/*.json — the worker is the only writer
                           now (scripts/task-done.sh). Usually means the
                           worker hasn't reached its task-done.sh step yet;
                           self-heals on the next poll once it does. Pure
                           observability — takes no other action.
      cap.refused          provision-worker.sh hit MAX_WORKERS / MAX_TMUX_WINDOWS
      coord.compact        /compact injected before wake (used, threshold, trigger=poll|wake)
      coord.compact.skip   auto-compact skipped this cycle (reason=pane_busy|no_fresh_probe|cooldown|...,
                           trigger=poll|wake — reason=cooldown only ever fires trigger=poll)
      coord.compact.timeout  gave up waiting on the busy indicator (phase=start|finish, waited, trigger=poll|wake)
      coord.compact.resubmit  (issue #290) the injection Enter didn't appear to submit
                           (composer still held the pasted text, pane not busy) — resent
                           it once before falling through to the normal start-wait
                           (trigger=poll|wake)
      coord.compact.retracted  (issue #265/#290) a phase=start timeout's injected /compact was
                           retracted (Escape/Backspace) — the queued-input marker was gone AND
                           the composer's own last line was genuinely empty on re-capture
                           (trigger=poll|wake)
      coord.compact.retract_failed  (issue #265/#290) same retraction attempt, but the
                           queued-input marker was STILL visible, or the composer still held
                           leftover text, after Escape/Backspace — investigate (trigger=poll|wake)
      coord.compact.retract_skip  (issue #290) retraction skipped entirely — the pane's busy
                           pattern still matched at retraction time (e.g. a compaction that IS
                           genuinely running despite the phase=start timeout — see #274), so no
                           Escape/Backspace was sent (trigger=poll|wake)
      coord.compact.delivered_as_text  (issue #292) a phase=start timeout fired, but the
                           composer was ALREADY empty (no ghost text) — no retraction attempted
                           (nothing queued left to retract). Most likely explanation: the injected
                           /compact reached the model as a plain chat message instead of executing
                           as a slash command, so no compaction ran despite looking "submitted"
                           (trigger=poll|wake)
      coord.compact.done   busy indicator cleared — compaction confirmed finished (waited, trigger=poll|wake)
      coord.compact.replayed  (issue #292) the CLI's post-compact continuation replayed the
                           same /compact prompt and it rejected harmlessly ("Not enough messages
                           to compact.") within the verify window, AND the finish-phase busy
                           duration cleared COMPACT_REPLAY_MIN_REAL_SECS (rules out the text
                           instead being an outright rejection of the injection itself — see that
                           var's header comment) — the ineffective-compaction check is skipped for
                           this attempt rather than risking a misread (before, trigger=poll|wake)
      coord.compact.ineffective  context didn't drop post-compact (before, after, trigger=poll|wake) — investigate
      coord.compact.verify_skip  probe never refreshed post-compact — inconclusive, not a failure (trigger=poll|wake)
      coord.compact.skip reason=no_window_for_floor  (issue #296, AUTO_COMPACT_REQUIRE_WINDOW=1
                           default) at/over the (flat-fallback) threshold, but the coordinator's
                           window size couldn't be confirmed at all — refused rather than trust that
                           fallback blindly (trigger=poll|wake); see header comment
      coord.recycle        (issue #717) /clear typed into the idle coordinator pane, startup checklist re-run
                           (trigger=after_compact|age, age=secs); COORD_RECYCLE=1 only
      coord.recycle.skip   a due recycle was held back (reason=not_cli|pane_busy|human_present|
                           composer_dirty|pending_approval|locked|clear_not_submitted, trigger=...)
      coord.recycle.checklist_failed  /clear landed but a checklist injection attempt exited nonzero (rc, trigger, try=n/N)
      watch.recycle_inject_failed  (issue #934) every bounded retry failed; a recycle_failed coord-inbox note was written (rc, tries, trigger)
      worker.compact        /compact injected into an iss-* window (issue, used, threshold, wrapup)
      worker.compact.skip   worker auto-compact skipped this window this cycle (issue,
                           reason=pane_busy|no_ctx_parsed|task_done|backoff|...; reason=task_done
                           means the window's current task already finished — see worker_task_done()
                           — reason=backoff means a prior timeout/ineffective is still cooling down,
                           logged every sweep it would otherwise have fired, same as
                           coord.compact.skip reason=cooldown)
      worker.compact.timeout  gave up waiting on the worker's busy indicator (issue, phase=start|finish, waited)
      worker.compact.resubmit  (issue #290) the injection Enter didn't appear to submit
                           (composer still held the pasted text, pane not busy) — resent
                           it once before falling through to the normal start-wait (issue)
      worker.compact.retracted  (issue #265/#290) a phase=start timeout's injected /compact was
                           retracted (Escape/Backspace) — the queued-input marker was gone AND
                           the composer's own last line was genuinely empty on re-capture (issue)
      worker.compact.retract_failed  (issue #265/#290) same retraction attempt, but the
                           queued-input marker was STILL visible, or the composer still held
                           leftover text, after Escape/Backspace — investigate (issue)
      worker.compact.retract_skip  (issue #290) retraction skipped entirely — the pane's busy
                           pattern still matched at retraction time (see coord.compact.retract_skip
                           above) — no Escape/Backspace was sent (issue)
      worker.compact.delivered_as_text  (issue #292) same signal as coord.compact.delivered_as_text
                           above — composer already empty at a phase=start timeout, no ghost text
                           to retract; most likely the injected /compact was delivered as a plain
                           chat message rather than executed as a slash command. Still counted as
                           a failure (worker_compact_record_failure) — no compaction ran (issue)
      worker.compact.done   worker busy indicator cleared — compaction confirmed finished (issue, waited)
      worker.compact.replayed  (issue #292) same signal as coord.compact.replayed above — the
                           CLI's post-compact continuation replayed /compact and it rejected
                           harmlessly ("Not enough messages to compact.") within the verify
                           window, AND the finish-phase busy duration cleared COMPACT_REPLAY_
                           MIN_REAL_SECS (rules out the text instead being an outright rejection
                           of the injection itself); ineffective-compaction check skipped for this
                           attempt, and counted as a SUCCESS (worker_compact_record_success) — the
                           busy indicator already confirmed this attempt's own compaction genuinely
                           ran; the replay is noise in the verify comparison, not evidence of
                           failure (issue, before)
      worker.compact.ineffective  worker context didn't drop post-compact (issue, before, after) — investigate
      worker.compact.verify_skip  worker's ctx reading never refreshed post-compact — inconclusive, not a failure
      worker.compact.skip reason=no_window_for_floor  (issue #296) same guard as
                           coord.compact.skip reason=no_window_for_floor above, applied to a worker
                           window (issue) — in practice unreachable today, see
                           WORKER_COMPACT_REQUIRE_WINDOW's header comment
      worker.compact.giving_up  (issue #252) N consecutive timeout/ineffective verdicts for this
                           window (issue, failures=N) — maybe_worker_compact stops attempting
                           /compact for it until the watcher restarts; logged once, not every sweep
      worker.deliver.attempt  (issue #313) a worker window is idle-at-rest inside a live agent
                           session with a brief genuinely waiting in inbox/ — about to inject /quit (issue)
      worker.deliver.skip   parked-brief delivery skipped this cycle (issue, reason=task_not_terminal|
                           pane_busy|no_ctx_parsed|composer_not_clear|backoff|mktemp_failed —
                           task_not_terminal means the CURRENT processing/ task's status isn't
                           ready-for-review/done-no-pr/blocked yet (issue #578 made "blocked"
                           terminal too — it just means no status file at all, or a genuinely
                           non-terminal value);
                           no_ctx_parsed means no interactive statusline is rendered on screen — most
                           likely a WORKER_HEADLESS=1 worker's `claude -p` run, which never shows busy
                           chrome for worker_pane_busy() to key off — see worker_current_task_terminal()'s
                           header comment for the false-completion bug this positive gate closes)
      worker.deliver.resubmit  (issue #290-style) the /quit Enter didn't appear to submit
                           (composer still held the pasted text, pane not busy) — resent it
                           once before falling through to the normal end-wait (issue)
      worker.deliver.ended  the session ended and its listener claimed the pending brief
                           (worker_pending_brief went false — issue #344, NOT a worker_pane_state
                           cli -> shell read, which a same-poll-window relaunch can miss entirely)
                           within WORKER_DELIVER_END_TIMEOUT_SECS (issue, waited)
      worker.deliver.ok     (issue #437) a queued brief was actually delivered/claimed — the
                           positive counterpart to worker.deliver.skip, so a stall's eventual
                           recovery is attributable after the fact instead of vanishing into
                           silence once the skip lines stop (issue, brief=<inbox filename>,
                           release=auto_deliver|listener_claim_after_quit[, waited][, late=1] —
                           auto_deliver: this script's own /quit injection above ended the
                           session and its listener claimed the brief, logged right alongside
                           worker.deliver.ended; auto_deliver with late=1 (self-review, round 2):
                           the same /quit injection, but its effect only landed on a LATER sweep,
                           after this script's own synchronous wait had already given up and
                           logged worker.deliver.timeout — worker_deliver_detect_claim() ties the
                           eventual departure back to WORKER_DELIVER_TIMED_OUT_BRIEF's record of
                           exactly which brief that timed-out attempt was waiting on, however many
                           sweeps late the departure is observed; listener_claim_after_quit:
                           worker_deliver_detect_claim() noticed, on a LATER sweep, that a brief it
                           had previously seen genuinely pending while the window sat parked in
                           "cli" state has since vanished WITHOUT either of the above having
                           claimed credit for it — i.e. something else released the parked
                           session, almost always a human attaching and running /quit by hand per
                           the documented manual fallback. Never logged for a "shell"-state
                           window's routine self-heal (issue #43) — only for a brief this script
                           had already flagged as stuck in the exact parked-session scenario
                           worker.deliver.attempt/.skip describe, so this event's presence or
                           absence answers "did WORKER_AUTO_DELIVER=1 do its job, or did a human
                           have to intervene?" for every such stall. issue #600/#653: only the
                           late=1 variant also resets WORKER_DELIVER_LAST_FAIL/FAIL_COUNT/GAVE_UP
                           for this issue (worker_deliver_record_success) — a giving_up followed
                           by a late=1 success is NOT a permanent give-up, since THIS SCRIPT'S OWN
                           /quit is what actually worked. listener_claim_after_quit deliberately
                           does NOT reset those (a human's manual release must not re-arm
                           automatic /quit delivery — see worker_deliver_detect_claim's header
                           comment); see worker.deliver.giving_up below)
      worker.deliver.extend   (issue #1145) END_TIMEOUT passed but claude had exited and the listener is still
                           running its check/outcome write; keeps waiting up to WORKER_DELIVER_LISTENER_WAIT_SECS (once per attempt)
      worker.deliver.timeout  gave up waiting for the session to end after /quit (issue, waited) —
                           counted as a failure (worker_deliver_record_failure)
      worker.deliver.delivered_as_text  composer already empty at the end-timeout — no ghost text
                           to retract; most likely /quit was delivered as a plain chat message
                           rather than executed as a slash/exit command (issue)
      worker.deliver.retracted / .retract_failed / .retract_skip  same shape as the worker.compact.*
                           retraction events above, applied to a stuck /quit injection (issue)
      worker.deliver.giving_up  (issue #313) N consecutive failed delivery attempts for this window
                           (issue, failures=N) — maybe_worker_deliver_brief stops attempting /quit
                           for it until EITHER the watcher restarts OR a GENUINE late delivery
                           success is observed, whichever comes first (issue #600: the timed-out
                           /quit that triggered this can still land late — see worker.deliver.ok's
                           late=1 variant, which resets this via worker_deliver_record_success;
                           issue #653: a listener_claim_after_quit — a human's manual release —
                           deliberately does NOT reset this, see worker_deliver_detect_claim's
                           header comment); until one of those, the brief stays queued for a human
                           to release manually (attach and /quit) — logged once, not every sweep
      worker.deliver.composer_stalled  (issue #436) WORKER_DELIVER_COMPOSER_STALL_THRESHOLD
                           worker.deliver.skip reason=composer_not_clear events racked up against
                           the SAME pending brief (issue, brief=<inbox filename>, skips=N) — a
                           sweep that skips for a DIFFERENT reason in between (pane_busy, backoff,
                           task_not_terminal) does not reset this count, only a different brief
                           does, so it's not strictly "N consecutive sweeps" but does mean the
                           threshold is always eventually reached rather than reset away by
                           routine interleaved traffic. Unlike
                           worker.deliver.giving_up, this never stops maybe_worker_deliver_brief
                           from retrying (composer_not_clear can still self-heal on its own,
                           e.g. a human submits or clears their draft): it's a loud, once-per-
                           streak WARNING plus a durable coord_inbox_write so the stall surfaces
                           on the coordinator's next wake instead of aging silently behind
                           routine .skip lines; the streak resets (and can re-escalate) if a
                           DIFFERENT brief starts pending for this window
      worker.deliver.shell_stall  (issue #559) same shape as worker.deliver.composer_stalled
                           just above, for a window parked "shell" (worker-listener.sh's own
                           idle bash loop, issue #43) instead of "cli": WORKER_DELIVER_SHELL_
                           STALL_THRESHOLD sweeps have found the SAME brief still pending in
                           inbox/ with the pane sitting idle (issue, brief=<inbox filename>,
                           skips=N). "shell" is normally self-healing on its own the moment
                           anything redraws that bash prompt, so maybe_worker_deliver_brief logs
                           no per-sweep .skip for it at all (unlike composer_not_clear) and never
                           injects a keystroke to force that redraw (no reliable way to confirm
                           the shell's own input line is empty) — this WARNING plus its durable
                           coord_inbox_write is the entire fix: a human who attaches and presses
                           Enter (or runs anything) lets issue #43's self-heal finish the job.
      worker.deliver.terminal_stalled  (issue #601) same shape as worker.deliver.composer_stalled
                           above, for reason=task_not_terminal: WORKER_DELIVER_TERMINAL_STALL_
                           THRESHOLD sweeps have found the SAME brief still pending while
                           worker_current_task_terminal() keeps refusing (issue, brief=<inbox
                           filename>, skips=N). Since issue #578 made `blocked` terminal too,
                           this reason now means either the task is still genuinely in flight,
                           or worker_current_task_terminal() is failing to recognize a
                           completion it should (the #370/#601 status-file-mismatch/brief-less-
                           task fallbacks) — this WARNING plus its durable coord_inbox_write
                           surfaces either case instead of letting the skip lines age silently
                           (the corpusminder-spring iss-1175 incident this closes: ~5.5h,
                           task_not_terminal every sweep, nothing escalating).
      worker.deliver.gave_up_stalled  (issue #600) WORKER_DELIVER_GAVE_UP_STALL_THRESHOLD
                           sweeps have hit the give-up gate (WORKER_DELIVER_GAVE_UP=1) with the
                           SAME brief still pending (issue, brief=<inbox filename>, skips=N).
                           Unlike composer_stalled/shell_stall/terminal_stalled above, the gate
                           this escalates logs NOTHING per-sweep on its own, not even a
                           worker.deliver.skip — the one-time worker.deliver.giving_up WARNING at
                           the moment of the 3rd consecutive /quit timeout is the only prior
                           record, and issue #600's incidents show that record going unnoticed
                           for hours (one case: a day, with a 🔴 PR on hold the whole time) while
                           the window sits silently stuck with no further signal at all. Never
                           clears WORKER_DELIVER_GAVE_UP itself — only a real delivery success
                           (worker.deliver.ok, via worker_deliver_record_success) does that; this
                           is a loud, once-per-streak WARNING plus a durable coord_inbox_write so
                           a stall that outlives the original WARNING still surfaces on the
                           coordinator's next wake, same as its composer/shell/terminal siblings.
      worker.deliver.hard_restart  (issue #659) the give-up gate found the worktree clean (no uncommitted
                           files, no commits missing from every remote) and killed the window +
                           container, then ran provision-worker.sh --wake for the queued brief
                           (issue, brief, result=ok|retry — retry: the wake was refused or failed and
                           the .swarm/sidelined marker left behind lets sideline_wake_pass retry it).
      worker.deliver.hard_restart_skip  (issue #659) hard restart declined, logged once per brief
                           (issue, brief, reason=dirty|unpushed|git_failed|marker_unwritable|disabled): the gate falls
                           through to the existing deliver_stall escalation, unchanged.
      worker.listener.selfheal  (issue #506) worker-listener.sh's own ordinary self-heal
                           path claimed a queued v2 brief on its own — an idle listener, or
                           one draining several queued briefs back-to-back — and is about
                           to start a fresh interactive session seeded with it (issue,
                           task_id). Forwarded from a marker in the worktree's own
                           .swarm/tasks/claims/ (worker-listener.sh cannot call log_event
                           itself — it runs inside its own worktree's sandboxed container,
                           which never mounts $PROJECT_DIR, see #514) by
                           dispatch_selfheal_claim/on_selfheal_claim; the marker is deleted
                           once forwarded. Distinct from worker.deliver.ok/.attempt, which
                           cover maybe_worker_deliver_brief's own /quit injection into a
                           STUCK, still-live session — this is the ordinary "nothing was
                           stuck" path, with no record of its own before this issue.
                           watcher_paste_epochs() includes it alongside worker.start so a
                           machine-delivered brief here isn't misread as a human paste
                           (human_typed_since).
      worker.listener.selfheal.skip  self-heal claim marker detected for a foreign worktree
                           (issue, reason=foreign_worktree, path) — same cross-talk guard
                           as worker.finish.skip/worker.message.skip

PANE ECHO (issue #38)
    By default, every line appended to events.log — by this process OR any
    sibling script sharing the same file (provision-worker.sh's
    worker.start/cap.refused, worker-listener.sh's worker.requeue) — is
    echoed to stdout as a colorized, glyph-prefixed one-liner, so the
    watcher's tmux window becomes a live status feed instead of sitting
    empty behind the startup banner. events.log itself is untouched — this
    is a stdout-only presentation layer. Set WATCHER_QUIET=1 to disable and
    restore silent-stdout (banner only).

BACKEND
    Auto-detects inotifywait (instant) or falls back to polling find
    (POLL_SECS latency). Install inotify-tools for instant wakes.

EXAMPLES
    coordinator-watch.sh                                # watch \$PWD
    DRY_RUN=1 coordinator-watch.sh                      # log only, no wakes
    POST_OUTCOMES=1 OUTCOME_HOOK=/path coordinator-watch.sh   # + auditing
    coordinator-watch.sh --check-stale                  # is my watcher stale? (issue #296)
EOF
        exit 0
        ;;
    --check-stale)
        shift
        # issue #296 self-review finding: a missing/typo'd project-dir made
        # `realpath` fail outright, which — under this script's
        # `set -euo pipefail` — crashed the whole invocation before it could
        # reach the "no state file" case below, giving an opaque error
        # instead of the same clear, distinct exit 2. Validate first.
        CHECK_PROJECT_ARG="${1:-$PWD}"
        if [ ! -d "$CHECK_PROJECT_ARG" ]; then
            echo "'$CHECK_PROJECT_ARG' is not a directory — usage: coordinator-watch.sh --check-stale [project-dir]" >&2
            exit 2
        fi
        CHECK_PROJECT_DIR="$(realpath "$CHECK_PROJECT_ARG")"
        CHECK_STATE_FILE="$CHECK_PROJECT_DIR/.swarm/coordinator-watch.state"
        if [ ! -r "$CHECK_STATE_FILE" ]; then
            echo "No watcher state file at $CHECK_STATE_FILE — is coordinator-watch.sh running for this project?" >&2
            exit 2
        fi
        # Extracted via grep/cut rather than sourced — script_path could
        # theoretically contain characters that aren't safe to source as
        # shell (e.g. a space in the project's path), and this only ever
        # needs to read four plain key=value lines.
        #
        # issue #296 self-review finding: the state-file WRITE already
        # tolerates a partial/failed write (`... || true` at the write
        # site, above) — a process killed mid-write, or a full disk, can
        # leave a truncated file missing one or more keys. Without `|| true`
        # here too, a missing key makes grep return 1 (no match); under
        # this script's `set -euo pipefail`, and with `pipefail` making a
        # pipeline's status the FIRST failing stage's status regardless of
        # what `cut` did with the empty input, that silently aborted this
        # entire --check-stale invocation before printing anything at all —
        # exiting 1, which reads as STALE with zero explanation. `|| true`
        # makes a missing key resolve to an empty string instead, so the
        # normal "?" placeholders and the liveness check below (empty
        # CHECK_PID correctly falls into the NOT RUNNING branch) still
        # produce a coherent, explained verdict.
        state_get() { grep -m1 "^$1=" "$CHECK_STATE_FILE" | cut -d= -f2- || true; }
        CHECK_PID="$(state_get pid)"
        CHECK_STARTED_AT="$(state_get started_at)"
        CHECK_SCRIPT_PATH="$(state_get script_path)"
        CHECK_MTIME_AT_LAUNCH="$(state_get script_mtime_at_launch)"
        # Same definition as watcher_code_mtime (defined further down, not yet
        # available here): newest mtime of the script AND its sibling _*.sh
        # helpers. The launch value in the state file is that max (#1013), so
        # comparing it to the main script's mtime alone reads STALE/FRESH
        # wrongly whenever a helper is newer than coordinator-watch.sh.
        CHECK_MTIME_NOW=""
        if [ -n "$CHECK_SCRIPT_PATH" ]; then
            CHECK_NEWEST=0
            for _cf in "$CHECK_SCRIPT_PATH" "$(dirname "$CHECK_SCRIPT_PATH")"/_*.sh "$(dirname "$CHECK_STATE_FILE")/.env"; do
                [ -f "$_cf" ] || continue
                _cm="$(stat -c %Y "$_cf" 2>/dev/null || stat -f %m "$_cf" 2>/dev/null || echo "")"
                if [ -n "$_cm" ] && [ "$_cm" -gt "$CHECK_NEWEST" ]; then CHECK_NEWEST="$_cm"; fi
            done
            [ "$CHECK_NEWEST" -gt 0 ] && CHECK_MTIME_NOW="$CHECK_NEWEST"
        fi
        echo "watcher pid:         ${CHECK_PID:-?}"
        echo "started at:           ${CHECK_STARTED_AT:-?}"
        echo "script:               ${CHECK_SCRIPT_PATH:-?}"
        echo "script mtime@launch:  ${CHECK_MTIME_AT_LAUNCH:-?}"
        echo "script mtime@now:     ${CHECK_MTIME_NOW:-?}"
        # This state file is written once at startup and never removed, so
        # it outlives the watcher itself — a clean ONCE=1 exit, a crash, or
        # even this daemon's OWN staleness self-check shutting it down all
        # leave it behind unchanged. Without checking liveness, a dead
        # watcher whose script hasn't changed since it launched would report
        # FRESH/exit 0 — telling the operator "nothing to do" when there is
        # no watcher running here at all. `kill -0` sends no signal, just
        # tests whether the pid exists and is ours to signal.
        #
        # Known limitation (code review, issue #296): `kill -0` alone can't
        # tell "this is still the same watcher" from "an unrelated process
        # was later started and happened to reuse this exact pid" — a
        # narrow race in practice (the OS cycles through a large pid range
        # before reusing one), and CHECK_STARTED_AT is recorded precisely
        # so a future version of this check COULD cross-reference it
        # against the live process's actual start time. Not done here:
        # there's no portable, dependency-free way to read a process's
        # start time across the platforms this project already supports
        # (GNU vs BSD `ps`/`stat` output differs, and `/proc` isn't
        # available everywhere) — accepted as a rare, low-severity gap
        # rather than adding a fragile platform-specific parse for it.
        if [ -z "$CHECK_PID" ] || ! kill -0 "$CHECK_PID" 2>/dev/null; then
            echo "status:               NOT RUNNING — no live watcher process for this pid; run llm-start.sh to start one"
            exit 3
        fi
        if [ -n "$CHECK_MTIME_AT_LAUNCH" ] && [ -n "$CHECK_MTIME_NOW" ] && [ "$CHECK_MTIME_AT_LAUNCH" = "$CHECK_MTIME_NOW" ]; then
            echo "status:               FRESH — running code matches the on-disk script"
            exit 0
        else
            echo "status:               STALE — on-disk script changed since this watcher started; re-run llm-start.sh to get a fresh watcher"
            exit 1
        fi
        ;;
esac

PROJECT_DIR="$(realpath "${1:-$PWD}")"
# Self-locate so defaults follow the script wherever it lives. LLM_START and
# SWEEP env overrides still win for non-standard installs.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_ci-fallback.sh
. "$SCRIPT_DIR/_ci-fallback.sh"   # CI_ROLLUP_DROP_LIVENESS_JQ: swarm/worker is not CI (#536)
# shellcheck source=_swarm-dir.sh
. "$SCRIPT_DIR/_swarm-dir.sh"; swarm_resolve_dir "$SCRIPT_DIR"   # #1201

# Apply <project>/.swarm/.env then sandbox .env.example before reading
# tunables, so caller env > project file > sandbox defaults. This script
# is normally inheriting from the tmux session env (set up by llm-start.sh),
# but the explicit load lets us run it standalone too. The sourced file
# also defines swarm_worktree_parent() which we use below to derive the
# scan directory in a way that honors SWARM_WORKTREE_GROUPING.
# shellcheck source=_load-env.sh
. "$SCRIPT_DIR/_load-env.sh" "$PROJECT_DIR"

# Worker worktrees live at $(swarm_worktree_parent)/wt-issue-N — that's
# either <parent>/wt-issue-N (flat grouping, default) or
# <parent>/<project>-worktrees/wt-issue-N (project grouping; multi-swarm
# hosts). Calling the helper avoids drifting from provision-worker.sh.
# Override with WORKSPACE=<dir> for non-standard layouts.
WORKSPACE="$(realpath "${WORKSPACE:-$(swarm_worktree_parent "$PROJECT_DIR")}")"

DEBOUNCE_SECS="${DEBOUNCE_SECS:-30}"
DRY_RUN="${DRY_RUN:-0}"
ONCE="${ONCE:-0}"
LLM_START="${LLM_START:-$LLM_SWARM_DIR/llm-start.sh}"
# Default wake prompt: top-up mode. The coordinator triages, then refills
# alive worker count toward MAX_WORKERS (subject to MAX_TMUX_WINDOWS) using
# the AVAILABLE filter defined in prompts/coordinator.md. To suppress
# auto-provisioning (old conservative default), set WAKE_PROMPT explicitly
# or invoke with INCLUDE_ASSIGNED_TO_OTHERS / triage-only language.
WAKE_PROMPT="${WAKE_PROMPT:-Worker(s) just finished. Triage their outcome JSONs in worktrees/.swarm/tasks/done/, then top up workers per the Initial Startup Checklist (compute AVAILABLE, count alive workers, fill open slots up to MAX_WORKERS subject to MAX_TMUX_WINDOWS). Use the @me-or-unassigned filter unless INCLUDE_ASSIGNED_TO_OTHERS=1.}"
# issue #129 — worker→coordinator outbox channel; see header comment.
WATCH_OUTBOX="${WATCH_OUTBOX:-1}"
OUTBOX_WAKE_PROMPT="${OUTBOX_WAKE_PROMPT:-}"
POLL_SECS="${POLL_SECS:-2}"
POST_OUTCOMES="${POST_OUTCOMES:-0}"
SWEEP="${SWEEP:-$LLM_SWARM_DIR/scripts/sweep-swarm-outcomes.sh}"
WATCHER_AUTOCLOSE="${WATCHER_AUTOCLOSE:-1}"
# issue #237 — which terminal PR states are reap-eligible for WATCHER_AUTOCLOSE;
# see header comment. Validated below alongside the other enumerated/numeric knobs.
WATCHER_AUTOCLOSE_MODE="${WATCHER_AUTOCLOSE_MODE:-merged}"
KILL_FINISHED="${KILL_FINISHED:-$LLM_SWARM_DIR/scripts/kill-finished-workers.sh}"
WATCH_PR_POLL_SECS="${WATCH_PR_POLL_SECS:-60}"
WATCH_ORPHAN_SWEEP_SECS="${WATCH_ORPHAN_SWEEP_SECS:-3600}"
REAP_ORPHAN="${REAP_ORPHAN:-$LLM_SWARM_DIR/scripts/reap-orphan-worktrees.sh}"
# issue #656: queue the resolve-conflicts brief when a ready PR turns CONFLICTING.
WATCH_CONFLICT_BRIEF="${WATCH_CONFLICT_BRIEF:-1}"
WATCH_SIDELINED_CI_NOTE="${WATCH_SIDELINED_CI_NOTE:-1}"   # issue #1081
# issue #602: retry drafts that pr-ready.sh refused only for CI pending/unreadable.
WATCH_READY_SWEEP_SECS="${WATCH_READY_SWEEP_SECS:-300}"
READY_SWEEP="${READY_SWEEP:-$LLM_SWARM_DIR/scripts/ready-sweep.sh}"
# issue #635: ready-sweep.sh also reports drafts waiting on an already-merged PR.
WATCH_STALE_WAIT_CHECK="${WATCH_STALE_WAIT_CHECK:-1}"
# issue #641: warn when the checkout this watcher runs from is behind origin/<default>.
WATCH_STALE_CHECKOUT_SECS="${WATCH_STALE_CHECKOUT_SECS:-3600}"
# issue #298 — fallback detection for the foreground-only rule; see header comment.
WATCH_BG_VIOLATION_SWEEP_SECS="${WATCH_BG_VIOLATION_SWEEP_SECS:-60}"
WATCH_BG_VIOLATION_PATTERN="${WATCH_BG_VIOLATION_PATTERN:-Running in the background|[0-9]+ shells? still running}"
# issue #467 — backstop for the "stop after two timeouts" rule; see header comment.
WATCH_TIMEOUT_RETRY_SWEEP_SECS="${WATCH_TIMEOUT_RETRY_SWEEP_SECS:-60}"
# Second alternative (issue #599): the Bash tool's own kill text. The tool kills a
# command that outlives its `timeout` param with "Command timed out after <N>"
# (exit 143) and never reaches the worker's marker echo, so the marker alone
# never fired (0 events across 87 kills in fand-etl). Anchored (issue #712) to the
# tool UI's exact line shape, a result continuation line indented exactly 5 spaces (written as
# literal spaces: a {5} quantifier would close the ${VAR:-default} early):
# when a worker cats a file holding that text (tests/fixtures/pane-tool-timeout.txt),
# the tool re-indents the echoed output, so it sits deeper and does not match.
WATCH_TIMEOUT_RETRY_PATTERN="${WATCH_TIMEOUT_RETRY_PATTERN:-WATCH_TIMEOUT_HIT|^     Command timed out after [0-9]}"  # 5 literal spaces: no {5} (the } would end the ${:-} default)
WATCH_TIMEOUT_RETRY_MIN_COUNT="${WATCH_TIMEOUT_RETRY_MIN_COUNT:-3}"
# issue #392 — periodic backstop for operator actions taken entirely
# outside this swarm (e.g. merging/closing a PR, or closing an issue,
# straight in the GitHub web UI) that no other wake path can ever observe;
# see header comment.
WATCH_ACTIVITY_POLL_SECS="${WATCH_ACTIVITY_POLL_SECS:-300}"
# issue #392 self-review: GitHub's search index can lag the actual merge/
# close event by a few seconds — advancing the cursor to the exact query
# time risks permanently skipping an item that isn't indexed yet at query
# time but would be a few seconds later. This overlaps consecutive polls'
# windows by that many seconds; the ACTIVITY_ANNOUNCED_PR/_ISSUE dedup maps
# (see activity_poll_pass) keep the overlap from re-announcing anything.
ACTIVITY_POLL_OVERLAP_SECS="${ACTIVITY_POLL_OVERLAP_SECS:-30}"
ACTIVITY_WAKE_PROMPT="${ACTIVITY_WAKE_PROMPT:-}"
# issue #1203 — see header comment for all three.
WATCH_OOB_MERGE_ALERT="${WATCH_OOB_MERGE_ALERT:-1}"
WATCH_OOB_MERGE_SWEEP_SECS="${WATCH_OOB_MERGE_SWEEP_SECS:-300}"
WATCH_OOB_MERGE_GRACE_SECS="${WATCH_OOB_MERGE_GRACE_SECS:-120}"
# issue #439 — see header comment for both.
WATCH_WORKTREE_SWEEP_SECS="${WATCH_WORKTREE_SWEEP_SECS:-60}"
WATCH_PENDING_BRIEF_SWEEP_SECS="${WATCH_PENDING_BRIEF_SWEEP_SECS:-300}"
# issue #536 — see header comment.
SWARM_PR_STATUS="${SWARM_PR_STATUS:-1}"
WATCH_PR_STATUS_SWEEP_SECS="${WATCH_PR_STATUS_SWEEP_SECS:-60}"
# issue #448 — see header comment.
WATCH_STRANDED_BRIEF_SWEEP_SECS="${WATCH_STRANDED_BRIEF_SWEEP_SECS:-60}"
# issue #756 — sibling-swarm dead-watcher sweep; see header comment.
WATCH_SIBLING_SWEEP_SECS="${WATCH_SIBLING_SWEEP_SECS:-300}"
WATCHER_CHECK="${WATCHER_CHECK:-$LLM_SWARM_DIR/scripts/watcher-check.sh}"
# issue #899 — CI runner health sweep; see header comment.
WATCH_RUNNER_HEALTH_SECS="${WATCH_RUNNER_HEALTH_SECS:-300}"
CI_RUNNER_HEALTH="${CI_RUNNER_HEALTH:-$LLM_SWARM_DIR/scripts/ci-runner-health.sh}"
# issue #862 — corpusminder events mirror (opt-in via CMINDER_EVENTS=1, which the
# script itself checks, so the default path costs one process start per tick).
WATCH_CMINDER_EVENTS_SECS="${WATCH_CMINDER_EVENTS_SECS:-30}"
CMINDER_EVENTS_SCRIPT="${CMINDER_EVENTS_SCRIPT:-$LLM_SWARM_DIR/scripts/cminder-events.sh}"
# issue #1087 — corpusminder wake gate (opt-in via CMINDER_WAKE_GATE=1): ring the
# coordinator only for a WAKE decision, fail open. See coord_wake_gate_verdict.
CMINDER_WAKE_GATE_SCRIPT="${CMINDER_WAKE_GATE_SCRIPT:-$LLM_SWARM_DIR/scripts/cminder-wake-gate.sh}"
CMINDER_ANSWERS_SCRIPT="${CMINDER_ANSWERS_SCRIPT:-$LLM_SWARM_DIR/scripts/cminder-answers.sh}"
# issue #622 — sidelining idle workers; see header comment.
WATCH_SIDELINE_SECS="${WATCH_SIDELINE_SECS:-1800}"
WATCH_SIDELINE_SWEEP_SECS="${WATCH_SIDELINE_SWEEP_SECS:-60}"
SIDELINE_WORKER="${SIDELINE_WORKER:-$LLM_SWARM_DIR/scripts/sideline-worker.sh}"
PROVISION_WORKER="${PROVISION_WORKER:-$LLM_SWARM_DIR/scripts/provision-worker.sh}"
WATCH_CHECK_ON_DONE="${WATCH_CHECK_ON_DONE:-1}"
CHECK_RUNNER="${CHECK_RUNNER:-}"
# shellcheck source=_coord-name.sh
. "$SCRIPT_DIR/_coord-name.sh"
SESSION_NAME="$(coord_tmux_session_name "$PROJECT_DIR")"
# issue #594 — per-window tmux status flags (📬/👀/✅/❌/💤/✋ on worker windows,
# 🔔 on the coordinator window); see scripts/_window-flags.sh for the
# flags themselves and window_flags_sweep_pass/coord_approval_flag_pass
# below for the ✋/🔔 derivation. WATCH_WINDOW_FLAGS=0 is the kill switch
# _window-flags.sh's own set/clear functions check; the sweep interval is
# this file's own concern, kept separate so a project could disable the
# sweep (e.g. to cut its small per-tick cost) while still letting the
# other direct set/clear call sites (on_outcome, pr_poll_pass,
# provision-worker.sh, requeue.sh) manage their own flags.
WATCH_WINDOW_FLAGS="${WATCH_WINDOW_FLAGS:-1}"
# Suffix the ready-and-idle 👀 flag with the PR's risk rating (👀🟢); 0 shows
# a bare 👀. See pr_risk_glyph.
WATCH_WINDOW_FLAG_RISK="${WATCH_WINDOW_FLAG_RISK:-1}"
# issue #618: seconds a worker may sit idle while still holding a claimed
# brief before its window gets 💤 (0 = off). See stall_flag_update.
WATCH_STALL_FLAG_SECS="${WATCH_STALL_FLAG_SECS:-600}"
WATCH_WINDOW_FLAGS_SWEEP_SECS="${WATCH_WINDOW_FLAGS_SWEEP_SECS:-10}"
# Seconds between run_watch_timer_loop ticks (every timer pass is gated on a tick).
# Tests shorten it (issue #823); production keeps 2.
WATCH_TIMER_TICK_SECS="${WATCH_TIMER_TICK_SECS:-2}"
# shellcheck source=_window-flags.sh
. "$SCRIPT_DIR/_window-flags.sh"
# shellcheck source=scripts/_coord-inbox-batch.sh
. "$SCRIPT_DIR/_coord-inbox-batch.sh"
# shellcheck source=scripts/_watch-pause.sh
. "$SCRIPT_DIR/_watch-pause.sh"
# shellcheck source=scripts/_coord-split.sh
. "$SCRIPT_DIR/_coord-split.sh"
. "$SCRIPT_DIR/_coord-layout.sh"
# shellcheck source=scripts/_pane-composer.sh
. "$SCRIPT_DIR/_pane-composer.sh"
# shellcheck source=_github-source.sh
. "$SCRIPT_DIR/_github-source.sh"   # issue #1210: GITHUB_SOURCE=gh|cminder read path
# shellcheck source=_conflict-brief.sh
. "$SCRIPT_DIR/_conflict-brief.sh"
# shellcheck source=_checkout-staleness.sh
. "$SCRIPT_DIR/_checkout-staleness.sh"
WATCHER_QUIET="${WATCHER_QUIET:-0}"
# issue #296 — see this file's WATCHER_STALE_CHECK header comment.
WATCHER_STALE_CHECK="${WATCHER_STALE_CHECK:-1}"
WATCHER_STALE_CHECK_SECS="${WATCHER_STALE_CHECK_SECS:-300}"
# issue #405 — see this file's WATCHER_STALE_RESPAWN header comment (near
# WATCHER_STALE_CHECK above): auto-respawn the pane on staleness instead of
# a bare self-kill that nothing ever un-does.
WATCHER_STALE_RESPAWN="${WATCHER_STALE_RESPAWN:-1}"
AUTO_COMPACT="${AUTO_COMPACT:-1}"
AUTO_COMPACT_THRESHOLD_TOKENS="${AUTO_COMPACT_THRESHOLD_TOKENS:-150000}"
# issue #296 — refuse the flat-fallback threshold above when the window
# can't be confirmed at all; see this file's AUTO_COMPACT_REQUIRE_WINDOW
# header comment.
AUTO_COMPACT_REQUIRE_WINDOW="${AUTO_COMPACT_REQUIRE_WINDOW:-1}"
# issue #273 — scale the effective threshold to the coordinator model's own
# context window (min(AUTO_COMPACT_PCT% of window, ..._CAP_TOKENS)); see
# coordinator_compact_effective_threshold() and this file's AUTO_COMPACT_PCT
# header comment for the full rationale (mirrors WORKER_COMPACT_PCT below).
AUTO_COMPACT_PCT="${AUTO_COMPACT_PCT:-75}"
AUTO_COMPACT_THRESHOLD_CAP_TOKENS="${AUTO_COMPACT_THRESHOLD_CAP_TOKENS:-250000}"
# issue #210 — periodic poll-tick trigger (see header comment). Independent
# interval and cooldown from WATCH_PR_POLL_SECS/its gate, on purpose.
AUTO_COMPACT_TICK_SECS="${AUTO_COMPACT_TICK_SECS:-60}"
AUTO_COMPACT_COOLDOWN_SECS="${AUTO_COMPACT_COOLDOWN_SECS:-900}"
# issue #717 (A2) — recycle a long coordinator session; see "Coordinator
# session recycling" above run_coord_recycle_loop. Off by default.
COORD_RECYCLE="${COORD_RECYCLE:-0}"
COORD_RECYCLE_HOURS="${COORD_RECYCLE_HOURS:-12}"
COORD_RECYCLE_MIN_GAP_SECS="${COORD_RECYCLE_MIN_GAP_SECS:-3600}"
COORD_RECYCLE_TICK_SECS="${COORD_RECYCLE_TICK_SECS:-300}"
COORD_RECYCLE_PROMPT="${COORD_RECYCLE_PROMPT:-Execute the Initial Startup Checklist.}"
COORD_RECYCLE_INJECT_TRIES="${COORD_RECYCLE_INJECT_TRIES:-3}"            # issue #934
COORD_RECYCLE_INJECT_RETRY_SECS="${COORD_RECYCLE_INJECT_RETRY_SECS:-5}"
# Matches coordinator-claude.sh's own STATUSLINE_PROBE default for its
# claude invocation — a project+role-scoped path, NOT the statusline
# script's generic per-UID default. Using the generic default here would
# mean any other interactive `claude` session on the same host (sharing
# the same UID) silently clobbers the coordinator's probe data, and this
# feature would act on the wrong session's context usage. This feature
# has no context data source other than that probe file, so if the
# statusline isn't installed at all, it's simply a no-op (see
# probe_ctx_used's staleness/missing-file handling below).
AUTO_COMPACT_PROBE="${AUTO_COMPACT_PROBE:-${STATUSLINE_PROBE:-${XDG_RUNTIME_DIR:-/tmp}/claude-statusline-$(basename "$PROJECT_DIR")-coordinator.json}}"
AUTO_COMPACT_PROBE_MAX_AGE_SECS="${AUTO_COMPACT_PROBE_MAX_AGE_SECS:-120}"
# issue #252: anchored on the "(esc to interrupt)" hint that accompanies the
# spinner line for the full duration of any in-flight turn or compaction,
# regardless of which present-tense verb Claude Code renders that cycle —
# see this file's AUTO_COMPACT_BUSY_PATTERN header comment for why this
# replaced the old spinner-verb list. Plus the Ctrl-C exit-confirm prompt (a
# bare Enter into that state would confirm an unintended exit rather than
# compact). issue #266: Claude Code 2.1.x dropped the "(esc to interrupt)"
# hint, so two more anchors (spinner token counter, queued-input marker)
# were added — see the AUTO_COMPACT_BUSY_PATTERN header comment above.
# issue #274: added a "Compacting conversation" anchor — 2.1.x renders an
# in-flight compaction with none of the turn-streaming anchors above.
AUTO_COMPACT_BUSY_PATTERN="${AUTO_COMPACT_BUSY_PATTERN:-$PANE_BUSY_PATTERN_DEFAULT}"
AUTO_COMPACT_START_TIMEOUT_SECS="${AUTO_COMPACT_START_TIMEOUT_SECS:-15}"
AUTO_COMPACT_FINISH_TIMEOUT_SECS="${AUTO_COMPACT_FINISH_TIMEOUT_SECS:-300}"
AUTO_COMPACT_VERIFY_TIMEOUT_SECS="${AUTO_COMPACT_VERIFY_TIMEOUT_SECS:-30}"
AUTO_COMPACT_POLL_SECS="${AUTO_COMPACT_POLL_SECS:-2}"
# issue #226 — worker-side generalization of the above. No probe/staleness
# knobs here: worker context comes from parsing the rendered statusline
# straight out of capture-pane (see worker_pane_ctx_used()), not a probe
# file, so there's nothing to go stale.
WORKER_AUTO_COMPACT="${WORKER_AUTO_COMPACT:-1}"
# issue #259 — scale the effective threshold to the worker model's own
# context window (min(WORKER_COMPACT_PCT% of window, ..._CAP_TOKENS)); see
# worker_compact_effective_threshold() and this file's WORKER_AUTO_COMPACT
# header comment for the full rationale and the wrap-up gap-preservation math.
WORKER_COMPACT_PCT="${WORKER_COMPACT_PCT:-75}"
WORKER_COMPACT_THRESHOLD_CAP_TOKENS="${WORKER_COMPACT_THRESHOLD_CAP_TOKENS:-250000}"
WORKER_COMPACT_THRESHOLD_TOKENS="${WORKER_COMPACT_THRESHOLD_TOKENS:-150000}"
# issue #296 — worker-side twin of AUTO_COMPACT_REQUIRE_WINDOW; see this
# file's WORKER_COMPACT_REQUIRE_WINDOW header comment.
WORKER_COMPACT_REQUIRE_WINDOW="${WORKER_COMPACT_REQUIRE_WINDOW:-1}"
WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS="${WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS:-300000}"
# issue #252/#266/#274: same anchors as AUTO_COMPACT_BUSY_PATTERN above — keep in sync.
WORKER_COMPACT_BUSY_PATTERN="${WORKER_COMPACT_BUSY_PATTERN:-$PANE_BUSY_PATTERN_DEFAULT}"
WORKER_COMPACT_START_TIMEOUT_SECS="${WORKER_COMPACT_START_TIMEOUT_SECS:-15}"
WORKER_COMPACT_FINISH_TIMEOUT_SECS="${WORKER_COMPACT_FINISH_TIMEOUT_SECS:-300}"
WORKER_COMPACT_VERIFY_TIMEOUT_SECS="${WORKER_COMPACT_VERIFY_TIMEOUT_SECS:-30}"
WORKER_COMPACT_POLL_SECS="${WORKER_COMPACT_POLL_SECS:-2}"
WORKER_COMPACT_SCAN_SECS="${WORKER_COMPACT_SCAN_SECS:-30}"
WORKER_COMPACT_NUDGE_PROMPT="${WORKER_COMPACT_NUDGE_PROMPT:-Continue your task from where you left off.}"
# issue #252 — per-window backoff after a failed (timeout/ineffective)
# injection attempt; see this file's WORKER_AUTO_COMPACT header comment.
WORKER_COMPACT_BACKOFF_SECS="${WORKER_COMPACT_BACKOFF_SECS:-600}"
WORKER_COMPACT_MAX_FAILURES="${WORKER_COMPACT_MAX_FAILURES:-3}"
# issue #313 — parked-brief delivery: a follow-up brief dropped by
# requeue.sh into a worker's inbox/ never reaches it if that worker's
# interactive agent session is idle at rest rather than back at
# worker-listener.sh's own bash loop (dispatch_agent is blocked on the
# still-running `claude` process, so claim_next_task never runs again).
# Same background sweep as WORKER_AUTO_COMPACT above; see
# maybe_worker_deliver_brief()'s header comment for the full design and
# worker_compact_pass()'s header comment for why this shares that loop.
WORKER_AUTO_DELIVER="${WORKER_AUTO_DELIVER:-1}"
WORKER_DELIVER_POLL_SECS="${WORKER_DELIVER_POLL_SECS:-2}"
WORKER_DELIVER_END_TIMEOUT_SECS="${WORKER_DELIVER_END_TIMEOUT_SECS:-15}"
# issue #1145: extended wait once claude has exited but the listener is still busy (check/outcome).
WORKER_DELIVER_LISTENER_WAIT_SECS="${WORKER_DELIVER_LISTENER_WAIT_SECS:-900}"
# issue #1301: once the listener has been seen busy (acceptance check, outcome
# write, check-retry session), the end of "busy" opens this grace window before
# a timeout can fire: its check-claim dir vanishes a moment before
# claim_next_task moves the brief. New knob; the other WORKER_DELIVER_* defaults
# are unchanged.
WORKER_DELIVER_BUSY_GRACE_SECS="${WORKER_DELIVER_BUSY_GRACE_SECS:-15}"
WORKER_DELIVER_BACKOFF_SECS="${WORKER_DELIVER_BACKOFF_SECS:-600}"
WORKER_DELIVER_MAX_FAILURES="${WORKER_DELIVER_MAX_FAILURES:-3}"
# issue #941: failed /quit attempts before hard-restarting a clean, finished worker.
WORKER_DELIVER_HARD_RESTART_AFTER="${WORKER_DELIVER_HARD_RESTART_AFTER:-1}"
# issue #436 — see this file's WORKER_DELIVER_COMPOSER_STALL_THRESHOLD header
# comment above (near COMPACT_COMPOSER_CHROME_PATTERN's) for the gap this
# closes: reason=composer_not_clear skips never touch WORKER_DELIVER_
# BACKOFF_SECS/MAX_FAILURES above at all, so they need their own counter.
WORKER_DELIVER_COMPOSER_STALL_THRESHOLD="${WORKER_DELIVER_COMPOSER_STALL_THRESHOLD:-20}"
# issue #559 — a window whose pane reads "shell" (worker-listener.sh's own
# idle bash loop, issue #43) is normally self-healing: poll_for_brief
# touches a sentinel within ~2s of a brief landing, and the NEXT drawn
# bash prompt's PROMPT_COMMAND claims it. But that redraw only happens on
# an actual keypress/command in the pane — a session that parks there
# fully unattended (no human, nothing else touching that pane) never gets
# a redraw, so the self-heal never fires and maybe_worker_deliver_brief
# previously skipped "shell" windows unconditionally (see its own header
# comment) with no escalation at all: a SAMlytics brief sat in inbox/ for
# ~12h with zero worker.deliver.* events. This script deliberately never
# sends a keystroke into that shell (an idle bash prompt can hold a
# human's unsubmitted, unverifiable command line — unlike the composer-
# clear checks above, there is no reliable content-based way to confirm
# the line is genuinely empty), so it only escalates, same shape as
# WORKER_DELIVER_COMPOSER_STALL_THRESHOLD: this many consecutive sweeps
# with the SAME brief still pending while "shell" before worker_deliver_
# record_shell_stall logs one worker.deliver.shell_stall and writes a
# coord-inbox stall item. At the shared WORKER_COMPACT_SCAN_SECS cadence
# (default 30s) the default below bounds the stall to ~10 minutes.
WORKER_DELIVER_SHELL_STALL_THRESHOLD="${WORKER_DELIVER_SHELL_STALL_THRESHOLD:-20}"
# issue #601 — reason=task_not_terminal is the one worker.deliver.skip
# reason that, like composer_not_clear and shell above, never touches
# WORKER_DELIVER_BACKOFF_SECS/MAX_FAILURES (no /quit is ever attempted) and
# so never escalates on its own: the corpusminder-spring iss-1175 stall ran
# every WORKER_COMPACT_SCAN_SECS sweep for ~5.5h with nothing surfacing it.
# Same shape as the two STALL_THRESHOLDs above: this many consecutive
# sweeps with the SAME brief still pending and worker_current_task_terminal()
# still refusing before worker_deliver_record_terminal_stall logs one
# worker.deliver.terminal_stalled and writes a coord-inbox stall item.
WORKER_DELIVER_TERMINAL_STALL_THRESHOLD="${WORKER_DELIVER_TERMINAL_STALL_THRESHOLD:-20}"
# issue #871 — a brief held by reason=pane_busy for this many SECONDS (same
# brief, task already terminal) escalates once to the coord-inbox. Time-based,
# not sweep-counted, because the busy gate sits before the sweep-counted gates.
WORKER_DELIVER_BUSY_STALL_SECS="${WORKER_DELIVER_BUSY_STALL_SECS:-900}"
# issue #600 — once WORKER_DELIVER_GAVE_UP[$issue]=1 (3 consecutive /quit
# timeouts), maybe_worker_deliver_brief's give-up gate returns before
# logging even a worker.deliver.skip, so the one-time worker.deliver.
# giving_up WARNING is the ONLY record unless/until a late success resets
# it (issue #600's main fix, worker_deliver_detect_claim). Same shape as the
# three STALL_THRESHOLDs above: this many consecutive sweeps hitting that
# gate with the SAME brief still pending before worker_deliver_record_
# gave_up_stall logs one worker.deliver.gave_up_stalled and writes a
# coord-inbox stall item — a safety net for a genuinely dead session that
# never gets a late success, so the one-time WARNING going unnoticed
# doesn't leave the window stuck silently for hours (issue #600's own
# incidents: several hours to over a day).
WORKER_DELIVER_GAVE_UP_STALL_THRESHOLD="${WORKER_DELIVER_GAVE_UP_STALL_THRESHOLD:-20}"
# issue #659 — at the give-up gate, a worker whose worktree is clean (nothing
# uncommitted, nothing unpushed) is hard-restarted (kill window + container,
# provision-worker.sh --wake) instead of only escalating: an idle session with
# an active /loop wakeup or attached background agents ignores /quit forever.
# 0 = escalate only (the pre-#659 behavior). A dirty worktree always escalates.
WORKER_DELIVER_HARD_RESTART="${WORKER_DELIVER_HARD_RESTART:-1}"
# issue #265 — shared between the coordinator and per-window retraction
# paths; see this file's COMPACT_QUEUED_MARKER_PATTERN header comment above.
COMPACT_QUEUED_MARKER_PATTERN="${COMPACT_QUEUED_MARKER_PATTERN:-Press up to edit queued messages}"
# issue #290: bumped from 3 to 12 — the composer holds "/compact " (9 chars,
# including the autocomplete menu's trailing space) when a phase=start
# timeout fires, and 3 backspaces reliably left a "/compa" ghost behind (see
# COMPACT_QUEUED_MARKER_PATTERN's header comment above for the full incident
# this fixes). 12 covers the full 9 with margin for a stray extra char.
COMPACT_RETRACT_BACKSPACES="${COMPACT_RETRACT_BACKSPACES:-12}"
# issue #290 — shared settle delay used by the injection-submit path
# (maybe_auto_compact/maybe_worker_compact): once between paste-buffer and
# the submitting Enter, and again before checking whether it landed. See
# maybe_auto_compact's injection comment for the autocomplete-menu race
# this closes.
COMPACT_SUBMIT_SETTLE_SECS="${COMPACT_SUBMIT_SETTLE_SECS:-1}"
# issue #292 — see this file's COMPACT_REPLAY_PATTERN header comment above.
COMPACT_REPLAY_PATTERN="${COMPACT_REPLAY_PATTERN:-Not enough messages to compact\.}"
# issue #292 self-review: minimum finish-phase duration (the same "waited"
# a coord.compact.done/worker.compact.done event reports) required before a
# detected replay is trusted as "a real compaction ran, then got harmlessly
# replayed" rather than "the injected /compact was itself rejected
# outright, and never compacted at all" — both produce IDENTICAL pane text
# and an identical brief busy-then-idle transition, so text alone can't
# tell them apart. A genuine compaction necessarily invokes the model to
# summarize the conversation (several seconds minimum); an outright
# rejection is a local CLI-side check with no model call, resolving in a
# small fraction of a second. Below this floor, a detected replay is
# ignored entirely and falls through to the normal ineffective/verify_skip
# path — deliberately NOT logged as a distinct "rejected outright" event,
# so it still counts as a failure (worker_compact_record_failure) via the
# same ineffective path a plain unchanged-context compaction would.
COMPACT_REPLAY_MIN_REAL_SECS="${COMPACT_REPLAY_MIN_REAL_SECS:-5}"
# issue #436 — see this file's COMPACT_COMPOSER_CHROME_PATTERN header comment
# above for the full incident (corpusminder-spring, 2026-09-18/19: a
# 1,812-skip/~14h composer_not_clear stall against a pane whose composer was
# genuinely empty). Same catalog docs/tmux-as-channel.md §1d and capture-
# worker.sh's tag_chrome already recognize: the "※ recap:" summary line, the
# spinner's past/present-tense verb residue (the SAME fixed list check-
# stuck-workers.sh's detect_state()/capture-worker.sh's tag_chrome use —
# deliberately NOT the "(esc to interrupt)"-anchored AUTO_COMPACT_BUSY_
# PATTERN/WORKER_COMPACT_BUSY_PATTERN, which answers "is a turn actively
# running", a different question from "is this line something a human
# typed"), and the "/clear to save Nk tokens" hint that can render as its
# own pane line once terminal width or a longer token count wraps it off
# the "ctx: N/M (P%)" line compact_last_pane_line's own exclusion already
# drops whole.
#
# Independent-review finding (issue #436): the past/present-tense verb list
# (Considering…/Sautéed for/.../Crunched for) was originally an UNANCHORED
# substring match, same as bare "✻"/"✶" — so a genuine human draft that
# happened to contain one of those phrases ("❯ I baked for hours on this
# bug, need a second pair of eyes") would read as chrome, get dropped by
# compact_last_pane_line, and make an occupied composer look clear —
# exactly the false-clear direction issue #436 exists to close, just
# triggered by draft text instead of scrollback residue. Every real
# rendering of this chrome (verified against Test 10's fixtures below and
# the live corpusminder-spring capture) puts the spinner glyph at the very
# start of its OWN pane line, never sharing a line with composer content
# (which is prefixed by "❯"/other box-drawing chars, not the glyph) — so
# anchoring the verb group behind "^[[:space:]]*(✻|✶)" keeps every genuine
# chrome shape matched while a human line (always ❯-prefixed at this point
# in the pipeline, since the leading-prompt-char strip happens AFTER this
# filter) can no longer match on phrase content alone. The verb group
# itself stays optional so a bare glyph-only line (no verb text captured,
# e.g. if only the glyph survived truncation) still matches, same as
# before.
#
# Self-caught bug while implementing the above: the glyph alternation MUST
# be a group "(✻|✶)", never a bracket class "[✻✶]". grep runs under
# LC_ALL=C throughout this function (multi-byte-unsafe on purpose, per
# compact_last_pane_line's own header comment), and under the C locale a
# bracket expression matches byte-by-byte, not character-by-character — the
# 3-byte UTF-8 encodings of ✻ (E2 9C BB) and ✶ (E2 9C B6) share their
# leading byte (E2) with the composer's own "❯" prompt glyph (E2 9D AF), so
# "[✻✶]" anchored at line start matched a genuinely empty "❯ " composer
# line too (byte E2 alone satisfied the class), making an OCCUPIED-looking
# composer line vanish and misreading a real draft as clear — caught by
# this PR's own Test 6 regression (a bare "❯ " composer line was being
# dropped instead of surviving to sed's prompt-char strip). "(✻|✶)" as a
# literal alternation matches the full 3-byte sequence in order like any
# other literal text, which is safe under LC_ALL=C the same way the
# pattern's other literal strings (e.g. "Baked for") already are.
# Claude Code's mode footer, under the composer. It carries "(shift+tab to
# cycle)" only while nothing runs in the background; with background shells
# or agents it reads "⏵⏵ bypass permissions on · 2 shells · ← 3 agents"
# (captured live on corpusminder-spring, 2026-10-27), and in default mode
# it is the counts alone. Matched by the leading mode glyph (⏵⏵ bypass /
# accept edits, ⏸ plan) or by a line made only of those counts. Literal
# alternation, not a bracket class, for the multi-byte glyphs (LC_ALL=C).

case "$WATCHER_AUTOCLOSE_MODE" in
    merged)    AUTOCLOSE_PR_FLAG="--merged-only" ;;
    finalized) AUTOCLOSE_PR_FLAG="--pr-finalized" ;;
    *)
        echo "ERROR: WATCHER_AUTOCLOSE_MODE must be 'merged' or 'finalized' (got: $WATCHER_AUTOCLOSE_MODE)" >&2
        exit 1
        ;;
esac
# A zero tick (0, 0.0, 0.00) would spin the timer loop with no pause: fall back to the default.
if ! [[ "$WATCH_TIMER_TICK_SECS" =~ ^[0-9]+(\.[0-9]+)?$ ]] || ! awk -v v="$WATCH_TIMER_TICK_SECS" 'BEGIN { exit !(v + 0 > 0) }'; then
    echo "WARN: WATCH_TIMER_TICK_SECS must be a positive number (got: $WATCH_TIMER_TICK_SECS); using default 2" >&2
    WATCH_TIMER_TICK_SECS=2
fi
if ! [[ "$WATCH_PR_POLL_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_PR_POLL_SECS must be a non-negative integer (got: $WATCH_PR_POLL_SECS)" >&2
    exit 1
fi
if ! [[ "$WATCH_ORPHAN_SWEEP_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_ORPHAN_SWEEP_SECS must be a non-negative integer (got: $WATCH_ORPHAN_SWEEP_SECS)" >&2
    exit 1
fi
if ! [[ "$WATCH_STALE_CHECKOUT_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_STALE_CHECKOUT_SECS must be a non-negative integer (got: $WATCH_STALE_CHECKOUT_SECS)" >&2
    exit 2
fi
if ! [[ "$WATCH_READY_SWEEP_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_READY_SWEEP_SECS must be a non-negative integer (got: $WATCH_READY_SWEEP_SECS)" >&2
    exit 1
fi
if ! [[ "$WATCH_BG_VIOLATION_SWEEP_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_BG_VIOLATION_SWEEP_SECS must be a non-negative integer (got: $WATCH_BG_VIOLATION_SWEEP_SECS)" >&2
    exit 1
fi
if ! [[ "$WATCH_TIMEOUT_RETRY_SWEEP_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_TIMEOUT_RETRY_SWEEP_SECS must be a non-negative integer (got: $WATCH_TIMEOUT_RETRY_SWEEP_SECS)" >&2
    exit 1
fi
if ! [[ "$WATCH_TIMEOUT_RETRY_MIN_COUNT" =~ ^[0-9]+$ ]] || [ "$WATCH_TIMEOUT_RETRY_MIN_COUNT" -lt 1 ]; then
    echo "ERROR: WATCH_TIMEOUT_RETRY_MIN_COUNT must be a positive integer (got: $WATCH_TIMEOUT_RETRY_MIN_COUNT)" >&2
    exit 1
fi
if ! [[ "$WATCH_ACTIVITY_POLL_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_ACTIVITY_POLL_SECS must be a non-negative integer (got: $WATCH_ACTIVITY_POLL_SECS)" >&2
    exit 1
fi
if ! [[ "$ACTIVITY_POLL_OVERLAP_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: ACTIVITY_POLL_OVERLAP_SECS must be a non-negative integer (got: $ACTIVITY_POLL_OVERLAP_SECS)" >&2
    exit 1
fi
if ! [[ "$WATCH_WORKTREE_SWEEP_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_WORKTREE_SWEEP_SECS must be a non-negative integer (got: $WATCH_WORKTREE_SWEEP_SECS)" >&2
    exit 1
fi
if ! [[ "$WATCH_PR_STATUS_SWEEP_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_PR_STATUS_SWEEP_SECS must be a non-negative integer (got: $WATCH_PR_STATUS_SWEEP_SECS)" >&2
    exit 1
fi
if ! [[ "$WATCH_PENDING_BRIEF_SWEEP_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_PENDING_BRIEF_SWEEP_SECS must be a non-negative integer (got: $WATCH_PENDING_BRIEF_SWEEP_SECS)" >&2
    exit 1
fi
if ! [[ "$WATCH_CMINDER_EVENTS_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_CMINDER_EVENTS_SECS must be a non-negative integer (got: $WATCH_CMINDER_EVENTS_SECS)" >&2
    exit 1
fi
if ! [[ "$WATCH_RUNNER_HEALTH_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_RUNNER_HEALTH_SECS must be a non-negative integer (got: $WATCH_RUNNER_HEALTH_SECS)" >&2
    exit 1
fi
if ! [[ "$WATCH_SIBLING_SWEEP_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_SIBLING_SWEEP_SECS must be a non-negative integer (got: $WATCH_SIBLING_SWEEP_SECS)" >&2
    exit 1
fi
if ! [[ "$WATCH_STRANDED_BRIEF_SWEEP_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WATCH_STRANDED_BRIEF_SWEEP_SECS must be a non-negative integer (got: $WATCH_STRANDED_BRIEF_SWEEP_SECS)" >&2
    exit 1
fi
for _var in AUTO_COMPACT_THRESHOLD_TOKENS AUTO_COMPACT_PROBE_MAX_AGE_SECS \
            AUTO_COMPACT_START_TIMEOUT_SECS AUTO_COMPACT_FINISH_TIMEOUT_SECS \
            AUTO_COMPACT_VERIFY_TIMEOUT_SECS AUTO_COMPACT_TICK_SECS AUTO_COMPACT_COOLDOWN_SECS \
            AUTO_COMPACT_PCT AUTO_COMPACT_THRESHOLD_CAP_TOKENS \
            WORKER_COMPACT_PCT WORKER_COMPACT_THRESHOLD_CAP_TOKENS \
            WORKER_COMPACT_THRESHOLD_TOKENS WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS \
            WORKER_COMPACT_START_TIMEOUT_SECS WORKER_COMPACT_FINISH_TIMEOUT_SECS \
            WORKER_COMPACT_VERIFY_TIMEOUT_SECS WORKER_COMPACT_SCAN_SECS \
            WORKER_COMPACT_BACKOFF_SECS WORKER_COMPACT_MAX_FAILURES \
            COMPACT_RETRACT_BACKSPACES COMPACT_SUBMIT_SETTLE_SECS \
            WATCHER_STALE_CHECK_SECS; do
    if ! [[ "${!_var}" =~ ^[0-9]+$ ]]; then
        echo "ERROR: $_var must be a non-negative integer (got: ${!_var})" >&2
        exit 1
    fi
done
if ! [[ "$AUTO_COMPACT_POLL_SECS" =~ ^[0-9]+$ ]] || [ "$AUTO_COMPACT_POLL_SECS" -lt 1 ]; then
    echo "ERROR: AUTO_COMPACT_POLL_SECS must be a positive integer (got: $AUTO_COMPACT_POLL_SECS)" >&2
    exit 1
fi
if ! [[ "$WORKER_COMPACT_POLL_SECS" =~ ^[0-9]+$ ]] || [ "$WORKER_COMPACT_POLL_SECS" -lt 1 ]; then
    echo "ERROR: WORKER_COMPACT_POLL_SECS must be a positive integer (got: $WORKER_COMPACT_POLL_SECS)" >&2
    exit 1
fi
unset _var

# jq is optional throughout this codebase (see worker-listener.sh's
# append_eval_log). status_poll_pass/maybe_run_check parse status-file JSON
# with it; under `set -e`, an unguarded `var=$(jq ...)` with jq missing
# would silently kill the background timer loop's subshell. Guard instead
# of hard-requiring it — the PR-open backstop degrades gracefully to a
# synthetic per-issue claim key, and the status-file fast path just no-ops.
HAVE_JQ=0
command -v jq >/dev/null 2>&1 && HAVE_JQ=1

# Append-only structured event log. Every observable event (start, outcome,
# wake, sweep, cap-refusal) gets a single line so `tail -F` gives live status.
EVENTS_LOG="$PROJECT_DIR/.swarm/events.log"
mkdir -p "$(dirname "$EVENTS_LOG")" 2>/dev/null || true

# issue #1201: one watcher per PROJECT_DIR, whichever runner checkout it runs
# from. llm-start.sh's pane scan matches the watcher's script path, so a
# watcher from llm-swarm-runner-agy and one from llm-swarm-runner both
# started on the same project and double-fired wakes. The pidfile lives in the
# project, so it is shared across checkouts. A pid only counts as a holder
# while it is alive AND its cmdline still names coordinator-watch (pid reuse),
# and the check-and-claim runs under a short flock so two simultaneous starts
# cannot both win. No fd is held afterwards, so background children cannot
# keep the claim alive past the watcher. ONCE=1 (one-shot sweeps/tests) and
# WATCH_SINGLETON=0 skip it.
if [ "$ONCE" != "1" ] && [ "${WATCH_SINGLETON:-1}" = "1" ] && command -v flock >/dev/null 2>&1; then
    WATCH_SINGLETON_FILE="$PROJECT_DIR/.swarm/coord-watch.pid"
    # A restart (#296 self-kill respawn) can start while the old watcher is still
    # shutting down (tmux respawn-pane -k, then the old process group is killed):
# retry for WATCH_SINGLETON_WAIT_SECS (default 30s, far longer than that
# shutdown) before giving up. A holder that stays alive still ends in exit 3.
    _single_try=0
    while :; do
    set +e
    (
        flock -x 9
        holder="$(cut -d' ' -f1 "$WATCH_SINGLETON_FILE" 2>/dev/null || true)"
        holder_cmd=""
        [ -n "$holder" ] && [ "$holder" != "$$" ] && kill -0 "$holder" 2>/dev/null \
            && holder_cmd="$(tr '\0' ' ' <"/proc/$holder/cmdline" 2>/dev/null || true)"
        if [[ "$holder_cmd" == *coordinator-watch* ]]; then
            [ "$_single_try" -ge "${WATCH_SINGLETON_WAIT_SECS:-30}" ] && \
            echo "coordinator-watch: another watcher (pid $holder, $(cut -s -d' ' -f2- "$WATCH_SINGLETON_FILE" 2>/dev/null)) already runs for $PROJECT_DIR; exiting (issue #1201)" >&2
            exit 3
        fi
        echo "$$ $SCRIPT_DIR" >"$WATCH_SINGLETON_FILE"
    ) 9>>"$WATCH_SINGLETON_FILE.guard"
    _single_rc=$?
    set -e
    [ "$_single_rc" = "0" ] && break
    if [ "$_single_rc" = "3" ] && [ "$_single_try" -lt "${WATCH_SINGLETON_WAIT_SECS:-30}" ]; then
        _single_try=$((_single_try + 1)); sleep 1; continue
    fi
    exit "$_single_rc"
    done
fi

# issue #210: maybe_auto_compact is now reachable from two separate OS
# processes (the wake path in the main watcher process, and the poll-tick
# path in run_auto_compact_poll_loop's own background process) — this lock
# serializes them. See maybe_auto_compact's header comment for why.
AUTO_COMPACT_LOCK="$PROJECT_DIR/.swarm/coord-compact.lock"
COORD_RECYCLE_STATE="$PROJECT_DIR/.swarm/coord-recycle-at"   # epoch of the last recycle (issue #717)
# issue #392: same problem, one level up. Before this feature, every
# NON_INTERACTIVE=1 "$LLM_START" wake call (on_outcome, on_message) ran
# from the single main watcher process, so llm-start.sh's reprompt_inject —
# which pastes through one FIXED, unlocked tmux buffer name
# (llm-coord-reprompt) — was implicitly serialized: nothing could call it
# twice at once. on_activity (activity_poll_pass, run from
# run_watch_timer_loop's own background subshell — a genuinely separate OS
# process) breaks that invariant: a concurrent on_outcome/on_message wake
# from the main process and an on_activity wake from the timer subshell
# could both touch that buffer within the same tmux load-buffer -> paste-
# buffer window, corrupting whichever one pastes second (self-review
# finding on this issue's own PR — the coordinator-claude.sh live-REPL
# reprompt path llm-start.sh:685-690 funnels every caller through).
# on_outcome/on_message/on_activity all flock this around their own
# llm-start.sh call so at most one is ever in flight — see each function's
# call site.
COORD_WAKE_LOCK="$PROJECT_DIR/.swarm/coord-wake.lock"
# issue #392 self-review: before this feature, the main watcher process
# never waited on any lock before its own wake calls — a bounded `flock -w`
# (not an unbounded blocking flock) keeps a wedged llm-start.sh call in
# run_watch_timer_loop's background subshell from being able to freeze
# on_outcome/on_message's wake pipeline in the main process indefinitely.
# llm-start.sh's own live-REPL reprompt path settles/retries on the order of
# a few seconds (COMPACT_SUBMIT_SETTLE_SECS-scaled); 60s is generous
# headroom above that, not a tuned worst case, since a real wedge here means
# something is already badly wrong (dead tmux server, full disk) and this
# is a last-resort escape hatch, not a normal-path timing budget.
COORD_WAKE_LOCK_TIMEOUT_SECS="${COORD_WAKE_LOCK_TIMEOUT_SECS:-60}"
# issue #765 (ADR 0006): COORD_MODE=split replaces the typed doorbell with a short
# non-interactive work run started by scripts/coord-work-run.sh. Default
# "resident" is the unchanged typed-wake behaviour. In split mode the typed
# doorbell, the pane gates (human present / composer dirty / pane busy), the
# retry passes and coordinator auto-compact do not run: nothing is typed into
# a pane. COORD_SPLIT_TICK_SECS is how often the batch window is rechecked.
# The mode has one source, <project>/.swarm/.env (issue #767), read fresh by
# coord_mode each time it matters; there is no COORD_MODE variable here, and the
# caller's env is ignored. Only a bad value is rejected at startup.
case "$(coord_mode_raw "$PROJECT_DIR")" in
    ""|resident|split) ;;
    *) echo "ERROR: COORD_MODE must be resident or split (got: $(coord_mode_raw "$PROJECT_DIR") in $PROJECT_DIR/.swarm/.env)" >&2; exit 1 ;;
esac
COORD_WORK_RUN="${COORD_WORK_RUN:-$SCRIPT_DIR/coord-work-run.sh}"
COORD_WORK_RUN_DIR="$PROJECT_DIR/.swarm/work-run"
COORD_WORK_RUN_LOCK="$PROJECT_DIR/.swarm/work-run.lock"
COORD_SPLIT_TICK_SECS="${COORD_SPLIT_TICK_SECS:-5}"
if ! [[ "$COORD_SPLIT_TICK_SECS" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: COORD_SPLIT_TICK_SECS must be a positive integer (got: $COORD_SPLIT_TICK_SECS)" >&2
    exit 1
fi
# A run that fails (timeout, crash, over budget) is retried for the inbox items
# it never handled, no sooner than COORD_WORK_RUN_RETRY_SECS after its start and
# at most COORD_WORK_RUN_MAX_RETRIES times in a row.
COORD_WORK_RUN_RETRY_SECS="${COORD_WORK_RUN_RETRY_SECS:-300}"
COORD_WORK_RUN_MAX_RETRIES="${COORD_WORK_RUN_MAX_RETRIES:-3}"
for _v in COORD_WORK_RUN_RETRY_SECS COORD_WORK_RUN_MAX_RETRIES; do
    if ! [[ "${!_v}" =~ ^[0-9]+$ ]]; then
        echo "ERROR: $_v must be a non-negative integer (got: ${!_v})" >&2
        exit 1
    fi
done
COORD_SPLIT_RUN_PID=""
COORD_SPLIT_LOCK_FD=""
SPLIT_TRIGGER="" SPLIT_SINCE=""
SPLIT_LOOP_PID=""
if ! [[ "$COORD_WAKE_LOCK_TIMEOUT_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: COORD_WAKE_LOCK_TIMEOUT_SECS must be a non-negative integer (got: $COORD_WAKE_LOCK_TIMEOUT_SECS)" >&2
    exit 1
fi

# issue #422 (#366 part B): llm-start.sh's reprompt_inject now defers
# (exit 3, see its header comment) rather than pastes when the coordinator
# composer holds an unsubmitted human draft, instead of blindly pasting
# over it. A deferred wake must not be dropped — coord_wake_set_pending/
# coord_wake_retry_pass (below on_activity) persist it here as a FILE, not
# a plain global: on_outcome/on_message run in the main watcher process,
# but the retry pass runs from run_watch_timer_loop's own background
# subshell (a genuinely separate OS process — same cross-process
# constraint COORD_WAKE_LOCK exists for, see its header comment above),
# and an in-memory global written in one process is invisible in the
# other. COORD_WAKE_PENDING_FILE's own mtime doubles as "since when has
# this been deferred" (mtime_epoch, defined below) rather than embedding a
# timestamp in the file — the file's content is the prompt text verbatim,
# which could otherwise collide with any timestamp-parsing convention.
# COORD_WAKE_PENDING_WARNED_FILE's mtime is "when did we last emit the
# bounded-deferral WARN" (its own file so touch(1) doesn't disturb the
# prompt file's mtime). Reads/writes to both are flocked under
# COORD_WAKE_LOCK — the same lock already serializing every process's
# llm-start.sh call — rather than a dedicated lock, since the two classes
# of access never need to be ordered against each other independently.
COORD_WAKE_PENDING_FILE="$PROJECT_DIR/.swarm/coord-wake-pending.prompt"
COORD_WAKE_PENDING_WARNED_FILE="$PROJECT_DIR/.swarm/coord-wake-pending.warned"

# COORD_WAKE_RETRY_SECS (issue #422): how often run_watch_timer_loop
# retries a deferred wake (coord_wake_retry_pass), same gate-inside-the-
# tighter-loop shape as WATCH_PR_POLL_SECS/WATCH_ACTIVITY_POLL_SECS. 0
# disables retrying — a deferred wake then simply stays deferred until the
# next value change, which is never what you want outside a test; not
# validated against 0 the way AUTO_COMPACT_POLL_SECS is against <1,
# because "off" is a legitimate (if unusual) choice here, unlike a poll
# tick that would otherwise busy-loop.
COORD_WAKE_RETRY_SECS="${COORD_WAKE_RETRY_SECS:-15}"
if ! [[ "$COORD_WAKE_RETRY_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: COORD_WAKE_RETRY_SECS must be a non-negative integer (got: $COORD_WAKE_RETRY_SECS)" >&2
    exit 1
fi

# COORD_WAKE_DEFER_WARN_SECS (issue #422): once a wake has stayed deferred
# this long, coord_wake_retry_pass logs one loud WARN (repeated every
# further COORD_WAKE_DEFER_WARN_SECS, not every retry tick) instead of
# retrying silently forever. This is the bound the issue's own constraint
# calls for: reprompt_composer_dirty has a known false-positive risk (any
# TUI chrome it doesn't yet recognise reads as a draft — most recently the
# background-task footer, 2026-10-27; see that function's header comment in
# llm-start.sh), so an operator needs a visible signal if a wake is stuck
# behind a misread rather than a real draft — the retry itself never gives
# up (the wake must not be dropped), only the SILENCE around it is bounded.
COORD_WAKE_DEFER_WARN_SECS="${COORD_WAKE_DEFER_WARN_SECS:-300}"
if ! [[ "$COORD_WAKE_DEFER_WARN_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: COORD_WAKE_DEFER_WARN_SECS must be a non-negative integer (got: $COORD_WAKE_DEFER_WARN_SECS)" >&2
    exit 1
fi

# COMPOSER_DIRTY_ALERT_SECS (issue #973): the WARN above only reaches the
# watcher pane, which nobody reads — fand-etl sat 14h behind an unsent draft
# with 4,685 retries and no one told. Once a dirty composer has held wakes
# this long, coord_composer_blocked_note_dirty emits one coord.wake.blocked
# state=start event and files a needs-you item naming the project and the
# hold time; whatever finally clears the pending wake (delivery, the
# operator submitting it, an empty inbox) emits state=clear and closes the
# item. 0 disables. Skipping a dirty composer stays right (typing over the
# operator's text is worse); this only makes the skip visible.
COMPOSER_DIRTY_ALERT_SECS="${COMPOSER_DIRTY_ALERT_SECS:-900}"
if ! [[ "$COMPOSER_DIRTY_ALERT_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: COMPOSER_DIRTY_ALERT_SECS must be a non-negative integer (got: $COMPOSER_DIRTY_ALERT_SECS)" >&2
    exit 1
fi
# COMPOSER_DIRTY_BACKOFF_SECS (issue #973): once that alert has fired, the
# dirty-composer retry runs this often instead of every COORD_WAKE_RETRY_SECS
# (a stuck draft was retried every ~10-15s for 14h). Only ever slows the
# retry; 0 keeps the normal cadence.
COMPOSER_DIRTY_BACKOFF_SECS="${COMPOSER_DIRTY_BACKOFF_SECS:-120}"
if ! [[ "$COMPOSER_DIRTY_BACKOFF_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: COMPOSER_DIRTY_BACKOFF_SECS must be a non-negative integer (got: $COMPOSER_DIRTY_BACKOFF_SECS)" >&2
    exit 1
fi
# Episode state: line 1 "since=<epoch of the first dirty-composer retry>",
# then "alerted=<epoch>" and "label=<needs-you label>" once the alert fired.
COORD_WAKE_BLOCKED_FILE="$PROJECT_DIR/.swarm/coord-wake-blocked"

# --- issue #430: coordinator inbox + busy-pane doorbell deferral ----------
#
# COORD_INBOX_DIR mirrors the worker outbox pattern (mktemp+mv, processed/
# archive subdir) one level up: every wake source (on_outcome, on_message,
# on_activity) writes its full payload here BEFORE the doorbell is even
# considered, so a deferred or failed doorbell paste never loses content —
# only the nudge to go look is at risk, and that nudge is now a cheap,
# regenerable one-liner (coord_inbox_nudge_text), not the payload itself.
COORD_INBOX_DIR="$PROJECT_DIR/.swarm/coord-inbox"
COORD_INBOX_PROCESSED_DIR="$COORD_INBOX_DIR/processed"
# COORD_INBOX_SELF_DIR (issue #461): a per-file ".self" marker meaning "a
# wake decision has already been made for this exact filename" — one made
# either by coord_inbox_write() right as it writes the file (on_outcome/
# on_message/on_activity/the sweeps already run their own debounce/
# hold-gate/wake decision immediately after writing), or by on_inbox_drop
# itself the first time it sees a file nothing else decided for (a note
# dropped directly into COORD_INBOX_DIR by something other than this
# watcher — the actual gap this issue closes). Either way the marker stops
# a later re-scan (run_poll's dispatch_inbox_drops re-lists every
# unarchived note on every POLL_SECS tick — see scan_inbox_drops' header
# for why it carries no baseline of its own) from redeciding the same
# still-pending file over and over. ".self" (not ".md") so a marker can
# never itself be mistaken for a new inbox item by any *.md scan. See
# coord_inbox_write's and on_inbox_drop's own comments for why a registry,
# not a timing assumption, is what makes the self-written case safe too:
# the natural guess — rely on wake_debounced() seeing the clock the
# original caller just set — only holds at the default DEBOUNCE_SECS=30;
# at DEBOUNCE_SECS=0 (several of this file's own tests, deliberately, for
# determinism) nothing stops on_inbox_drop from re-deciding the same wake
# a second time through a different code path, racing coord_wake_hold_
# retry_pass/coord_wake_retry_pass for who actually delivers it. The
# marker's presence alone isn't quite enough, though (self-review round 4):
# a producer that reuses a fixed filename for a second, later note would
# otherwise be swallowed forever by the first note's leftover marker, so
# on_inbox_drop also compares mtimes (mtime_epoch) and treats a note newer
# than its own marker as a fresh arrival rather than an already-decided one.
COORD_INBOX_SELF_DIR="$COORD_INBOX_DIR/.self"

# COORD_INBOX_NUDGE_TEMPLATE: the fixed, short doorbell text — "%N" is
# substituted with the live coord-inbox/*.md count at paste time (never
# baked into a persisted pending file, so a nudge delivered late after
# COORD_WAKE_BUSY_CEILING_SECS still reports an accurate count instead of a
# stale one captured when the defer first started).
COORD_INBOX_NUDGE_TEMPLATE="${COORD_INBOX_NUDGE_TEMPLATE:-Inbox: %N item(s) in .swarm/coord-inbox/ — read and triage them (see prompts/coordinator.md \"Inbox\").}"

# COORD_WAKE_HOLD_PENDING_FILE: a marker that a doorbell wake is currently
# withheld, whose CONTENT is the reason it's being held (issue #459 widened
# this from #430's empty content-unused marker — see coord_wake_hold_reason
# for the reason vocabulary and each reason's retry policy). Deliberately
# separate from COORD_WAKE_PENDING_FILE (issue #422's dirty-draft deferral)
# since the two have different retry policies: the reasons recorded here are
# either safe to force a paste past eventually (a busy pane — Claude Code
# queues it) or self-clearing on a clock (debounce, human presence), whereas
# an unsubmitted human draft is never safe to paste over, so that one never
# forces. Its own mtime is "since when has this been held", same technique
# as COORD_WAKE_PENDING_FILE's mtime_epoch use below.
#
# Filename kept stable across the #430 → #459 rename so a watcher upgraded
# in place doesn't orphan a live marker; an empty file (pre-#459 writer)
# reads back as reason "pane_busy", which is what it always meant.
COORD_WAKE_HOLD_PENDING_FILE="$PROJECT_DIR/.swarm/coord-wake-busy-pending"

# COORD_WAKE_LAST_FILE: (issue #456) the doorbell debounce clock, on disk
# rather than in a shell global. Two reasons it has to be a file:
#
#   1. It is now SHARED between the outcome and outbox-message wake paths
#      (issue #459 collapsed LAST_WAKE and LAST_MSG_WAKE — see on_outcome's
#      debounce check for why one clock, not two).
#   2. run_watch_timer_loop runs as a separate OS process from the inotify
#      reader that calls on_outcome/on_message, so a global set in one is
#      invisible to the other. coord_wake_hold_retry_pass both reads this
#      (has the debounce window passed?) and writes it (it just rang) —
#      pre-#456 it did neither, so a busy-deferred delivery didn't reset the
#      debounce window at all and the next outcome could ring 2s later.
#
# Being a file, it also survives a watcher restart, where the old globals
# reset to 0. That is the better behavior, not an accident: a watcher
# respawn loop no longer gets a free doorbell per restart. The cost is that
# the first outcome after a restart can be held for up to DEBOUNCE_SECS —
# held, not dropped, so it still rings.
COORD_WAKE_LAST_FILE="$PROJECT_DIR/.swarm/coord-wake-last"

# --- issue #459: human-presence gate --------------------------------------
#
# COORD_HUMAN_IDLE_SECS / WORKER_HUMAN_IDLE_SECS: how recently a HUMAN turn
# must have landed in a session for that session to count as "the operator
# is here right now", holding every doorbell. See their header-comment
# entries above for the full rationale, and coord_human_present /
# swarm_human_present for the detection (which is not as simple as reading
# the last user turn — the watcher's own pastes look identical).
#
# issue #497: the detector's "is this turn actually just the watcher's own
# paste" check (human_typed_since's exclusion 1) is an EXACT match, modulo
# surrounding whitespace, against the rendered nudge or the wake-prompt
# head — never a prefix or substring match. A typed turn that CONTAINS the
# nudge line alongside real operator text (the operator finished typing
# their own message on top of, or right after, a pasted nudge and hit Enter
# once) is a genuine human turn and must count as one. A prefix/substring
# match here was the #497 incident's first hole: it read such a turn as
# "just the watcher's own paste" and let a doorbell ring straight into a
# present operator.
COORD_HUMAN_IDLE_SECS="${COORD_HUMAN_IDLE_SECS:-600}"
if ! [[ "$COORD_HUMAN_IDLE_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: COORD_HUMAN_IDLE_SECS must be a non-negative integer (got: $COORD_HUMAN_IDLE_SECS)" >&2
    exit 1
fi
WORKER_HUMAN_IDLE_SECS="${WORKER_HUMAN_IDLE_SECS:-300}"
if ! [[ "$WORKER_HUMAN_IDLE_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WORKER_HUMAN_IDLE_SECS must be a non-negative integer (got: $WORKER_HUMAN_IDLE_SECS)" >&2
    exit 1
fi

# COORD_HUMAN_PASTE_GRACE_SECS: how far either side of a paste into the
# COORDINATOR's own pane (a coord.wake doorbell) a typed turn can land and
# still be treated as that paste rather than as a human typing. Too large
# starts swallowing a human who typed immediately after reading a nudge,
# which is the safe direction anyway (it reads as machine, so the doorbell
# rings — see COORD_HUMAN_MAX_TYPED_CHARS's DECISION comment below for why
# that tradeoff is the accepted one throughout this gate). Sized for the
# near-instant llm-start.sh paste→Enter→transcript-flush path — a coord.wake
# paste and its own Enter happen in the same watcher tick, seconds apart at
# most — NOT for a worker's spawn-to-brief latency, which is a different
# path with a much longer, more variable delay (WORKER_HUMAN_PASTE_GRACE_SECS
# below).
#
# issue #497 self-review finding (round 7): this used to be the SAME window
# watcher_paste_epochs' worker.start correlation relied on too (both fed
# through one shared constant), so widening it for worker-spawn latency
# widened it here as well — and unlike the worker side, a genuine operator
# reply landing 15-45s after their own just-delivered doorbell is a normal,
# not rare, human timescale. Split into its own constant so this window
# stays sized for what actually happens in this pane.
COORD_HUMAN_PASTE_GRACE_SECS="${COORD_HUMAN_PASTE_GRACE_SECS:-15}"
# WORKER_HUMAN_PASTE_GRACE_SECS: same idea, but for a paste into a WORKER's
# own pane — provision-worker.sh's initial brief (worker.start) or a
# mid-session redelivery (worker.deliver.ok/attempt). Wider than the
# coordinator's window on purpose (issue #497 self-review finding): this
# path spans container/sandbox boot plus the interactive agent launch
# before the brief is even typed in, not a same-tick paste+Enter. Checked
# against this project's own live events.log: recent worker spawns ran
# 1-11s, but one ran 22s. 45s leaves real margin over that observed worst
# case.
WORKER_HUMAN_PASTE_GRACE_SECS="${WORKER_HUMAN_PASTE_GRACE_SECS:-45}"
# issue #497 DECISION: COORD_HUMAN_MAX_TYPED_CHARS (the length-based "a typed
# turn this long must be a machine paste" exclusion) is DROPPED, not raised.
# It was the #497 incident's second hole: a genuinely present operator's
# typed turn tripped the (then 2000-char) cap, read as machine, and the gate
# concluded nobody was there — ringing a doorbell straight into them. The
# grace-window correlation immediately above is the correct signal for "this
# typed turn was actually a machine paste": it checks the turn's TIMESTAMP
# against this watcher's own paste/delivery events, which is ground truth.
# A turn's LENGTH has no such correlation to typed-by-hand — operators paste
# long specs, quote whole files, and file multi-item followups routinely —
# so it was pure false-positive risk with no offsetting benefit once the
# grace window already covers the one real case (a long PASTED brief/nudge)
# it was trying to catch. Removing it only ever moves a turn from "machine"
# to "human", i.e. toward holding the doorbell — this gate's safe direction
# throughout (see human_typed_since's header comment).
if ! [[ "$COORD_HUMAN_PASTE_GRACE_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: COORD_HUMAN_PASTE_GRACE_SECS must be a non-negative integer (got: $COORD_HUMAN_PASTE_GRACE_SECS)" >&2
    exit 1
fi
if ! [[ "$WORKER_HUMAN_PASTE_GRACE_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: WORKER_HUMAN_PASTE_GRACE_SECS must be a non-negative integer (got: $WORKER_HUMAN_PASTE_GRACE_SECS)" >&2
    exit 1
fi

# WAKE_DEFER_ON_SWARM_BUSY: opt-in, default OFF. See its header-comment
# entry above for why worker BUSYNESS deliberately does not gate
# dispatch-bearing doorbells by default.
WAKE_DEFER_ON_SWARM_BUSY="${WAKE_DEFER_ON_SWARM_BUSY:-0}"

# COORD_HOOK_STATE (issue #666): opt-in, default OFF. When 1,
# coordinator-claude.sh installs scripts/coord-hook.sh as the coordinator's
# UserPromptSubmit/Stop/Notification hooks, which write
# COORD_HOOK_STATE_FILE ("busy|idle|waiting <epoch>") and ring the inbox
# doorbell themselves at turn end (recorded in COORD_HOOK_RANG_FILE). The
# wake path then reads busy/idle from that file instead of the screen, and
# a wake the hook already rang is not pasted again. A "busy" older than
# COORD_HOOK_BUSY_MAX_SECS (a crashed or killed session never writes idle)
# and a missing file both fall back to the screen checks.
COORD_HOOK_STATE="${COORD_HOOK_STATE:-0}"
COORD_HOOK_STATE_FILE="$PROJECT_DIR/.swarm/coordinator-state"
COORD_HOOK_RANG_FILE="$PROJECT_DIR/.swarm/coord-hook-rang"
# Issue #743: the watcher's own typed ring, kept apart from the file above so a
# typed ring that never pasted is not mistaken for "the hook already rang".
COORD_TYPED_RING_FILE="$PROJECT_DIR/.swarm/coord-typed-ring"
COORD_HOOK_BUSY_MAX_SECS="${COORD_HOOK_BUSY_MAX_SECS:-3600}"
if ! [[ "$COORD_HOOK_BUSY_MAX_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: COORD_HOOK_BUSY_MAX_SECS must be a non-negative integer (got: $COORD_HOOK_BUSY_MAX_SECS)" >&2
    exit 1
fi

# COORD_INBOX_WAITER: opt-in, default OFF, needs COORD_HOOK_STATE=1. When 1,
# the coordinator keeps scripts/coord-inbox-wait.sh running in the
# background; it wakes an idle coordinator when an inbox item lands, without
# typing. While its heartbeat (COORD_INBOX_WAITER_FILE's mtime) is fresh and
# its pid alive, wakes are held with reason=waiter_armed; a wake still
# pending after COORD_INBOX_WAITER_GRACE_SECS falls back to typing.
COORD_INBOX_WAITER="${COORD_INBOX_WAITER:-0}"
COORD_INBOX_WAITER_FILE="$PROJECT_DIR/.swarm/coord-inbox-waiter"
COORD_INBOX_WAITER_STALE_SECS="${COORD_INBOX_WAITER_STALE_SECS:-30}"
COORD_INBOX_WAITER_GRACE_SECS="${COORD_INBOX_WAITER_GRACE_SECS:-120}"
# COORD_INBOX_BATCH_SECS (issue #730): the waiter/Stop hook wake for
# non-urgent inbox kinds at most once per this many seconds (default 900,
# 0 = every item wakes). The typed fallback below waits that long extra, but only
# while everything pending is non-urgent (coord_wake_waiter_hold); urgent
# items keep the plain grace and are rung by the waiter at once.
COORD_INBOX_BATCH_SECS="${COORD_INBOX_BATCH_SECS:-900}"
COORD_QUIET_WAKES="${COORD_QUIET_WAKES:-1}"
[ "$COORD_QUIET_WAKES" = "0" ] && COORD_INBOX_BATCH_SECS=0
for _v in COORD_INBOX_WAITER_STALE_SECS COORD_INBOX_WAITER_GRACE_SECS COORD_INBOX_BATCH_SECS; do
    if ! [[ "${!_v}" =~ ^[0-9]+$ ]]; then
        echo "ERROR: $_v must be a non-negative integer (got: ${!_v})" >&2
        exit 1
    fi
done
unset _v


# COORD_WAKE_BUSY_RETRY_SECS / COORD_WAKE_BUSY_CEILING_SECS: see their
# header-comment entries above (near WATCH_CHECK_ON_DONE) for the full
# rationale. 0 on either disables that half of the gate (see each var's own
# comment above for what "disabled" means for it specifically).
COORD_WAKE_BUSY_RETRY_SECS="${COORD_WAKE_BUSY_RETRY_SECS:-30}"
if ! [[ "$COORD_WAKE_BUSY_RETRY_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: COORD_WAKE_BUSY_RETRY_SECS must be a non-negative integer (got: $COORD_WAKE_BUSY_RETRY_SECS)" >&2
    exit 1
fi
COORD_WAKE_BUSY_CEILING_SECS="${COORD_WAKE_BUSY_CEILING_SECS:-900}"
if ! [[ "$COORD_WAKE_BUSY_CEILING_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: COORD_WAKE_BUSY_CEILING_SECS must be a non-negative integer (got: $COORD_WAKE_BUSY_CEILING_SECS)" >&2
    exit 1
fi
# COORD_WAKE_HOLD_RETRY_SECS: the EFFECTIVE retry cadence for
# coord_wake_hold_retry_pass, derived rather than configured. It follows
# COORD_WAKE_BUSY_RETRY_SECS (the #430 knob operators already know), but
# #430's rollback switch — setting that to 0 — must no longer switch off the
# whole retry loop: the human-presence (#459) and debounce (#456) holds now
# ride the same pass, and a held doorbell with no tick to deliver it is a
# permanently muted swarm, the one outcome every gate here fails open to
# avoid. So when the busy gate is rolled back but another hold can still
# fire, fall back to a 30s tick.
COORD_WAKE_HOLD_RETRY_SECS="$COORD_WAKE_BUSY_RETRY_SECS"
if [ "$COORD_WAKE_HOLD_RETRY_SECS" -eq 0 ] && \
   { [ "$COORD_HUMAN_IDLE_SECS" -gt 0 ] || [ "$WORKER_HUMAN_IDLE_SECS" -gt 0 ] || [ "$DEBOUNCE_SECS" -gt 0 ] || [ "${COORD_INBOX_BATCH_SECS:-0}" -gt 0 ]; }; then
    COORD_WAKE_HOLD_RETRY_SECS=30
fi

# --- issue #366 Part A: stall heartbeat for a fully idle swarm --------------
#
# Every wake path above (on_outcome, on_message, on_activity) is triggered
# by something a WORKER did. A swarm with zero live workers and an idle
# coordinator — e.g. right after startup, before anything has been
# dispatched, or after every worker has finished and nothing new was queued
# — never reaches any of them, so it stays silent forever with no human
# ever notified. STALL_WAKE_SECS starts an independent tick (own background
# process, run_stall_wake_loop, same "a single call can block on
# llm-start.sh's full injection path" reasoning as run_auto_compact_poll_loop
# — see that function's header comment) that fires a coordinator wake once
# no real wake of ANY kind (outcome, outbox message, or a previous stall
# wake — anything that calls wake_clock_set) has landed for this many
# seconds. 0 (default) disables the whole feature — existing swarms that
# never set this see no new process, no new tick, and no behavior change.
#
# Deliberately ONE knob, not a tick/threshold pair like AUTO_COMPACT_TICK_SECS
# — there is no separate "attempted but on cooldown" state to distinguish
# here, so the interval IS the threshold: stall_wake_pass wakes, sleeps
# STALL_WAKE_SECS, and checks whether that much quiet has passed since
# wake_clock_get's timestamp.
#
# Deliberately does NOT gate on "does the swarm plausibly have outstanding
# work" beyond the park switch below. The issue this implements offers that
# check as one option among "or unconditionally, letting the coordinator
# judge" — computing it here would mean either the watcher reading enough
# local/GitHub state to reintroduce the AVAILABLE-style computation the
# issue's Out of scope section forbids it from doing, or missing the exact
# scenario the feature exists for (a swarm with zero live workers has no
# local signal — no live iss-* window, no worker PR — to check at all). The
# coordinator is the one positioned to judge "is there really nothing to
# do" once woken; the cost is one LLM turn per STALL_WAKE_SECS for a swarm
# that opted in, which is exactly the constraint the default of 0 keeps at
# zero for everyone who didn't.
STALL_WAKE_SECS="${STALL_WAKE_SECS:-0}"
if ! [[ "$STALL_WAKE_SECS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: STALL_WAKE_SECS must be a non-negative integer (got: $STALL_WAKE_SECS)" >&2
    exit 1
fi

# STALL_WAKE_PROMPT: the instructions written to coord-inbox/ on a stall
# wake (issue #430's inbox, same as every other wake source — see
# coord_inbox_write). The pane doorbell itself stays the same short, generic
# coord_inbox_nudge_text every wake path uses; only the inbox payload names
# what kind of wake this was.
STALL_WAKE_PROMPT="${STALL_WAKE_PROMPT:-Quiet-period check-in: no coordinator wake has been delivered for at least ${STALL_WAKE_SECS}s. That only proves no doorbell landed in that window — it does NOT mean workers are idle; a swarm with live workers still on long tasks can look exactly like this. Verify actual worker/PR state before concluding the swarm is idle. Produce a short wake digest (swarm state: live workers, open PRs/issues, anything blocked) and suggest next steps — or say plainly that there is nothing to do right now.}"

# SWARM_PARKED_FILE: the operator's park switch (issue #366's other
# suppression knob besides STALL_WAKE_SECS=0) — touch this file to keep a
# deliberately idled swarm silent without having to also flip
# STALL_WAKE_SECS back to 0 and lose the value if left set. Checked by
# stall_wake_pass and idle_capacity_wake_pass; every other wake path is unaffected, since a worker
# actually finishing something is never something to suppress.
SWARM_PARKED_FILE="$PROJECT_DIR/.swarm/parked"

# Night-queue wakes (dispatch pause lifted / idle capacity) — see the header
# entries for WATCH_DISPATCH_PAUSE_WAKE and WATCH_IDLE_CAPACITY_WAKE_SECS.
WATCH_DISPATCH_PAUSE_WAKE="${WATCH_DISPATCH_PAUSE_WAKE:-1}"
WATCH_IDLE_CAPACITY_WAKE_SECS="${WATCH_IDLE_CAPACITY_WAKE_SECS:-2700}"
WATCH_IDLE_CAPACITY_CHECK_SECS="${WATCH_IDLE_CAPACITY_CHECK_SECS:-600}"
WATCH_IDLE_CAPACITY_REPEAT_SECS="${WATCH_IDLE_CAPACITY_REPEAT_SECS:-21600}"
WATCH_IDLE_CAPACITY_RETEST_SECS="${WATCH_IDLE_CAPACITY_RETEST_SECS:-3600}"
WATCH_CAPACITY_POLL_SECS="${WATCH_CAPACITY_POLL_SECS:-60}"
for _v in WATCH_IDLE_CAPACITY_WAKE_SECS WATCH_IDLE_CAPACITY_CHECK_SECS WATCH_IDLE_CAPACITY_REPEAT_SECS WATCH_IDLE_CAPACITY_RETEST_SECS WATCH_CAPACITY_POLL_SECS; do
    if ! [[ "${!_v}" =~ ^[0-9]+$ ]]; then
        echo "ERROR: $_v must be a non-negative integer (got: ${!_v})" >&2
        exit 1
    fi
done
unset _v
AVAILABLE_ISSUES="${AVAILABLE_ISSUES:-$LLM_SWARM_DIR/scripts/available-issues.sh}"
# Same default as provision-worker.sh / nightly-full-tests.sh.
HOST_STATE_DIR="${HOST_STATE_DIR:-${TMPDIR:-/tmp}/llm-swarm-host-$(id -u)}"
DISPATCH_PAUSE_FILE="$HOST_STATE_DIR/dispatch-paused"
IDLE_CAPACITY_WAKE_FILE="$PROJECT_DIR/.swarm/idle-capacity-wake.last"
IDLE_CAPACITY_SET_FILE="$PROJECT_DIR/.swarm/idle-capacity-set.last"
IDLE_CAPACITY_STEP_FILE="$PROJECT_DIR/.swarm/idle-capacity-step.last"   # #1306 retest back-off step
IDLE_CAPACITY_OUTCOME_FILE="$PROJECT_DIR/.swarm/idle-capacity-outcome.pending"
# issue #1046 B: approval_reminder_pass state ("<episode start epoch> <reminders sent>") and log.
APPROVAL_REMIND_STATE_FILE="$PROJECT_DIR/.swarm/approval-remind.state"
APPROVAL_REMIND_LOG="$PROJECT_DIR/.swarm/approval-reminders.log"
DISPATCH_PAUSE_SEEN_FILE="$PROJECT_DIR/.swarm/dispatch-pause-seen"
# issue #803: provision-worker.sh writes "<epoch> <max_load> <issue>" here when it refuses for host_load.
HOST_LOAD_REFUSED_FILE="$PROJECT_DIR/.swarm/host-load-refused"
# issue #1156: provision-worker.sh queues spawn_stagger/host_load refusals here, one "<epoch> <reason>" file per issue.
DISPATCH_RETRY_DIR="$PROJECT_DIR/.swarm/dispatch-retry"
WATCH_DISPATCH_RETRY_TTL_SECS="${WATCH_DISPATCH_RETRY_TTL_SECS:-1200}"
# issue #1323: a marker whose reason is gh_unavailable lives this long (from first queue), since GitHub's API limit resets hourly.
WATCH_DISPATCH_RETRY_GH_TTL_SECS="${WATCH_DISPATCH_RETRY_GH_TTL_SECS:-5400}"
WATCH_DISPATCH_RETRY_LOAD_GAP_SECS="${WATCH_DISPATCH_RETRY_LOAD_GAP_SECS:-300}"
# issue #729: ready_sweep_pass (timer-loop process) drops one file per new ci_failing
# note here; ci_failing_ring_pass (run_capacity_wake_loop process) rings for them.
CI_FAILING_RING_DIR="$PROJECT_DIR/.swarm/ci-failing-ring-pending"
# issue #1033: same hand-off for pr_ci_green notes (pr_poll_pass writes, capacity loop rings).
# PR_CI_GREEN_NOTED_DIR holds one "<pr>-<sha>" marker per noted head, on disk so a watcher
# restart does not re-note a PR the coordinator already saw.
PR_CI_GREEN_RING_DIR="$PROJECT_DIR/.swarm/pr-ci-green-ring-pending"
PR_CI_GREEN_NOTED_DIR="$PROJECT_DIR/.swarm/pr-ci-green-noted"
# issue #756: same hand-off for watcher_dead notes (sweep in the timer loop, ring in the capacity loop).
WATCHER_DEAD_RING_DIR="$PROJECT_DIR/.swarm/watcher-dead-ring-pending"

# log_event <category> <key=val>...
# Writes one line: "<utc-iso8601>  <category>  k=v k=v ..."
# Failures are non-fatal — log writes never break watcher work.
log_event() {
    local cat="$1"; shift
    local ts
    ts="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    printf '%s  %-15s %s\n' "$ts" "$cat" "$*" >> "$EVENTS_LOG" 2>/dev/null || true
}

# log_skip <category> <subject> <detail...>   (issue #1144)
# A *.skip event that repeats every tick is pure noise (fand-etl logged ~169k
# pr.status.skip reason=unchanged lines; corpusminder-spring ~30k worker.compact.skip a
# week). Log it only when the detail differs from the last one logged for the same
# <category>+<subject>, or once per SKIP_LOG_REPEAT_SECS (default 3600) as a heartbeat.
# State is a file per subject (the callers run in subshells and separate loop processes,
# so an in-memory array would not survive); `remaining=Ns` countdowns are ignored when comparing.
log_skip() {
    local cat="$1" subj="$2"; shift 2
    local msg="$*" key now last_ts last_key f dir
    key="$(printf '%s' "$msg" | sed -E 's/remaining=[0-9]+s?//')"
    dir="$(dirname "$EVENTS_LOG")/skip-log-state"
    f="$dir/$(printf '%s.%s' "$cat" "$subj" | tr -c 'A-Za-z0-9._-' '_')"
    now="$(date +%s)"
    if [ -f "$f" ]; then
        { IFS=$'\t' read -r last_ts last_key; } < "$f" 2>/dev/null || true
        if [ "$last_key" = "$key" ] && [[ "$last_ts" =~ ^[0-9]+$ ]] \
            && [ $(( now - last_ts )) -lt "${SKIP_LOG_REPEAT_SECS:-3600}" ]; then
            return 0
        fi
    fi
    mkdir -p "$dir" 2>/dev/null || true
    printf '%s\t%s\n' "$now" "$key" > "$f" 2>/dev/null || true
    log_event "$cat" "$msg"
}

# format_event_line <raw-events.log-line>
#
# Presentation layer for the pane echo (issue #38): parses one
# log_event-formatted line ("<iso8601-ts>  <category>  k=v k=v ...") and
# prints a colorized, column-aligned human line to stdout. Read-only w.r.t.
# the log file — never writes back to it, so events.log's format is
# untouched by this feature.
format_event_line() {
    local line="$1" ts cat kv hhmmss glyph color
    read -r ts cat kv <<< "$line"
    [ -n "$cat" ] || return 0
    hhmmss="$(date -d "$ts" +%T 2>/dev/null || echo "$ts")"

    case "$cat" in
        worker.finish)
            case "$kv" in
                *outcome=ok*)  glyph="✓"; color=$'\033[32m' ;;
                *)             glyph="✗"; color=$'\033[31m' ;;
            esac ;;
        worker.finish.skip)        glyph="·"; color=$'\033[2m'  ;;
        worker.finish.corrected)   glyph="↻"; color=$'\033[33m' ;;
        worker.start)               glyph="◐"; color=$'\033[33m' ;;
        worker.requeue)              glyph="↺"; color=$'\033[36m' ;;
        cap.refused)                  glyph="⚠"; color=$'\033[33m' ;;
        coord.wake)                   glyph="→"; color=$'\033[36m' ;;
        coord.wake.skip)              glyph="⏸"; color=$'\033[33m' ;;
        coord.wake.error)             glyph="✗"; color=$'\033[31m' ;;
        coord.wake.defer)             glyph="⏸"; color=$'\033[33m' ;;
        coord.wake.defer_ceiling)     glyph="→"; color=$'\033[33m' ;;
        coord.wake.deferred)          glyph="⏸"; color=$'\033[33m' ;;
        coord.wake.retry)             glyph="↻"; color=$'\033[36m' ;;
        coord.wake.deferred_delivered) glyph="→"; color=$'\033[32m' ;;
        coord.wake.deferred_stale)    glyph="⚠"; color=$'\033[31m' ;;
        coord.wake.blocked)           glyph="⚠"; color=$'\033[31m' ;;
        coord.inbox.write)             glyph="✉"; color=$'\033[36m' ;;
        coord.compact)                 glyph="◈"; color=$'\033[36m' ;;
        coord.compact.skip)             glyph="·"; color=$'\033[2m'  ;;
        coord.compact.timeout)           glyph="⚠"; color=$'\033[33m' ;;
        coord.compact.resubmit)          glyph="↻"; color=$'\033[33m' ;;
        coord.compact.retracted)          glyph="↩"; color=$'\033[32m' ;;
        coord.compact.retract_failed)      glyph="⚠"; color=$'\033[31m' ;;
        coord.compact.retract_skip)          glyph="·"; color=$'\033[2m'  ;;
        coord.compact.delivered_as_text)  glyph="⚠"; color=$'\033[33m' ;;
        coord.compact.done)               glyph="◈"; color=$'\033[32m' ;;
        coord.compact.replayed)             glyph="·"; color=$'\033[2m'  ;;
        coord.compact.ineffective)          glyph="⚠"; color=$'\033[31m' ;;
        coord.compact.verify_skip)            glyph="·"; color=$'\033[2m'  ;;
        coord.recycle)                        glyph="♻"; color=$'\033[36m' ;;
        coord.recycle.skip)                   glyph="·"; color=$'\033[2m'  ;;
        coord.recycle.checklist_failed)       glyph="⚠"; color=$'\033[33m' ;;
        watch.recycle_inject_failed)          glyph="⚠"; color=$'\033[33m' ;;
        worker.compact)                 glyph="◈"; color=$'\033[36m' ;;
        worker.compact.skip)             glyph="·"; color=$'\033[2m'  ;;
        worker.compact.timeout)           glyph="⚠"; color=$'\033[33m' ;;
        worker.compact.resubmit)          glyph="↻"; color=$'\033[33m' ;;
        worker.compact.retracted)          glyph="↩"; color=$'\033[32m' ;;
        worker.compact.retract_failed)      glyph="⚠"; color=$'\033[31m' ;;
        worker.compact.retract_skip)          glyph="·"; color=$'\033[2m'  ;;
        worker.compact.delivered_as_text)  glyph="⚠"; color=$'\033[33m' ;;
        worker.compact.done)               glyph="◈"; color=$'\033[32m' ;;
        worker.compact.replayed)             glyph="·"; color=$'\033[2m'  ;;
        worker.compact.ineffective)          glyph="⚠"; color=$'\033[31m' ;;
        worker.compact.verify_skip)            glyph="·"; color=$'\033[2m'  ;;
        worker.compact.giving_up)                glyph="⚠"; color=$'\033[31m' ;;
        worker.deliver.attempt)          glyph="⏏"; color=$'\033[36m' ;;
        worker.deliver.skip)               glyph="·"; color=$'\033[2m'  ;;
        worker.deliver.resubmit)            glyph="↻"; color=$'\033[33m' ;;
        worker.deliver.ended)                glyph="⏏"; color=$'\033[32m' ;;
        worker.deliver.ok)                    glyph="✓"; color=$'\033[32m' ;;
        worker.deliver.timeout)              glyph="⚠"; color=$'\033[33m' ;;
        worker.deliver.delivered_as_text)  glyph="⚠"; color=$'\033[33m' ;;
        worker.deliver.retracted)            glyph="↩"; color=$'\033[32m' ;;
        worker.deliver.retract_failed)        glyph="⚠"; color=$'\033[31m' ;;
        worker.deliver.retract_skip)            glyph="·"; color=$'\033[2m'  ;;
        worker.deliver.giving_up)                  glyph="⚠"; color=$'\033[31m' ;;
        worker.deliver.composer_stalled)   glyph="⚠"; color=$'\033[31m' ;;
        worker.deliver.shell_stall)      glyph="⚠"; color=$'\033[31m' ;;
        worker.deliver.terminal_stalled)   glyph="⚠"; color=$'\033[31m' ;;
        worker.deliver.gave_up_stalled)    glyph="⚠"; color=$'\033[31m' ;;
        worker.deliver.hard_restart)       glyph="↻"; color=$'\033[33m' ;;
        worker.deliver.hard_restart_skip)  glyph="·"; color=$'\033[2m'  ;;
        worker.listener.selfheal)        glyph="◐"; color=$'\033[36m' ;;
        worker.listener.selfheal.skip)      glyph="·"; color=$'\033[2m'  ;;
        watch.autoclose)               glyph="♻"; color=$'\033[36m' ;;
        watch.orphan_sweep)             glyph="♻"; color=$'\033[36m' ;;
        reap.window)                    glyph="✂"; color=$'\033[36m' ;;
        reap.worktree)                  glyph="✂"; color=$'\033[36m' ;;
        reap.worktree.error)            glyph="✗"; color=$'\033[31m' ;;
        reap.husk)                      glyph="✂"; color=$'\033[2m'  ;;
        watch.worktree_vanished)        glyph="⚠"; color=$'\033[31m' ;;
        watch.worktree_sweep.error)     glyph="✗"; color=$'\033[31m' ;;
        watch.pending_brief_sweep)      glyph="✉"; color=$'\033[33m' ;;
        watch.pr_poll)                  glyph="⚠"; color=$'\033[33m' ;;
        pr_poll.error)                   glyph="✗"; color=$'\033[31m' ;;
        watch.activity_poll)
            case "$kv" in
                *reason=skipped_self_reaped*|*reason=skipped_worktree_live*)
                    glyph="·"; color=$'\033[2m'  ;;
                *)                            glyph="⚠"; color=$'\033[33m' ;;
            esac ;;
        activity_poll.error)             glyph="✗"; color=$'\033[31m' ;;
        watch.check_on_done)
            case "$kv" in
                *result=pass*)     glyph="✓"; color=$'\033[32m' ;;
                *result=fail*)     glyph="✗"; color=$'\033[31m' ;;
                *result=running*)  glyph="◐"; color=$'\033[33m' ;;
                *)                 glyph="·"; color=$'\033[2m'  ;;
            esac ;;
        watch.check_on_done.error)  glyph="✗"; color=$'\033[31m' ;;
        watch.reconcile)             glyph="?"; color=$'\033[33m' ;;
        watch.start|watch.timer.start) glyph="▶"; color=$'\033[36m' ;;
        coord.pause)                      glyph="⏸"; color=$'\033[33m' ;;
        coord.resume)                     glyph="▶"; color=$'\033[32m' ;;
        watch.exit)                     glyph="■"; color=$'\033[2m'  ;;
        sweep.run|sweep.dry)             glyph="↻"; color=$'\033[36m' ;;
        sweep.error)                      glyph="✗"; color=$'\033[31m' ;;
        *)                                 glyph="·"; color=$'\033[0m'  ;;
    esac

    printf '[watch] %s  %s%s\033[0m %-22s %s\n' "$hhmmss" "$color" "$glyph" "$cat" "$kv"
}

# Validation
[ -d "$PROJECT_DIR" ] || { echo "ERROR: not a directory: $PROJECT_DIR" >&2; exit 1; }
# Under SWARM_WORKTREE_GROUPING=project, WORKSPACE is <parent>/<project>-worktrees,
# which doesn't exist until provision-worker.sh creates the first worktree there
# (mirrors that script's own `mkdir -p "$(dirname "$WT")"`) — self-heal instead
# of hard-failing the watcher on a fresh project with no workers provisioned yet.
mkdir -p "$WORKSPACE" 2>/dev/null
[ -d "$WORKSPACE" ]   || { echo "ERROR: workspace not a directory: $WORKSPACE" >&2; exit 1; }
[ -x "$LLM_START" ]   || { echo "ERROR: llm-start.sh not executable: $LLM_START" >&2; exit 1; }
if [ "$(coord_mode "$PROJECT_DIR")" = "split" ] && [ ! -x "$COORD_WORK_RUN" ]; then
    echo "ERROR: COORD_MODE=split but the work-run wrapper is not executable: $COORD_WORK_RUN" >&2
    exit 1
fi
if [ "$POST_OUTCOMES" = "1" ]; then
    [ -x "$SWEEP" ] || { echo "ERROR: sweep script not executable: $SWEEP" >&2; exit 1; }
fi
if [ "$WATCHER_AUTOCLOSE" = "1" ] && [ ! -x "$KILL_FINISHED" ]; then
    echo "WARN: WATCHER_AUTOCLOSE=1 but kill-finished-workers.sh not executable: $KILL_FINISHED" >&2
    echo "      Disabling autoclose; set WATCHER_AUTOCLOSE=0 to silence this." >&2
    WATCHER_AUTOCLOSE=0
fi
if [ "$WATCH_ORPHAN_SWEEP_SECS" -gt 0 ] && [ ! -x "$REAP_ORPHAN" ]; then
    echo "WARN: WATCH_ORPHAN_SWEEP_SECS>0 but reap-orphan-worktrees.sh not executable: $REAP_ORPHAN" >&2
    echo "      Disabling orphan sweep; set WATCH_ORPHAN_SWEEP_SECS=0 to silence this." >&2
    WATCH_ORPHAN_SWEEP_SECS=0
fi
if [ "$WATCH_READY_SWEEP_SECS" -gt 0 ] && [ ! -x "$READY_SWEEP" ]; then
    echo "WARN: WATCH_READY_SWEEP_SECS>0 but ready-sweep.sh not executable: $READY_SWEEP" >&2
    echo "      Disabling ready sweep; set WATCH_READY_SWEEP_SECS=0 to silence this." >&2
    WATCH_READY_SWEEP_SECS=0
fi

# Pick a backend
BACKEND="poll"
if command -v inotifywait >/dev/null 2>&1; then
    BACKEND="inotify"
fi

# Banner
cat <<EOF
=== coordinator-watch.sh ===
project:       $PROJECT_DIR
workspace:     $WORKSPACE (scanning this project's own wt-issue-*/.swarm/tasks/done/$([ "$WATCH_OUTBOX" = "1" ] && echo " + outbox/") — see issue #357)
outbox:        $WATCH_OUTBOX$([ "$WATCH_OUTBOX" = "1" ] && echo " (worker→coordinator messages; wake prompt: ${OUTBOX_WAKE_PROMPT:-built-in scan-all})")
backend:       $BACKEND$([ "$BACKEND" = "poll" ] && echo " (install inotify-tools for instant response)")
debounce:      ${DEBOUNCE_SECS}s
poll interval: ${POLL_SECS}s$([ "$BACKEND" = "inotify" ] && echo " (unused in inotify mode)")
llm-start.sh:  $LLM_START
post-outcomes: $POST_OUTCOMES$([ "$POST_OUTCOMES" = "1" ] && echo " (sweep: $SWEEP, hook: ${OUTCOME_HOOK:-default dry-run stub})")
autoclose:     $WATCHER_AUTOCLOSE$([ "$WATCHER_AUTOCLOSE" = "1" ] && echo " (mode: $WATCHER_AUTOCLOSE_MODE [$AUTOCLOSE_PR_FLAG], script: $KILL_FINISHED)")
pr-poll:       ${WATCH_PR_POLL_SECS}s$([ "$WATCH_PR_POLL_SECS" = "0" ] && echo " (disabled)")
orphan-sweep:  ${WATCH_ORPHAN_SWEEP_SECS}s$([ "$WATCH_ORPHAN_SWEEP_SECS" = "0" ] && echo " (disabled)" || echo " (script: $REAP_ORPHAN)")
ready-sweep:   ${WATCH_READY_SWEEP_SECS}s$([ "$WATCH_READY_SWEEP_SECS" = "0" ] && echo " (disabled)" || echo " (CI-pending draft retry, issue #602)")
bg-violation:  ${WATCH_BG_VIOLATION_SWEEP_SECS}s$([ "$WATCH_BG_VIOLATION_SWEEP_SECS" = "0" ] && echo " (disabled)" || echo " (foreground-only fallback detection, issue #298)")
timeout-retry: ${WATCH_TIMEOUT_RETRY_SWEEP_SECS}s$([ "$WATCH_TIMEOUT_RETRY_SWEEP_SECS" = "0" ] && echo " (disabled)" || echo " (min count: $WATCH_TIMEOUT_RETRY_MIN_COUNT, stuck-timeout-retry detection, issue #467)")
activity-poll: ${WATCH_ACTIVITY_POLL_SECS}s$([ "$WATCH_ACTIVITY_POLL_SECS" = "0" ] && echo " (disabled)" || echo " (out-of-band PR/issue resolution backstop, issue #392)")
worktree-sweep: ${WATCH_WORKTREE_SWEEP_SECS}s$([ "$WATCH_WORKTREE_SWEEP_SECS" = "0" ] && echo " (disabled)" || echo " (unblessed worktree-removal detection, issue #439)")
pending-brief-sweep: ${WATCH_PENDING_BRIEF_SWEEP_SECS}s$([ "$WATCH_PENDING_BRIEF_SWEEP_SECS" = "0" ] && echo " (disabled)" || echo " (SWARM_PENDING_BRIEF marker-gap backstop, issue #439)")
stranded-brief-sweep: ${WATCH_STRANDED_BRIEF_SWEEP_SECS}s$([ "$WATCH_STRANDED_BRIEF_SWEEP_SECS" = "0" ] && echo " (disabled)" || echo " (window-less queued/claimed brief detection, issue #448)")
sideline:      $([ "$WATCH_SIDELINE_SWEEP_SECS" = "0" ] && echo "disabled" || echo "idle ${WATCH_SIDELINE_SECS}s$([ "$WATCH_SIDELINE_SECS" = "0" ] && echo " (off; wake-only)"), sweep ${WATCH_SIDELINE_SWEEP_SECS}s (free idle workers' slots, wake on new brief, issue #622)")
coord-wake-retry: ${COORD_WAKE_RETRY_SECS}s$([ "$COORD_WAKE_RETRY_SECS" = "0" ] && echo " (disabled)" || echo " (retry a dirty-composer-deferred wake, warn after ${COORD_WAKE_DEFER_WARN_SECS}s, issue #422)")
coord-inbox:   $COORD_INBOX_DIR (issue #430; busy-pane doorbell defer: $([ "$COORD_WAKE_BUSY_RETRY_SECS" = "0" ] && echo "disabled — pastes immediately regardless of busy" || echo "retry ${COORD_WAKE_BUSY_RETRY_SECS}s, ceiling $([ "$COORD_WAKE_BUSY_CEILING_SECS" = "0" ] && echo "none" || echo "${COORD_WAKE_BUSY_CEILING_SECS}s")"))
human-gate:    $([ "$COORD_HUMAN_IDLE_SECS" = "0" ] && [ "$WORKER_HUMAN_IDLE_SECS" = "0" ] && echo "disabled (issue #459)" || echo "coordinator ${COORD_HUMAN_IDLE_SECS}s / workers ${WORKER_HUMAN_IDLE_SECS}s, no ceiling (issue #459)"); swarm-busy hold: $([ "$WAKE_DEFER_ON_SWARM_BUSY" = "1" ] && echo "on" || echo "off")$([ "$HAVE_JQ" = "1" ] || echo " [no jq — human gate inert, doorbells always ring]")
check-on-done: $WATCH_CHECK_ON_DONE$([ "$WATCH_CHECK_ON_DONE" = "1" ] && echo " (session: $SESSION_NAME)")
auto-compact:  $AUTO_COMPACT$([ "$AUTO_COMPACT" = "1" ] && echo " (threshold: min(${AUTO_COMPACT_PCT}% of window, ${AUTO_COMPACT_THRESHOLD_CAP_TOKENS}), fallback: ${AUTO_COMPACT_THRESHOLD_TOKENS} tokens, require-window: ${AUTO_COMPACT_REQUIRE_WINDOW}, probe: $AUTO_COMPACT_PROBE, poll-tick: ${AUTO_COMPACT_TICK_SECS}s$([ "$AUTO_COMPACT_TICK_SECS" = "0" ] && echo " disabled"), cooldown: ${AUTO_COMPACT_COOLDOWN_SECS}s)")
worker-compact: $WORKER_AUTO_COMPACT$([ "$WORKER_AUTO_COMPACT" = "1" ] && echo " (threshold: min(${WORKER_COMPACT_PCT}% of window, ${WORKER_COMPACT_THRESHOLD_CAP_TOKENS})/wrapup+$(( WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS - WORKER_COMPACT_THRESHOLD_TOKENS )), fallback: ${WORKER_COMPACT_THRESHOLD_TOKENS}/${WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS} tokens, require-window: ${WORKER_COMPACT_REQUIRE_WINDOW}, scan: ${WORKER_COMPACT_SCAN_SECS}s)")
worker-deliver: $WORKER_AUTO_DELIVER$([ "$WORKER_AUTO_DELIVER" = "1" ] && echo " (parked-in-agent requeue.sh briefs released via /quit, end-timeout: ${WORKER_DELIVER_END_TIMEOUT_SECS}s, scan: ${WORKER_COMPACT_SCAN_SECS}s — issue #313)")
stale-check:   $WATCHER_STALE_CHECK$([ "$WATCHER_STALE_CHECK" = "1" ] && echo " (every ${WATCHER_STALE_CHECK_SECS}s — issue #296; check anytime: coordinator-watch.sh --check-stale)")
stall-wake:    $([ "$STALL_WAKE_SECS" -gt 0 ] && echo "${STALL_WAKE_SECS}s (park switch: $SWARM_PARKED_FILE — issue #366)" || echo "disabled")
pause-lift-wake: $([ "$WATCH_DISPATCH_PAUSE_WAKE" = "1" ] && echo "on ($DISPATCH_PAUSE_FILE)" || echo "disabled")
idle-capacity-wake: $([ "$WATCH_IDLE_CAPACITY_WAKE_SECS" -gt 0 ] && echo "${WATCH_IDLE_CAPACITY_WAKE_SECS}s (gh check every >=${WATCH_IDLE_CAPACITY_CHECK_SECS}s)" || echo "disabled")
dry-run:       $DRY_RUN
once:          $ONCE
pane-echo:     $([ "$WATCHER_QUIET" = "1" ] && echo "disabled (WATCHER_QUIET=1)" || echo "enabled (WATCHER_QUIET=1 to silence)")

EOF
[ "$BACKEND" = "poll" ] && echo "Press Ctrl-C to stop. Polling every ${POLL_SECS}s for new outcome JSONs..." || \
    echo "Press Ctrl-C to stop. Listening for create/moved_to events..."
echo ""

log_event watch.start \
    "project=$PROJECT_DIR backend=$BACKEND debounce=${DEBOUNCE_SECS}s max_workers=${MAX_WORKERS:-?} max_tmux_windows=${MAX_TMUX_WINDOWS:-?}"

# Pane echo (issue #38): tail events.log itself — rather than only echoing
# the events THIS process logs — so events written by sibling processes
# sharing the same events.log (provision-worker.sh's worker.start/
# cap.refused, worker-listener.sh's worker.requeue, etc.) also show up
# live in the watcher's tmux window. `-n 1` replays just the watch.start
# line we wrote above (guaranteeing it appears with no startup race)
# without dumping older sessions' history. WATCHER_QUIET=1 skips this
# entirely, restoring silent-stdout (banner only).
WATCHER_ECHO_PID=""
if [ "$WATCHER_QUIET" != "1" ]; then
    # --sleep-interval=0.2: only takes effect when tail falls back to
    # polling (inotify unavailable — the common case in containers/
    # sandboxes without inotify support). GNU tail's polling default is
    # 1.0s, which reads as sluggish for a "live" pane; 0.2s keeps it snappy
    # without meaningfully raising CPU use. No-op when inotify IS available
    # (events forward immediately regardless of this value).
    #
    # Feature-detected, not assumed: --sleep-interval is GNU-only. On a
    # BSD/busybox tail (no such flag), passing it unconditionally would
    # make tail exit immediately on an unrecognized option — with stderr
    # suppressed below, the whole pane-echo feature would silently vanish
    # rather than degrade to plain default-interval following.
    TAIL_OPTS=(-n 1 -F)
    tail --help 2>/dev/null | grep -- '--sleep-interval' >/dev/null && TAIL_OPTS+=(--sleep-interval=0.2)
    tail "${TAIL_OPTS[@]}" "$EVENTS_LOG" 2>/dev/null | while IFS= read -r line; do
        format_event_line "$line"
    done &
    WATCHER_ECHO_PID=$!
fi

# issue #457: Ctrl-Z in this pane never suspended the watcher — it only echoed
# ^Z. The watcher is the pane's own process (llm-start.sh spawns it directly),
# so its process group is orphaned and the kernel discards SIGTSTP sent to it.
# Making the key work would mean running the watcher as a job in an
# interactive shell, which breaks the pane_start_command scan that respawn and
# the stale check rely on. So instead: stop the tty turning ^Z into a signal,
# read it as a plain byte, and say what to do. A watcher that is really
# suspended would also be invisible and would never resume by itself; the
# declared, self-expiring pause (watch-pause.sh) has neither problem.
WATCHER_CTRLZ_PID=""
WATCHER_STTY_SAVED=""
# Only in the terminal's foreground process group: a watcher started by hand as
# `coordinator-watch.sh &` still has a tty on stdin, but stty (SIGTTOU) and the
# /dev/tty read (SIGTTIN) from a background group would freeze it before its
# first tick.
watcher_in_tty_foreground() {
    local tp pg
    tp="$(ps -o tpgid= -p $$ 2>/dev/null | tr -d ' ')"
    pg="$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')"
    [ -n "$tp" ] && [ "$tp" = "$pg" ]
}
if [ -t 0 ] && [ -r /dev/tty ] && watcher_in_tty_foreground; then
    # Saved so the EXIT trap can hand the terminal back: a watcher started by
    # hand would otherwise leave the shell without Ctrl-Z (and, if the reader
    # below is killed mid-read -s, without echo).
    WATCHER_STTY_SAVED="$(stty -g 2>/dev/null)" || WATCHER_STTY_SAVED=""
    stty susp undef 2>/dev/null || true
    (
        while IFS= read -rsn1 _ch < /dev/tty 2>/dev/null; do
            if [ "$_ch" = $'\x1a' ]; then
                printf '[watch] %s  Ctrl-Z does not suspend this watcher. To pause it: %s/watch-pause.sh 30m --reason "why" (resumes by itself; --resume ends it early, --status shows the time left)\n' \
                    "$(date +%T)" "$SCRIPT_DIR"
            fi
        done
    ) &
    WATCHER_CTRLZ_PID=$!
fi

# Single shared trap for the pane-echo pipeline, the background timer loop
# (issue #119, started later), the worker-compact loop (issue #226, its own
# separate process — see run_worker_compact_loop's header comment for why
# it isn't folded into the same loop), the coordinator poll-tick auto-compact
# loop (issue #210, same reasoning — see run_auto_compact_poll_loop's header
# comment), and run_poll's seen_file (script-global — see the NOTE at its
# mktemp near run_poll). Installed immediately after the first backgrounded
# process (WATCHER_ECHO_PID) that needs it — under `set -e`, any ordinary
# command between spawning a background job and installing its cleanup trap
# is a window where an early failure orphans that job. WATCH_TIMER_PID,
# WORKER_COMPACT_TIMER_PID, AUTO_COMPACT_POLL_TIMER_PID, and seen_file are
# pre-declared empty here too so the trap is safe to fire before any of them
# is actually assigned further down. Set once, so nothing downstream can
# silently clobber it with a second `trap ... EXIT` and drop one of these
# kills.
WATCH_TIMER_PID=""
WORKER_COMPACT_TIMER_PID=""
AUTO_COMPACT_POLL_TIMER_PID=""
COORD_RECYCLE_TIMER_PID=""
STALE_CHECK_PID=""
STALL_WAKE_TIMER_PID=""
CAPACITY_WAKE_TIMER_PID=""
POLL_SLEEP_PID=""
seen_file=""
cleanup_on_exit() {
    [ -n "${WATCHER_CTRLZ_PID:-}" ] && kill "$WATCHER_CTRLZ_PID" 2>/dev/null || true   # issue #457
    # issue #457: undo `stty susp undef` (and any echo-off left by the killed reader).
    [ -n "${WATCHER_STTY_SAVED:-}" ] && { stty "$WATCHER_STTY_SAVED" 2>/dev/null || true; }
    [ -n "${WATCH_TIMER_PID:-}" ] && kill "$WATCH_TIMER_PID" 2>/dev/null || true
    [ -n "${WORKER_COMPACT_TIMER_PID:-}" ] && kill "$WORKER_COMPACT_TIMER_PID" 2>/dev/null || true
    [ -n "${AUTO_COMPACT_POLL_TIMER_PID:-}" ] && kill "$AUTO_COMPACT_POLL_TIMER_PID" 2>/dev/null || true
    [ -n "${COORD_RECYCLE_TIMER_PID:-}" ] && kill "$COORD_RECYCLE_TIMER_PID" 2>/dev/null || true
    [ -n "${STALE_CHECK_PID:-}" ] && kill "$STALE_CHECK_PID" 2>/dev/null || true
    [ -n "${STALL_WAKE_TIMER_PID:-}" ] && kill "$STALL_WAKE_TIMER_PID" 2>/dev/null || true
    [ -n "${CAPACITY_WAKE_TIMER_PID:-}" ] && kill "$CAPACITY_WAKE_TIMER_PID" 2>/dev/null || true
    # issue #765: the split-mode tick loop only. A running work run is left to
    # finish on its own (it holds the lock and logs its own exit). It runs under
    # setsid, in a process group of its own, so neither this cleanup nor the
    # staleness self-restart's group kill (kill -KILL -$$) reaches it.
    [ -n "${SPLIT_LOOP_PID:-}" ] && kill "$SPLIT_LOOP_PID" 2>/dev/null || true
    # run_poll's own backgrounded sleep (issues #570/#571) — only set while
    # a tick is actually asleep, so this is a no-op the rest of the time.
    [ -n "${POLL_SLEEP_PID:-}" ] && kill "$POLL_SLEEP_PID" 2>/dev/null || true
    # WATCHER_ECHO_PID is the `while read` reader — the last stage of the
    # `tail | while` pipeline, and the only PID $! gives us for it. `tail`
    # itself is a separate direct child of this script (pipeline stages
    # aren't parent/child of each other), so it needs its own kill too —
    # otherwise it lingers until its next write hits the now-closed pipe.
    [ -n "${WATCHER_ECHO_PID:-}" ] && kill "$WATCHER_ECHO_PID" 2>/dev/null || true
    # Scoped to WATCHER_ECHO_PID (only runs if the pane-echo tail was
    # actually spawned) and matched by its exact args (-f against
    # EVENTS_LOG's path), not "-x tail" — so this can't collide with some
    # unrelated tail a future change might add as another direct child of
    # this script.
    [ -n "${WATCHER_ECHO_PID:-}" ] && pkill -P $$ -f "tail .* -F .*$EVENTS_LOG" 2>/dev/null || true
    # issue #296 self-review finding: this line was missing the `|| true`
    # every other line in this function already has. Under `set -e`, a
    # false `[ -n ... ]` test (seen_file unset — the inotify backend never
    # sets it at all, and run_poll only sets it inside its OWN process,
    # after the fork) made the whole `&&` list's exit status non-zero,
    # which never mattered while this function was ONLY ever invoked via
    # the EXIT/INT/TERM trap (the process is exiting either way at that
    # point) — but watcher_check_staleness (below) now also calls this
    # function directly, as a plain statement, BEFORE its own kill/exit
    # calls. Without this fix, that failing test aborted the whole calling
    # context right here under `set -e`, silently skipping every kill
    # below it — the stale-daemon self-check would log watch.stale_daemon
    # and print its shutdown banner, then keep running the stale code
    # forever, exactly the failure mode issue #296 exists to close.
    [ -n "${seen_file:-}" ] && rm -f -- "$seen_file" || true
    # issue #1201: release the one-watcher-per-project claim, but only if it is
    # still ours (a second watcher that exited 3 must not delete the holder's
    # claim). The staleness self-restart runs this BEFORE respawn-pane, so the
    # replacement normally finds no holder at all; the claim retry below is the
    # backstop for a kill that skips this (SIGKILL, tmux killing the pane first).
    if [ -n "${WATCH_SINGLETON_FILE:-}" ] && [ "$(cut -d' ' -f1 "$WATCH_SINGLETON_FILE" 2>/dev/null)" = "$$" ]; then
        rm -f -- "$WATCH_SINGLETON_FILE" 2>/dev/null || true
    fi
}
# issue #1308: record why the watcher exited, so a crash is distinguishable from
# Ctrl-C in events.log. The ERR trap only remembers the last failing command in the
# main shell (never prints, never alters control flow; failures already handled by
# if / || / && do not fire ERR; subshells and background children are skipped by the
# BASHPID test). on_exit then logs it as watch.crash when rc != 0 and no deliberate
# stop set WATCH_EXIT_REASON. rc 0 and paths that already logged watch.exit are quiet.
WATCH_EXIT_REASON=""
WATCH_LAST_FAIL=""
note_last_failure() {
    [ "${BASHPID:-}" = "$$" ] || return 0
    local cmd="${3:-}"
    cmd="${cmd//$'\n'/ }"
    WATCH_LAST_FAIL="line=${2:-?} cmd=${cmd:0:160}"
    return 0
}
trap 'note_last_failure "$?" "$LINENO" "$BASH_COMMAND"' ERR
on_exit() {
    local rc=$?
    trap - ERR
    if [ -n "$WATCH_EXIT_REASON" ]; then
        log_event watch.exit "reason=$WATCH_EXIT_REASON rc=$rc"
    elif [ "$rc" -ne 0 ]; then
        log_event watch.crash "rc=$rc last_failed_${WATCH_LAST_FAIL:-none}"
    fi
    cleanup_on_exit
}
trap on_exit EXIT
# INT/TERM get their own trap, calling exit explicitly, rather than
# sharing the bare `cleanup_on_exit` binding above (self-review on
# issues #570/#571): a trap that returns without exiting just resumes
# wherever the signal interrupted it — fine for the sleep window (#570's
# fix there relies on `wait`'s interrupted-by-signal return tripping this
# script's own `set -e` instead), but a TERM/INT landing while a tick is
# scanning (dispatch_claims/scan_outcomes, not sleeping) would otherwise
# get silently absorbed: cleanup_on_exit still kills the other timer
# PIDs, but the main loop just continues on to its next tick rather than
# exiting. An explicit `exit` closes that gap unconditionally — 130 for
# INT and 143 for TERM, the conventional 128+signal codes (self-review:
# a single shared `exit 143` for both would make a Ctrl-C'd watcher
# report the wrong signal to anything checking its exit status). This
# also means cleanup_on_exit runs a second time via the EXIT trap this
# exit itself triggers — new to this script, but harmless, since every
# kill in it is already a no-op on an already-dead PID. (Not the same as
# watcher_check_staleness below, which calls cleanup_on_exit once and
# then SIGKILLs — SIGKILL skips traps entirely, so that path never
# re-enters cleanup_on_exit a second time.)
# issue #756: a Ctrl-C or `kill` is a deliberate stop; leave a marker so
# watcher-check.sh does not report it as a crash. SIGKILL, SIGHUP (tmux pane
# or session killed) and the stale-code self-shutdown leave none, so those warn.
mark_deliberate_stop() { : > "$PROJECT_DIR/.swarm/watcher-stopped" 2>/dev/null || true; }
trap 'WATCH_EXIT_REASON=sigint; mark_deliberate_stop; cleanup_on_exit; exit 130' INT
trap 'WATCH_EXIT_REASON=sigterm; mark_deliberate_stop; cleanup_on_exit; exit 143' TERM
# issue #1308: a killed tmux pane/session sends HUP. Same exit as the default, but
# logged; no watcher-stopped marker, so watcher-check.sh still warns.
trap 'WATCH_EXIT_REASON=sighup; cleanup_on_exit; exit 129' HUP

# Shared state
# issue #459: the outcome and outbox-message doorbell clocks were separate
# globals (LAST_WAKE / LAST_MSG_WAKE) until this issue collapsed them into
# one on-disk clock, COORD_WAKE_LAST_FILE — see wake_clock_get.
#
# The #129 argument for keeping them apart was that an outbox-message wake
# must not be swallowed by a just-fired outcome wake, since the two carried
# DIFFERENT prompts and the outcome's top-up prompt said nothing about
# outboxes. That argument died with #430: both paths now paste the identical
# one-line inbox doorbell, and the payload that used to differ lives in
# coord-inbox/ where the coordinator reads every item regardless of which
# trigger rang. Two clocks simply meant two sources could each ring inside
# the same 30s window — half the "wake storm" the operator reported.
#
# issue #392's activity clock deliberately stays separate below, and is NOT
# a doorbell clock: activity-poll findings are inbox-only and never ring, so
# what it debounces is the inbox WRITE. Folding it in would let an unrelated
# doorbell suppress a payload write and lose content outright — the opposite
# of what the doorbell clocks do, which is delay a regenerable nudge.
LAST_ACTIVITY_WAKE=0
# Moving cursor for activity_poll_pass's gh search queries — "what went
# terminal since this timestamp". Starts at watcher-boot time deliberately:
# this feature exists to catch operator actions taken WHILE the watcher is
# running that nothing else notices, not to backfill history from before it
# started (older history, if still relevant, is what the coordinator's last
# triage before this watcher started already had a chance to see).
LAST_ACTIVITY_POLL_TS="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"

# issue #392: ACTIVITY_POLL_OVERLAP_SECS makes activity_poll_pass's cursor
# windows overlap slightly (tolerating gh search-index lag), so the same
# merged PR / closed issue can legitimately turn up in two consecutive
# polls. These dedup maps (keyed by PR/issue number, process-local like
# every other timer-loop dedup state here) make sure it's only ever
# announced once.
declare -A ACTIVITY_ANNOUNCED_PR=()
declare -A ACTIVITY_ANNOUNCED_ISSUE=()

# issue #1203: cursor + dedup for oob_merge_alert_pass. Same boot-time start as
# LAST_ACTIVITY_POLL_TS (no backfill of merges from before the watcher ran).
LAST_OOB_MERGE_TS="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
declare -A OOB_MERGE_ALERTED=()

# issue #225: dedups the watch.pr_poll reason=orphan_no_window log line so a
# window-less worktree with a terminal PR gets logged once, not every
# WATCH_PR_POLL_SECS tick forever. Keyed by issue number; cleared in
# pr_poll_pass once the worktree directory is gone (reaped, or never
# provisioned here) so a future worktree reusing the same issue number isn't
# permanently suppressed.
declare -A ORPHAN_PR_LOGGED=()

# issue #475: same dedup shape as ORPHAN_PR_LOGGED above, for maybe_run_check's
# followup_brief_postdates_pr skip — see that call site's own comment.
declare -A FOLLOWUP_SKIP_LOGGED=()

# issue #298: dedups bg_violation_sweep_pass's outbox drop + log line so a
# worker window with a still-open background shell doesn't get a fresh
# violation message every WATCH_BG_VIOLATION_SWEEP_SECS tick forever. Keyed
# by window name; cleared as soon as a sweep no longer matches
# WATCH_BG_VIOLATION_PATTERN on that window's pane, so a later, genuinely
# new occurrence re-fires instead of staying permanently suppressed.
declare -A BG_VIOLATION_LOGGED=()

# issue #467: same dedup shape as BG_VIOLATION_LOGGED above, for
# timeout_retry_sweep_pass. Keyed by window name; cleared once a sweep's
# WATCH_TIMEOUT_RETRY_PATTERN count on that window's pane drops back under
# WATCH_TIMEOUT_RETRY_MIN_COUNT, so a later, genuinely new retry-loop episode
# re-fires instead of staying permanently suppressed.
declare -A TIMEOUT_RETRY_LOGGED=()

# issue #439: worktree_vanish_sweep_pass's own inventory — dir -> epoch it
# was last confirmed present. Seeded whole on the first tick (WT_INVENTORY_
# SEEDED below) so a worktree already gone before the watcher started is
# never treated as "vanished"; this sweep only catches a disappearance that
# happens WHILE the watcher is running and watching for it.
declare -A KNOWN_WORKTREE_SEEN=()
WT_INVENTORY_SEEDED=0

# issue #448: stranded_brief_sweep_pass's dedup — keyed by issue number,
# same idiom as ORPHAN_PR_LOGGED above. Set once a coord-inbox entry has
# been written for that issue's stranded queue; cleared the moment either
# condition resolves (a live iss-N window reappears — re-provisioned — or
# the queue drains — archived), so a future re-strand of the same issue
# number reports again instead of staying permanently suppressed.
declare -A STRANDED_BRIEF_LOGGED=()

# issue #756: watcher_sibling_sweep_pass's dedup, keyed by sibling project
# dir. Cleared once that sibling stops being reported (watcher back, silenced
# or no recent workers), so a later death notes again.
declare -A SIBLING_DEAD_LOGGED=()
# issue #1143: the "reported dead" memory above is in-process, so the first sibling
# sweep after a watcher restart rescans recent watcher_dead notes (see
# sibling_back_restart_scan). 1 once that scan ran.
SIBLING_BACK_SCANNED=0

# issue #899: runner_health_sweep_pass's dedup, keyed "<check>:<repo>:<runner>".
# Dropped once ci-runner-health.sh stops reporting that finding, so a later
# outage notes again.
declare -A RUNNER_HEALTH_LOGGED=()
# issue #899: same hand-off for runner_offline notes (sweep in the timer loop, ring in the capacity loop).
RUNNER_OFFLINE_RING_DIR="$PROJECT_DIR/.swarm/runner-offline-ring-pending"

# issue #635: ready_sweep_pass's stale-wait dedup, keyed "<pr>:<trigger>".
# Dropped once ready-sweep.sh stops reporting that pair (Next line rewritten,
# or the PR left draft), so a later re-occurrence notes again.
declare -A STALE_WAIT_NOTED=()

# issue #729: ready_sweep_pass's ci-failing dedup, keyed "<pr>:<sha>" (a new
# head sha after a fix push that is red again notes again).
declare -A CI_FAILING_NOTED=()

# issue #817: ready_sweep_pass's ci-cancelled dedup, keyed "<pr>:<sha>": one inbox
# note per cancelled draft head (a re-run that is cancelled again on a new sha notes again).
declare -A CI_CANCELLED_NOTED=()

# issue #757: ready_sweep_pass's parked-green dedup, keyed "<pr>:<sha>": one
# inbox note per head sha of a banner-less green draft.
# Also its banner-retry-failure dedup, keyed "<pr>:<exit>" (RETRY_FAILED_NOTED).
declare -A PARKED_GREEN_HANDLED=()
declare -A RETRY_FAILED_NOTED=()

# issue #468: a check-fail retry (or any later reconciliation in
# worker-listener.sh's write_outcome()) can flip a task's outcome level
# after its FIRST record already fired a real coord.wake — the corrected
# record lands under a DIFFERENT filename (.ok.json <-> .err.json;
# write_outcome's own stale-file cleanup leaves only the new one on disk),
# which both backends' create/moved_to-or-new-path detection sees as a
# brand new outcome. Keyed by task_id (not path — the whole point is
# recognizing the SAME brief under its two possible filenames) so on_outcome
# can tell "first completion" from "correction of one already announced"
# and fire a real coordinator wake only for the former — see on_outcome's
# own comment for what still happens on a correction. Process-local, same
# as every other timer-loop dedup map here; unbounded growth over a long
# watcher lifetime is the same accepted tradeoff ACTIVITY_ANNOUNCED_PR/
# _ISSUE above already make.
declare -A OUTCOME_TASK_ANNOUNCED=()

# is_own_worktree_dir <dir>
#
# issue #357: the directory-level primitive behind is_our_worktree below —
# extracted so any pass that builds a "$WORKSPACE/wt-issue-N" path (from a
# tmux window name or a gh PR branch, both of which are trustworthy on
# their own) can verify the RESULT of pasting that onto $WORKSPACE before
# treating it as this project's own. $WORKSPACE can be a parent directory
# shared with sibling projects' swarms under flat grouping (e.g.
# /opt/work/ holding wt-issue-* worktrees for several unrelated repos), so
# a same-numbered foreign worktree can otherwise be mistaken for this
# project's — see is_our_worktree's header for the sibling-repo scenario
# this was first written for.
#
# Returns 0 if $dir is registered as a worktree of $PROJECT_DIR's git.
#
# Fail-open policy: if `git worktree list` errors out (PROJECT_DIR isn't a
# git repo, git missing, etc.), we treat all dirs as ours. Preserves the
# pre-patch behavior for non-git or broken-install setups — the filter
# only adds scoping when it can verify scoping.
is_own_worktree_dir() {
    local dir="$1"
    local wt_list
    wt_list="$(git -C "$PROJECT_DIR" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2}')" || return 0
    [ -z "$wt_list" ] && return 0

    # issue #941: compare resolved paths. A WORKSPACE reached through a symlink
    # (/opt/work/x-worktrees -> /mnt/wd1t/worktrees/...) never string-matches
    # git's resolved list, so every listener event was skipped as foreign_worktree.
    grep -Fxq "$dir" <<< "$wt_list" && return 0
    local rdir rline
    rdir="$(realpath -m -- "$dir" 2>/dev/null)" || return 1
    while IFS= read -r rline; do
        [ "$(realpath -m -- "$rline" 2>/dev/null)" = "$rdir" ] && return 0
    done <<< "$wt_list"
    return 1
}

# is_our_worktree <outcome-path>
#
# Filter cross-talk from sibling repos that share the same WORKSPACE parent
# (e.g., /opt/work/oconeco/ holds wt-issue-* worktrees for fand-guide,
# fand-etl, fand-app, fand-poc). Without this filter, a worker finishing in
# any sibling repo wakes EVERY coordinator running under the same parent.
#
# Returns 0 (caller treats as "ours, fire") if the outcome's containing
# worktree is registered with $PROJECT_DIR's git. Returns 1 otherwise.
is_our_worktree() {
    local path="$1"
    local worktree_root
    # Strip the "/.swarm/tasks/done/<file>.json" (outcome), "/.swarm/tasks/
    # outbox/<file>.md" (worker message, issue #129), or "/.swarm/tasks/
    # claims/<file>.claim" (worker-listener.sh self-heal marker, issue #506)
    # suffix to get the worktree root.
    worktree_root="$(echo "$path" | sed -E 's%/\.swarm/tasks/(done|outbox|claims)/[^/]+$%%')"
    is_own_worktree_dir "$worktree_root"
}

# own_wt_dir_for_issue <issue>
#
# issue #357: resolves the worktree directory for a LOCAL issue number
# (parsed from this project's own tmux window name "iss-N", or from a `gh
# pr list` branch on THIS project's repo — both trustworthy on their own).
# The risk is the next step: string-pasting the issue number onto
# $WORKSPACE, which is shared with sibling projects under flat grouping
# (see is_own_worktree_dir above). Verifies the resulting path before
# handing it back, so callers never act on a same-numbered foreign
# worktree. Echoes the path and returns 0 on success; returns 1 (echoing
# nothing) when there's no such directory, or it exists but belongs to a
# different project's git.
own_wt_dir_for_issue() {
    local issue="$1" wt_dir
    wt_dir="$WORKSPACE/wt-issue-$issue"
    [ -d "$wt_dir" ] || return 1
    is_own_worktree_dir "$wt_dir" || return 1
    echo "$wt_dir"
}

# own_worktree_dirs_for_scan <project_dir>
#
# Fail-open wrapper around swarm_own_worktree_dirs() for the live watcher's
# outcome/outbox scan (run_poll's scan_outcomes below). swarm_own_worktree_dirs()
# is deliberately fail-QUIET (see its header in _load-env.sh) — the right
# default for a cold CLI listing about to act on the result, but wrong here:
# "no worktrees exist yet" and "git failed against $project_dir" must never
# look the same, because the watcher's whole job is to not miss events.
# Falls back to the pre-#357 raw glob (matching is_own_worktree_dir's own
# documented fail-open policy, used by every other polling pass in this
# file) instead of silently scanning nothing forever. Real production
# PROJECT_DIR is always a git checkout — this only guards a broken-install
# or non-git edge case.
own_worktree_dirs_for_scan() {
    local project_dir="$1" dirs
    dirs="$(swarm_own_worktree_dirs "$project_dir")"
    if [ -n "$dirs" ]; then
        printf '%s\n' "$dirs"
        return 0
    fi
    git -C "$project_dir" rev-parse --git-common-dir >/dev/null 2>&1 && return 0

    local cand
    shopt -s nullglob
    for cand in "$WORKSPACE"/wt-issue-*/; do
        echo "${cand%/}"
    done
    shopt -u nullglob
}

# outcome_path_issue <outcome-path>
#
# Issue number for a done/*.{ok,err}.json path. Prefers the path's own
# "wt-issue-<N>" directory segment — always present for any outcome file
# that reached here (every own-worktree layout in this codebase is
# WORKSPACE/wt-issue-<N>/...) — over the OLD convention of parsing the
# FILENAME's trailing "-<issue>" before .ok/.err.json.
#
# issue #451 self-review finding: that filename-trailing-digits parse was
# only ever reliable because #314's synth_outcome (removed by this PR)
# defensively appended "-$issue" to every filename it wrote, using the
# issue number it was called with directly — never by parsing task_id.
# scripts/task-done.sh and worker-listener.sh's write_outcome() both use
# the BARE task_id with no such suffixing (matching write_outcome's own
# long-standing convention, unchanged by this PR) — a task_id that
# doesn't happen to end in "-<issue>" (requeue.sh's <wt-path> form, or
# provision-worker.sh's "-2"/"-3" collision suffix landing AFTER the
# issue number) parses wrong under the old filename-only method. The path
# itself was always the more reliable source and needs no writer-side
# change to fix.
outcome_path_issue() {
    local path="$1"
    local issue
    issue=$(printf '%s' "$path" | sed -nE 's#.*/wt-issue-([0-9]+)/.*#\1#p')
    if [ -z "$issue" ]; then
        # Fallback for a path shape that doesn't match the convention at
        # all (e.g. a test fixture) — the old filename-trailing-digits parse.
        issue=$(basename "$path" | sed -E 's/.*-([0-9]+)\.(ok|err)\.json$/\1/')
    fi
    printf '%s' "$issue"
}

# outcome_path_task_id <outcome-path>
#
# The bare task_id an outcome path was written under — the filename minus
# its .ok.json/.err.json suffix. Both scripts/task-done.sh and
# worker-listener.sh's write_outcome() name every outcome file
# "${TASK_ID}.${outcome}.json" with no other decoration (see
# outcome_path_issue's comment above), so this is a plain suffix strip, not
# a guess. Used by on_outcome (issue #468) to recognize a check-fail retry's
# corrected record — a DIFFERENT filename from the same task_id's earlier
# provisional one — as a correction of an already-announced completion
# rather than a brand new one.
outcome_path_task_id() {
    local base
    base="$(basename "$1")"
    base="${base%.ok.json}"
    base="${base%.err.json}"
    printf '%s' "$base"
}

# dispatch_outcome <outcome-path>
#
# Wrapper around on_outcome that applies the is_our_worktree filter.
# Used by both inotify and poll backends so the scoping logic lives in
# exactly one place.
dispatch_outcome() {
    local path="$1"
    if is_our_worktree "$path"; then
        on_outcome "$path"
    else
        log_event worker.finish.skip "issue=$(outcome_path_issue "$path") reason=foreign_worktree path=$path"
    fi
}

# dispatch_message <outbox-message-path>
#
# (issue #129) Outbox counterpart of dispatch_outcome: same is_our_worktree
# scoping, routed to on_message. Used by both backends.
dispatch_message() {
    local path="$1"
    if is_our_worktree "$path"; then
        on_message "$path"
    else
        local issue
        issue=$(msg_issue "$path")
        log_event worker.message.skip "issue=$issue reason=foreign_worktree path=$path"
    fi
}

# dispatch_selfheal_claim <claim-marker-path>
#
# (issue #506) Counterpart of dispatch_outcome/dispatch_message for
# worker-listener.sh's own self-heal claims directory
# (.swarm/tasks/claims/*.claim) — see on_selfheal_claim for what this
# records and why. Same is_our_worktree scoping as the other two dispatch_*
# wrappers, so a sibling project's worktree sharing the same WORKSPACE
# parent under flat grouping can't forge an event into THIS project's
# events.log. Used by both the inotify and poll backends.
dispatch_selfheal_claim() {
    local path="$1"
    if is_our_worktree "$path"; then
        on_selfheal_claim "$path"
    else
        log_event worker.listener.selfheal.skip "issue=$(outcome_path_issue "$path") reason=foreign_worktree path=$path"
    fi
}

# on_selfheal_claim <claim-marker-path>
#
# (issue #506) worker-listener.sh's ordinary self-heal path — an idle
# listener (or one draining several queued briefs back-to-back) claiming
# the next brief on its own and starting a fresh interactive session seeded
# with it, independent of this script's own maybe_worker_deliver_brief
# auto_deliver (which already logs worker.deliver.ok/.attempt for the
# different "stuck inside a live CLI session" case — see that function's
# header and worker_deliver_detect_claim's header for why it deliberately
# does not cover this one too) — had no events.log record of its own:
# worker-listener.sh runs fully inside its own worktree's sandboxed
# container, which never mounts $PROJECT_DIR (see #514), so it cannot call
# log_event directly. It drops a cheap marker in its own worktree instead
# (record_selfheal_claim() in worker-listener.sh); this forwards it.
#
# The marker's own claimed-at content isn't threaded through — log_event
# always stamps "now" — but run_poll/run_inotify pick the marker up within
# a few seconds of its creation, comfortably inside
# WORKER_HUMAN_PASTE_GRACE_SECS, so the forwarded event still lands close
# enough to the actual paste for watcher_paste_epochs' purpose. The marker
# is deleted once logged: it's a one-shot handoff buffer, never a second
# copy of the event record that could drift from events.log.
on_selfheal_claim() {
    local path="$1"
    local issue task_id
    issue=$(outcome_path_issue "$path")
    task_id=$(basename "$path" .claim)
    log_event worker.listener.selfheal "issue=$issue task_id=$task_id"
    # issue #594: the listener just claimed a NEW brief on its own — the
    # window is busy again, not "done" or "awaiting merge" any more. See
    # provision-worker.sh's and requeue.sh's identical clear calls for the
    # other two ways a worker picks up a new brief (an operator/coordinator
    # dispatch, rather than this self-heal path).
    clear_window_flag "iss-$issue" "📬" "new_brief_claimed task_id=$task_id"
    clear_window_flag "iss-$issue" "👀" "new_brief_claimed task_id=$task_id"
    clear_window_flag "iss-$issue" "✅" "new_brief_claimed task_id=$task_id"
    clear_window_flag "iss-$issue" "❌" "new_brief_claimed task_id=$task_id"
    rm -f "$path" 2>/dev/null || true
}

# msg_issue <outbox-message-path> — issue number from the worktree dir name
# (wt-issue-42/... -> 42; "?" when the path doesn't match, e.g. custom
# worktree layouts).
msg_issue() {
    local n
    n=$(echo "$1" | sed -nE 's|.*/wt-issue-([0-9]+)/.*|\1|p')
    echo "${n:-?}"
}

# cleanup_eligible_workers
#
# Full reap of workers whose PR has reached a reap-eligible terminal GitHub
# state, per WATCHER_AUTOCLOSE_MODE (issue #237): MERGED only (mode=merged,
# default), or MERGED *or* CLOSED (mode=finalized). Kills the tmux window,
# removes the worktree, deletes the local branch. Called inside on_outcome
# (after debounce passes, before coord.wake) so freed slots show up in the
# coordinator's window/alive count on its next wake.
#
# Uses $AUTOCLOSE_PR_FLAG (--merged-only or --pr-finalized, derived from
# WATCHER_AUTOCLOSE_MODE above) + --with-worktree. In finalized mode,
# CLOSED-without-merge is treated as terminal because the human explicitly
# said "not this work" — keeping the listener parked just burns a slot.
# Recovery is cheap if the closure was accidental: kill-worktree.sh only
# deletes the LOCAL branch (never pushes a delete), so origin/fix/issue-N
# survives and `gh pr reopen N` restores the PR. In the default merged mode,
# CLOSED-without-merge is left alone entirely (window + worktree intact) so
# the operator can inspect it before it vanishes.
#
# OPEN PRs and "no PR yet" cases are always left untouched, regardless of
# mode — those represent work the user may still want to land or babysit.
#
# This is the smooth-flow contract: PR reaches a terminal state -> watcher
# reaps everything -> slot fully free for the next dispatch. No manual
# scripts.
#
# Failures are non-fatal — the watcher's job is wake the coordinator, and
# the coordinator can still JIT-reap and/or report cap-reached if cleanup
# didn't fire.
#
# trigger (default "outcome"): who called us, for the events.log line.
# "outcome" = fired from on_outcome (a new outcome.json arrived); "pr_poll"
# = fired from the WATCH_PR_POLL_SECS backstop (issue #119) — same cleanup,
# different reason it ran.
cleanup_eligible_workers() {
    local trigger="${1:-outcome}"
    local dry_arg=""
    [ "$DRY_RUN" = "1" ] && dry_arg="--dry-run"

    # Capture stdout to count kills from the "Done. Closed N window(s)."
    # summary — per-target detail is kill-finished-workers.sh's own
    # reap.window events, so this line only carries the aggregate. A pass
    # that killed nothing is not logged (killed=0 heartbeats used to be
    # ~95% of events.log — the watch.pr_poll line already records that the
    # backstop fired); dry runs are always logged for visibility.
    local kf_out killed
    kf_out="$("$KILL_FINISHED" --idle-min 0 "$AUTOCLOSE_PR_FLAG" --with-worktree --yes $dry_arg 2>&1 || true)"
    killed="$(sed -nE 's/^Done\. Closed ([0-9]+) window\(s\)\.$/\1/p' <<<"$kf_out" | tail -1)"
    killed="${killed:-0}"
    if [ "$killed" != "0" ] || [ "$DRY_RUN" = "1" ]; then
        log_event watch.autoclose "trigger=$trigger mode=${WATCHER_AUTOCLOSE_MODE}+worktree dry_run=$DRY_RUN killed=$killed"
    fi
}

# Portable mtime (epoch seconds). GNU coreutils first, BSD fallback. Mirrors
# reap-orphan-worktrees.sh's mtime_epoch — kept local since scripts here are
# self-contained (see scripts/README.md). Also used below by
# probe_ctx_used for the auto-compact probe's staleness check.
mtime_epoch() {
    stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null
}

# Portable ctime (epoch seconds — "last metadata change", GNU %Z / BSD %c).
# Deliberately distinct from mtime_epoch: a same-filesystem `mv` (rename(2))
# preserves a file's mtime (content unchanged) but always bumps its ctime,
# which is exactly what worker_current_task_terminal()'s issue #370 fallback
# needs — "when was this brief actually claimed into processing/", not "when
# was its content last written" (those can be far apart for a brief that sat
# queued in inbox/ for a while before being claimed).
ctime_epoch() {
    stat -c %Z "$1" 2>/dev/null || stat -f %c "$1" 2>/dev/null
}

# --- Stale-daemon self-check (issue #296) -----------------------------------
#
# WATCHER_SELF_PATH/WATCHER_LAUNCH_MTIME capture this script's own identity
# (resolved real path + on-disk mtime) once, here at startup. watcher_is_stale
# (below, polled periodically by run_stale_check_loop) re-reads the CURRENT
# mtime of that same path and compares — a mismatch means the file was
# rewritten on disk since this bash process parsed it into memory, and
# THIS process's function bodies are the un-rewritten ones; there is no way
# to make an already-running interpreter start executing new code for an
# already-defined function. Deliberately mtime, not a content hash: enough
# to detect "the file changed underneath me" without a sha256sum dependency,
# and a false positive (e.g. a no-op touch) just costs one harmless restart.
#
# Also written to WATCHER_STATE_FILE so `coordinator-watch.sh --check-stale`
# (see USAGE in the header comment) can answer "is my watcher stale?" from a
# second terminal without touching this live process.
WATCHER_SELF_PATH="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
# issue #1013: staleness is the newest mtime across this script AND the
# scripts/_*.sh helpers it sources, so a merged helper fix (e.g. _load-env.sh)
# also trips the check. A touched-but-unsourced helper costs one harmless respawn.
watcher_code_mtime() {
    local f m newest=0
    # #1128: the project's .swarm/.env counts too: the watcher loads env once at
    # start, so an edited backend switch (NEEDS_YOU_BACKEND, CMINDER_EVENTS) only
    # reaches it through a respawn.
    for f in "$WATCHER_SELF_PATH" "${SCRIPT_DIR:-$(dirname "$WATCHER_SELF_PATH")}"/_*.sh "${PROJECT_DIR:-/nonexistent}/.swarm/.env"; do
        [ -f "$f" ] || continue
        m="$(mtime_epoch "$f" 2>/dev/null)" || continue
        if [ -n "$m" ] && [ "$m" -gt "$newest" ]; then newest="$m"; fi
    done
    echo "$newest"
}
WATCHER_LAUNCH_MTIME="$(watcher_code_mtime)"
[ -n "$WATCHER_LAUNCH_MTIME" ] || WATCHER_LAUNCH_MTIME=0
WATCHER_STARTED_AT="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
# issue #366 Part A: epoch twin of WATCHER_STARTED_AT above, so
# stall_wake_pass has a real baseline for "quiet since when" on a freshly
# started watcher — wake_clock_get fails open to 0 ("no wake ever"), which
# would otherwise read as quiet since the Unix epoch and fire on the very
# first tick regardless of STALL_WAKE_SECS.
#
# This ONLY covers that true-zero case. COORD_WAKE_LAST_FILE (issue #456) is
# deliberately NOT reset here and survives a watcher restart, so a watcher
# that restarts after a genuinely long quiet stretch can still fire on its
# very first tick post-restart — same as the debounce clock it shares the
# file with. That is intended, not a bug: "no wake of any kind for
# STALL_WAKE_SECS" is meant to span restarts, not be reset by them.
WATCHER_STARTED_AT_EPOCH="$(date +%s)"
WATCHER_STATE_FILE="$PROJECT_DIR/.swarm/coordinator-watch.state"
{
    printf 'pid=%s\n' "$$"
    printf 'started_at=%s\n' "$WATCHER_STARTED_AT"
    printf 'script_path=%s\n' "$WATCHER_SELF_PATH"
    printf 'script_mtime_at_launch=%s\n' "$WATCHER_LAUNCH_MTIME"
} > "$WATCHER_STATE_FILE" 2>/dev/null || true
# issue #756: a running watcher supersedes any earlier planned or deliberate
# stop (watcher-check.sh reads these markers to tell a stop from a crash).
rm -f "$PROJECT_DIR/.swarm/watcher-stopped" "$PROJECT_DIR/.swarm/watcher-paused" 2>/dev/null || true

# watcher_is_stale
#
# Pure predicate, no side effects: rc0 (stale) when the on-disk mtime of
# this script no longer matches what it was at launch, rc1 (fresh)
# otherwise. Split out from watcher_check_staleness below so the detection
# logic is unit-testable without also triggering the shutdown side effects.
watcher_is_stale() {
    local current_mtime
    current_mtime="$(watcher_code_mtime 2>/dev/null || echo 0)"
    [ -n "$current_mtime" ] || current_mtime=0
    [ "$current_mtime" != "$WATCHER_LAUNCH_MTIME" ]
}

# watcher_check_staleness
#
# Called periodically from run_stale_check_loop's own background process.
# On staleness (watcher_is_stale above), logs watch.stale_daemon with both
# mtimes, then shuts the ENTIRE daemon down — every timer loop, not just
# this one — rather than trying to hot-reload (not possible from inside a
# running bash process). $$ here still refers to the top-level watcher
# process's PID even though this function runs inside a backgrounded child
# (bash's `&`/subshell forking never changes what $$ reports — only
# $BASHPID does — so this is the same PID cleanup_on_exit's own kills use
# elsewhere in this file).
#
# Uses SIGKILL, not SIGTERM — deliberately, after a code-review-caught bug
# in an earlier version of this function proved a caught SIGTERM
# insufficient here. At the time, this script installed a single
# `trap cleanup_on_exit EXIT INT TERM` (near the top), and cleanup_on_exit
# — by design also reused as the plain graceful-shutdown EXIT trap — never
# called `exit` itself, so a caught SIGTERM just ran the trap and resumed
# whatever was interrupted; the poll backend's bare `while true` loop
# didn't even notice its `sleep` was cut short. Issues #570/#571 split that
# into a plain `trap cleanup_on_exit EXIT` plus separate INT/TERM traps
# that call `exit` explicitly, so a caught SIGTERM now does reliably exit.
# SIGKILL is kept here anyway, for reasons independent of that history: it
# cannot be caught, blocked, or ignored, so this path keeps working even
# if a future edit to the INT/TERM trap reintroduces a no-exit gap, and it
# lets the GROUP form below (`-$$`)
# additionally reaps whichever foreground child (sleep/find/inotifywait) is
# currently blocking run_poll/run_inotify in the same shot, rather than
# orphaning it; the direct-PID form right after is a redundant, harmless
# backstop in case `-$$` somehow doesn't resolve to this process's own
# group. cleanup_on_exit() is called directly BEFORE either kill — SIGKILL
# skips traps entirely, so this is the only chance for sibling timer loops
# (WATCH_TIMER_PID etc.) to be reaped; without it they'd be orphaned rather
# than cleaned up, even though the group-kill below would still catch any
# of them that happen to share this process group. Before #405,
# this relied on something else — a human or the coordinator — noticing the
# resulting dead pane and re-running llm-start.sh to get a fresh process
# running the current code; see WATCHER_STALE_CHECK's header comment for the
# incident that closed (fand-etl went wake-dead for ~2 days) and
# WATCHER_STALE_RESPAWN's header comment (just above) for the tmux
# respawn-pane call this function now attempts first, and --check-stale for
# a cheap way to notice a dead watcher without waiting on the pane.
watcher_check_staleness() {
    [ "$WATCHER_STALE_CHECK" = "1" ] || return 0
    watcher_is_stale || return 0
    local current_mtime
    current_mtime="$(watcher_code_mtime 2>/dev/null || echo 0)"
    [ -n "$current_mtime" ] || current_mtime=0
    log_event watch.stale_daemon "script=$WATCHER_SELF_PATH launch_mtime=$WATCHER_LAUNCH_MTIME current_mtime=$current_mtime pid=$$ started_at=$WATCHER_STARTED_AT"
    echo "[$(date +%T)] STALE DAEMON: $WATCHER_SELF_PATH or a scripts/_*.sh helper changed on disk since this watcher started ($WATCHER_STARTED_AT, mtime $WATCHER_LAUNCH_MTIME -> $current_mtime)."
    cleanup_on_exit
    # issue #405 — respawn our own pane before the unconditional kill below,
    # so the current code comes back up in seconds instead of leaving the
    # pane dead until a human (or a fresh llm-start.sh run) notices. See
    # WATCHER_STALE_RESPAWN's header comment for why this is safe (state is
    # always re-derived at startup) and why the kill below still always runs
    # regardless — this is a best-effort head start, not a replacement for
    # the backstop.
    if [ "$WATCHER_STALE_RESPAWN" = "1" ] && [ -n "${TMUX_PANE:-}" ] && command -v tmux >/dev/null 2>&1; then
        echo "[$(date +%T)] Respawning pane $TMUX_PANE so the current code restarts automatically — no human action needed."
        # Logged AFTER the call, keyed on ITS exit status — not unconditionally
        # before — so watch.stale_daemon_respawn is a claim the pane actually
        # came back, not just that a respawn was attempted (self-review
        # finding: a gone/stale pane id or a dead tmux server exits non-zero
        # here, and the earlier unconditional log line made that look
        # identical to success in events.log).
        if tmux respawn-pane -k -t "$TMUX_PANE" 2>/dev/null; then
            log_event watch.stale_daemon_respawn "pane=$TMUX_PANE pid=$$"
        else
            log_event watch.stale_daemon_respawn_failed "pane=$TMUX_PANE pid=$$"
            echo "[$(date +%T)] Respawn attempt failed — the pane may stay dead. Re-run llm-start.sh (WATCH=1, the default) if it does."
        fi
    else
        echo "[$(date +%T)] Shutting down so a fresh process can pick up the current code — re-run llm-start.sh (WATCH=1, the default) to restart the watcher."
    fi
    kill -KILL -$$ 2>/dev/null || true
    kill -KILL "$$" 2>/dev/null || true
    exit 0
}

# run_stale_check_loop
#
# Own background process (issue #296), started unconditionally whenever
# WATCHER_STALE_CHECK=1 — unlike run_watch_timer_loop/run_worker_compact_loop/
# run_auto_compact_poll_loop above, which only start when their own feature
# is enabled, this one must keep running regardless of which OTHER features
# are on, since a stale daemon can misapply any of this file's logic, not
# just auto-compact.
run_stale_check_loop() {
    while true; do
        sleep "$WATCHER_STALE_CHECK_SECS"
        watcher_check_staleness
    done
}

# worktree_birth_path <worktree-dir>
#
# issue #232: the worktree ROOT directory's mtime bumps on every direct
# child create/rename/delete — .agent-task.md rewrites, build/.gradle
# creation, status-file writes — so any worker activity after the PR opens
# makes the root look "born" later than it really was, permanently
# defeating pr_predates_worktree below. `<worktree>/.git` is a FILE (not a
# dir) for a worktree checkout, written once by `git worktree add` and
# never touched again by normal work, so its mtime is a stable proxy for
# "when this worktree was born." Falls back to the worktree dir itself if
# that file is somehow absent (e.g. a non-worktree checkout in tests).
worktree_birth_path() {
    local wt_dir="$1"
    if [ -f "$wt_dir/.git" ]; then
        printf '%s/.git' "$wt_dir"
    else
        printf '%s' "$wt_dir"
    fi
}

# pr_predates_worktree <created_at-iso8601> <worktree-dir>
#
# issue #185: `gh pr list --state all` returns every PR that ever existed
# for a branch name — a recycled branch name whose previous PR is
# MERGED/CLOSED makes a freshly provisioned worktree on that branch look
# "finalized" to pr_poll_pass below, even though the terminal PR predates
# this worktree entirely (observed: a worker reaped 3s after provisioning
# because an old closed PR on the same branch name was still terminal).
# Compares the PR's createdAt against the worktree's birth timestamp (see
# worktree_birth_path — issue #232 moved this off the root dir's unstable
# mtime; same fix applied to kill-finished-workers.sh's
# pr_is_merged/pr_is_finalized).
#
# Fails CLOSED (i.e. "does NOT predate", not stale) whenever either
# timestamp can't be resolved, so a parsing hiccup falls back to the
# pre-#185 behavior (treat the terminal PR as reap evidence) rather than
# silently suppressing a legitimate reap forever.
pr_predates_worktree() {
    local created_at="$1" wt_dir="$2"
    [ -n "$created_at" ] && [ -d "$wt_dir" ] || return 1
    local pr_epoch wt_epoch
    pr_epoch=$(date -d "$created_at" +%s 2>/dev/null) || return 1
    [ -n "$pr_epoch" ] || return 1
    wt_epoch=$(mtime_epoch "$(worktree_birth_path "$wt_dir")") || return 1
    [ -n "$wt_epoch" ] || return 1
    [ "$pr_epoch" -lt "$wt_epoch" ]
}

# followup_brief_postdates_pr <pr-created_at-iso8601> <worktree-dir>
#
# issue #475: the mirror image of pr_predates_worktree above. That guard
# asks "did this PR predate the worktree" (a recycled branch name); this
# one asks "was the CURRENT processing/ brief claimed after this PR
# already existed" — a coordinator-queued follow-up brief against an
# already-open PR (e.g. "fix this merge conflict"), still mid-flight, whose
# PR head hasn't moved yet. maybe_run_check's PR-open backstop only reaches
# its synthesized-task_id path when the worktree has NO status file at all
# (see its own header) — exactly the state a follow-up brief is in before
# the worker reaches ready-for-review — so without this guard "any branch
# with a PR at all counts as done" (pr_poll_pass's own header) fires a
# check-on-done run against a tree the worker hasn't finished touching yet,
# and permanently consumes the synthesized check key before the worker's
# real completion could ever use it.
#
# Uses ctime (not mtime) of each processing/ brief, same rationale as
# worker_current_task_terminal's issue #370 fallback (see ctime_epoch's own
# header): claim_next_task()'s mv into processing/ always bumps ctime,
# which is "when this brief was actually claimed" regardless of how long
# it sat queued in inbox/ beforehand or whether its content was edited.
#
# Fails CLOSED (i.e. "does NOT postdate") whenever either timestamp can't
# be resolved or processing/ holds no brief at all, so a parsing hiccup or
# an already-archived brief falls back to the pre-#475 behavior (treat the
# open PR as backstop-eligible) rather than silently suppressing a
# legitimate check-on-done run forever.
followup_brief_postdates_pr() {
    local created_at="$1" wt_dir="$2"
    [ -n "$created_at" ] || return 1
    local pr_epoch
    pr_epoch=$(date -d "$created_at" +%s 2>/dev/null) || return 1
    [ -n "$pr_epoch" ] || return 1
    local f claim_epoch
    shopt -s nullglob
    for f in "$wt_dir"/.swarm/tasks/processing/*.md; do
        claim_epoch="$(ctime_epoch "$f")"
        [ -n "$claim_epoch" ] || continue
        if [ "$claim_epoch" -gt "$pr_epoch" ]; then
            shopt -u nullglob
            return 0
        fi
    done
    shopt -u nullglob
    return 1
}

# has_live_window <issue>
#
# issue #225: kill-finished-workers.sh (invoked by cleanup_eligible_workers)
# only ever iterates LIVE iss-N tmux windows in $SESSION_NAME — it has no way
# to see a worktree whose window is already gone. Callers use this to decide
# whether a terminal-PR worktree is actually reapable via that path, or is an
# orphan that needs reap-orphan-worktrees.sh instead (see orphan_sweep_pass).
# Returns 1 (no window) if the session itself doesn't exist — that's still
# correctly "kill-finished-workers.sh can't reach this."
#
# Deliberately a bare window-name check, not pane liveness: kill-finished-
# workers.sh's own `tmux list-windows` reaps a dead-paned window just fine
# (it kills by window name, pane state irrelevant), so a dead pane here
# still belongs on pr_poll_pass's fast reap_hit path, not routed into the
# slower hourly orphan_sweep_pass. See has_live_window_draining_brief below
# for the issue #493 case that DOES need pane liveness.
has_live_window() {
    tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null | grep -x "iss-$1" >/dev/null
}

# has_live_window_draining_brief <issue>
#
# issue #493: for stranded_brief_sweep_pass only — is there a tmux window
# for this issue AND is its pane actually alive enough to drain a queued
# brief? llm-start.sh sets remain-on-exit=failed, so a crashed spawn (e.g.
# sandbox.sh's `docker run` hitting a same-name container collision) leaves
# the window LISTED — pane_dead=1, nothing left to drain the queue — which
# has_live_window's bare window-name check can't tell apart from a
# genuinely running worker. That gap is exactly how a stranded brief went
# unflagged in the fand-etl incident this issue describes: the sweep's
# "live window" check treated the corpse as covering the queue and never
# fired. NOT used by pr_poll_pass's reap_hit decision (see has_live_window
# above) — that path is already reaped correctly regardless of pane state.
has_live_window_draining_brief() {
    local win="iss-$1"
    tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null | grep -x "$win" >/dev/null || return 1
    local pane_dead
    pane_dead="$(tmux list-panes -t "$SESSION_NAME:$win" -F '#{pane_dead}' 2>/dev/null | sed -n 1p)"
    # self-review (13th pass): a window that vanished between the
    # list-windows check above and this list-panes call returns empty here,
    # not "0" — treat that the same as dead (same empty-means-dead rule as
    # provision-worker.sh's post-spawn check, 6th pass), not as alive.
    [ -n "$pane_dead" ] && [ "$pane_dead" != "1" ]
}

# pr_poll_pass
#
# Behavior A backstop (issue #119): the outcome-driven reap above only
# fires when a NEW outcome.json appears, but outcome.json is written once
# — usually right after the PR opens, well before it merges. A worker
# that's parked (interactive REPL still open) or whose listener already
# exited never produces a second outcome.json, so a PR merging later never
# re-triggers the reap. This runs on its own timer (WATCH_PR_POLL_SECS),
# independent of the outcome-driven backend, so it fires even when that
# backend is blocked waiting on filesystem events that will never come.
#
# One `gh pr list --state all` call covers every worker branch in a single
# API round-trip (vs. kill-finished-workers.sh's N per-window `gh pr view`
# calls) — cheap enough to run every 60s indefinitely (~60 req/hr).
#
# Also drives the Behavior B (check-on-done) PR-open backstop: any branch
# with a PR at all (regardless of state) counts as "done" for a worker
# that never wrote a status file — except (issue #475) a follow-up brief
# claimed into processing/ AFTER that PR already existed, which
# maybe_run_check excludes via followup_brief_postdates_pr.
#
# pr_risk_glyph <pr_number> / pr_ci_state <pr_number>
#
# pr_risk_glyph echoes the PR body's risk rating (first 🟢/🟡/🔴 in the
# body — the same rule review-scoreboard.sh and swarm-merge.sh use), or
# nothing when the body has none or WATCH_WINDOW_FLAG_RISK=0. Used to
# suffix pr_poll_pass's 👀/✅ flags.
#
# pr_ci_state (issue #618) echoes the PR's combined CI state from its
# statusCheckRollup, first collapsed to the newest run per check name
# (issue #650 — a concurrency-superseded run otherwise leaves a stale
# CANCELLED entry next to the current pass): fail (any failed/timed-out/
# cancelled check), pending (any check not yet completed), pass (every
# check completed clean), or none (no checks reported — a fresh push
# GitHub hasn't registered yet looks the same, which is why none never
# earns ✅).
#
# Both read one lazy `gh pr list --state open` per pass, only on a pass
# that actually has an idle worker with an open PR — the main --state all
# call below deliberately skips bodies and check rollups (500 of them
# every 60s).
declare -gA PR_RISK_CACHE=()
declare -gA PR_CI_CACHE=()
declare -gA PR_HOLD_CACHE=()    # issue #757: "hold" when the body carries a COORDINATOR HOLD banner, else "-"
declare -gA PR_MERGE_CACHE=()   # issue #656: "<mergeable>\t<headRefOid>\t<baseRefName>"
declare -gA CONFLICT_BRIEF_SENT=()  # issue #656: pr -> head sha already briefed
declare -gA PR_BODY_FILLED=()   # issue #1210: PRs whose body banner/risk/base was read via gh this pass
PR_FROM_MIRROR=0                # issue #1210: 1 when this pass's PR_*_CACHE came from the corpusminder mirror
# issue #1210: per-PR CI result cache for mirror mode. The mirror's ciStatus is
# GitHub's raw rollup state (it counts our own swarm/worker status and superseded
# runs), so it is only a CHANGE SIGNAL: when a PR's "headSha|ciStatus|updatedAtGh"
# differs from the one last resolved, ONE gh read per PR recomputes the real CI
# state through the same rollup logic as the gh path. Kept across passes.
declare -gA PR_CI_SIG=()        # pr -> signal at the last gh read
declare -gA PR_CI_RES=()        # pr -> pass|fail|pending|none from that read
declare -gA PR_CI_AT=()         # pr -> epoch of that read
PR_CI_PENDING_REFRESH_SECS="${PR_CI_PENDING_REFRESH_SECS:-300}"   # re-read a PR whose resolved CI is pending
PR_RISK_LOADED=0
# pr_body_fill <pr> (issue #1210)
# The mirror carries no PR body or base branch, so a PR that is about to drive a
# note or brief gets ONE gh read to confirm the COORDINATOR HOLD banner, the risk
# glyph and the real base branch. No-op (rc 0) when the cache came from gh, or
# already filled this pass. rc 1 when the gh read fails: the caller must skip,
# because a note written without seeing the hold banner could land on a held PR.
pr_body_fill() {
    local pr="$1" json body base m h
    [ "$PR_FROM_MIRROR" = "1" ] || return 0
    [ -z "${PR_BODY_FILLED[$pr]:-}" ] || return 0
    json="$(cd "$PROJECT_DIR" && gh pr view "$pr" --json body,baseRefName 2>/dev/null </dev/null)" || return 1
    jq -e 'type == "object"' >/dev/null 2>&1 <<< "$json" || return 1
    PR_BODY_FILLED[$pr]=1
    body="$(jq -r '.body // ""' <<< "$json")"
    base="$(jq -r '.baseRefName // ""' <<< "$json")"
    if grep -qE '^> ⛔ \*\*COORDINATOR HOLD\*\*' <<< "$body"; then PR_HOLD_CACHE[$pr]="hold"; fi
    PR_RISK_CACHE[$pr]=""
    if [[ "$body" =~ (🟢|🟡|🔴) ]]; then PR_RISK_CACHE[$pr]="${BASH_REMATCH[1]}"; fi
    IFS=$'\t' read -r m h _ <<< "${PR_MERGE_CACHE[$pr]:-}"
    PR_MERGE_CACHE[$pr]="$m"$'\t'"$h"$'\t'"$base"
    return 0
}
# pr_ci_read_gh <pr> (issue #1210): prints pass|fail|pending|none for one PR,
# with the gh path's rollup logic (drops swarm/worker, newest run per check).
# rc 1 when gh fails.
pr_ci_read_gh() {
    local out
    out="$(cd "$PROJECT_DIR" && gh pr view "$1" --json statusCheckRollup \
            --jq "$CI_ROLLUP_DROP_LIVENESS_JQ$(pr_ci_jq)"' ci' 2>/dev/null </dev/null)" || return 1
    case "$out" in pass|fail|pending|none) printf '%s' "$out" ;; *) return 1 ;; esac
}
# issue #1210: the one CI-rollup reducer (jq `def ci`), shared by the bulk gh list
# in pr_open_details_load and the per-PR read pr_ci_read_gh. Needs
# $CI_ROLLUP_DROP_LIVENESS_JQ's `ci_real` first.
pr_ci_jq() {
    cat <<'PRCIJQ'
def ci: (.statusCheckRollup // [] | ci_real) as $all
                    # Collapse to the newest run per check (workflow + job
                    # name, falling back to legacy status-context "context")
                    # first — a rerun or a concurrency-superseded run leaves
                    # a stale CANCELLED/FAILURE entry next to the current
                    # one for the same check, and only the newest should
                    # count (issue #650).
                    # issue #1038: a SKIPPED/NEUTRAL entry is a label-event run
                    # shadowing the real run (often still queued, so invisible
                    # here): within a check, ignore it when a non-skipped entry
                    # exists. A rollup with no non-skipped check at all is "none",
                    # never "pass" (no tests ran).
                    | ($all
                       | group_by((.workflowName // "") + "\u0000" + (.name // .context // ""))
                       | map(. as $g | ($g | map(select((.conclusion // "") | test("^(SKIPPED|NEUTRAL)$") | not))) as $ns
                                       | if ($ns | length) > 0 then $ns else $g end
                                       | max_by([((.status // "COMPLETED") != "COMPLETED"), (.completedAt // .startedAt // .createdAt // "")]))
                      ) as $r
                    | if ($r | length) == 0 or all($r[]; (.conclusion // "") | test("^(SKIPPED|NEUTRAL)$")) then "none"
                      elif any($r[]; ((.conclusion // "") | test("^(FAILURE|TIMED_OUT|CANCELLED|ACTION_REQUIRED|STARTUP_FAILURE)$"))
                                     or ((.state // "") | test("^(FAILURE|ERROR)$"))) then "fail"
                      elif any($r[]; ((.status // "COMPLETED") != "COMPLETED")
                                     or ((.state // "") | test("^(PENDING|EXPECTED)$"))) then "pending"
                      else "pass" end;
PRCIJQ
}
# issue #1209: one open-PR snapshot per timer tick, shared by pr_poll_pass,
# pr_open_details_load (pr_ci_state/pr_risk_glyph/...) and pr_status_sweep_pass,
# which used to each run their own `gh pr list --state open`. A single page
# (--limit 100); no `comments` (hold comments are read per PR, only when its
# updatedAt moved: pr_status_sweep_pass). The timer loop drops it at the start
# of every tick; the TTL only guards a caller outside the loop. Must be called
# in the current shell (not inside $(...)) or the cache is lost.
PR_OPEN_SNAP=""
PR_OPEN_SNAP_AT=0
PR_OPEN_SNAP_TTL_SECS="${PR_OPEN_SNAP_TTL_SECS:-30}"
# issue #1209: per-branch state for pr_poll_pass's missing-branch lookups.
declare -A PR_PREV_OPEN_BRANCHES=() PR_TERM_PR=() PR_BRANCH_LOOKUP_AT=()
PR_BRANCH_LOOKUP_SECS="${PR_BRANCH_LOOKUP_SECS:-300}"
pr_open_snapshot_invalidate() {
    PR_OPEN_SNAP=""
    PR_OPEN_SNAP_AT=0
}
pr_open_snapshot() {
    local now out
    now="$(date +%s)"
    if [ -n "$PR_OPEN_SNAP" ] && [ $((now - PR_OPEN_SNAP_AT)) -lt "$PR_OPEN_SNAP_TTL_SECS" ]; then
        return 0
    fi
    out="$(cd "$PROJECT_DIR" && gh pr list --state open --limit 100 \
            --json number,headRefName,headRefOid,isDraft,createdAt,updatedAt,body,statusCheckRollup,mergeable,baseRefName 2>/dev/null)" || return 1
    jq -e 'type == "array"' >/dev/null 2>&1 <<< "$out" || return 1
    PR_OPEN_SNAP="$out"
    PR_OPEN_SNAP_AT="$now"
}

# live_worktree_issues: one issue number per line for each live own
# $WORKSPACE/wt-issue-N directory (issue #1209). Local only, no gh call; lets the
# gh-path passes skip GitHub entirely on a repo with no worktrees.
live_worktree_issues() {
    local d n
    for d in "$WORKSPACE"/wt-issue-*; do
        [ -d "$d" ] || continue
        n="${d##*/wt-issue-}"
        [[ "$n" =~ ^[0-9]+$ ]] || continue
        is_own_worktree_dir "$d" || continue
        printf '%s\n' "$n"
    done
}
pr_open_details_load() {
    [ "$PR_RISK_LOADED" = "0" ] || return 0
    PR_RISK_LOADED=1
    PR_RISK_CACHE=()
    PR_CI_CACHE=()
    PR_MERGE_CACHE=()
    PR_HOLD_CACHE=()
    PR_BODY_FILLED=()
    PR_FROM_MIRROR=0
    local n k r c m h b mirror=""
    # issue #1210: GITHUB_SOURCE=cminder reads mergeable/head/labels from the
    # corpusminder mirror (no gh call). The mirror carries no PR body, so the
    # risk glyph stays empty and the body-banner hold is filled lazily by
    # pr_body_fill; label swarm-hold:coordinator/operator seeds the hold now.
    # CI is NOT taken from the mirror (its ciStatus counts swarm/worker and
    # superseded runs): the mirror value is a change signal, and a changed
    # signal, or any non-pass result (pending, none, fail) past
    # PR_CI_PENDING_REFRESH_SECS, costs one gh read for that PR through the gh path's rollup logic.
    if github_source_is_cminder && mirror="$(github_refs_fetch PR OPEN 200)"; then
        PR_FROM_MIRROR=1
        local now sig res need
        local -A seen=()
        now="$(date +%s)"
        while IFS=$'\t' read -r n k r c m h b; do
            [ -n "$n" ] || continue
            # "-" placeholders: a tab-IFS read collapses empty fields.
            [ "$m" != "-" ] || m=""; [ "$h" != "-" ] || h=""
            seen[$n]=1
            sig="$b"   # headSha|ciStatus|updatedAtGh
            need=""
            if [ "${PR_CI_SIG[$n]+x}" != x ] || [ "${PR_CI_SIG[$n]}" != "$sig" ]; then
                need=1
            elif [ "${PR_CI_RES[$n]:-}" != "pass" ] \
                    && [ $((now - ${PR_CI_AT[$n]:-0})) -ge "$PR_CI_PENDING_REFRESH_SECS" ]; then
                need=1
            fi
            if [ -n "$need" ]; then
                if res="$(pr_ci_read_gh "$n")"; then
                    PR_CI_SIG[$n]="$sig"; PR_CI_RES[$n]="$res"; PR_CI_AT[$n]="$now"
                else
                    github_source_note fallback "reason=ci_read_failed"
                    # sig stays stale so the next pass retries; until then the
                    # last good result, else "pending" (never a guessed pass/fail)
                fi
            fi
            PR_HOLD_CACHE[$n]="$k"
            PR_RISK_CACHE[$n]=""
            PR_CI_CACHE[$n]="${PR_CI_RES[$n]:-pending}"
            PR_MERGE_CACHE[$n]="$m"$'\t'"$h"$'\t'
        done < <(jq -r '.refs[] | select((.state // "OPEN" | ascii_upcase) == "OPEN")
                | "\(.number)\t\(if ((.labels // []) | map(if type == "object" then .name else . end) | any(. == "swarm-hold:coordinator" or . == "swarm-hold:operator")) then "hold" else "-" end)\t-\t-\t\(.mergeable // "-")\t\(.headSha // "-")\t\(.headSha // "")|\(.ciStatus // "")|\(.updatedAtGh // "")"' <<< "$mirror" 2>/dev/null)
        for n in "${!PR_CI_SIG[@]}"; do   # drop PRs that left the open list
            [ -n "${seen[$n]:-}" ] || { unset "PR_CI_SIG[$n]" "PR_CI_RES[$n]" "PR_CI_AT[$n]"; }
        done
        return 0
    fi
    pr_open_snapshot || return 0   # issue #1209: shared per-tick snapshot
    while IFS=$'\t' read -r n k r c m h b; do
        [ -n "$n" ] || continue
        # "-" placeholders: a tab-IFS read collapses empty fields, which shifted a
        # glyph-less PR's CI state into the risk column (issue #1209).
        [ "$r" != "-" ] || r=""; [ "$m" != "-" ] || m=""; [ "$h" != "-" ] || h=""; [ "$b" != "-" ] || b=""
        PR_HOLD_CACHE[$n]="$k"
        PR_RISK_CACHE[$n]="$r"
        PR_CI_CACHE[$n]="${c:-none}"
        PR_MERGE_CACHE[$n]="$m"$'\t'"$h"$'\t'"$b"
    done < <(printf '%s\n' "$PR_OPEN_SNAP" | jq -r "$CI_ROLLUP_DROP_LIVENESS_JQ$(pr_ci_jq)"'
                  .[] | "\(.number)\t\(if ((.body // "") | test("(?m)^> ⛔ \\*\\*COORDINATOR HOLD\\*\\*")) then "hold" else "-" end)\t\(((.body // "") | capture("(?<r>🟢|🟡|🔴)").r?) // "-")\t\(ci)\t\(.mergeable // "-")\t\(.headRefOid // "-")\t\(.baseRefName // "-")"' 2>/dev/null)
}
pr_risk_glyph() {
    [ "$WATCH_WINDOW_FLAG_RISK" = "1" ] || return 0
    pr_open_details_load
    printf '%s' "${PR_RISK_CACHE[$1]:-}"
}
pr_ci_state() {
    pr_open_details_load
    printf '%s' "${PR_CI_CACHE[$1]:-none}"
}

# worker_brief_pending <wt_dir> (issue #618)
#
# True (rc 0) when the worker still has a brief queued in inbox/ or claimed
# in processing/ — i.e. it has NOT yet declared the task done
# (task-done.sh moves the brief out of processing/).
worker_brief_pending() {
    local d f
    for d in inbox processing; do
        for f in "$1/.swarm/tasks/$d"/*.md; do
            [ -f "$f" ] && return 0
        done
    done
    return 1
}

# pr_flag_apply <issue> <want> <reason> (issue #618)
#
# Moves iss-<issue> to exactly one of pr_poll_pass's own flags (❌/✅/👀,
# risk-suffixed or not), or to none when <want> is empty: clears each of
# those three the window no longer qualifies for, then sets <want>.
# clear_window_flag only acts on a flag this window currently holds, so
# ✋/💤/📬 are never touched.
pr_flag_apply() {
    local issue="$1" want="$2" why="$3" g
    for g in "❌" "✅" "👀"; do
        [ -n "$want" ] && [[ "$want" == "$g"* ]] && continue
        clear_window_flag "iss-$issue" "$g" "$why"
    done
    [ -z "$want" ] || set_window_flag "iss-$issue" "$want" "$why"
}

# PR_COMMENT_HOLD_JQ — keep identical to HOLD_COMMENT_JQ in pr-ready.sh
# (tests/test-shape-stale-wait-note.sh checks they match). The newest
# hold-or-lift comment decides; a SWARM_SELF_REVIEW comment never counts.
PR_COMMENT_HOLD_JQ='[.comments[].body // ""
  | select(contains("SWARM_SELF_REVIEW:") | not)
  | if test("(^|\\n)<!-- SWARM_COORDINATOR_HOLD -->\\s*$") then "held"
    elif (contains("<!-- SWARM_COORDINATOR_HOLD_LIFTED -->") or test("(^|\\n)(✅ )?(\\*\\*)?COORDINATOR HOLD lifted")) then "lifted"
    else empty end] | (.[-1] // "")'

# pr_comment_hold <pr> (issue #757)
#
# True (rc 0) when PR <pr> is held by a SWARM_COORDINATOR_HOLD comment — the
# hold signal a worker's body rewrite cannot erase (issue #616), which
# PR_HOLD_CACHE (body banner only) misses. One gh call per use, so callers
# ask only once they are about to act. A failed lookup fails open (not held),
# the same stance pr-ready.sh takes; it still enforces the hold itself.
pr_comment_hold() {
    local state
    state="$(cd "$PROJECT_DIR" && gh pr view "$1" --json comments --jq "$PR_COMMENT_HOLD_JQ" 2>/dev/null || true)"
    [ "$state" = "held" ]
}

# pr_ci_green_note <issue> <pr> (issue #1033)
#
# pr_poll_pass just put iss-<issue> on ✅ (open, not draft, CI all green, worker
# declared done). A coordinator merge refused earlier on swarm-hold:ci stays
# refused until someone re-runs it, and nothing told the coordinator the hold
# had gone: two fand-etl PRs sat mergeable for 36 and 47 minutes. Write ONE
# urgent pr_ci_green inbox note per PR + head sha and queue a doorbell. A
# coordinator-held PR (banner) is skipped: it is not mergeable yet. Never rings
# here (the capacity loop does, pr_ci_green_ring_pass), same as ci_failing.
pr_ci_green_note() {
    local issue="$1" pr="$2" m h b risk mark cmd
    pr_open_details_load
    # Cheap local dedup first, so an already-noted PR costs no gh read.
    IFS=$'\t' read -r m h b <<< "${PR_MERGE_CACHE[$pr]:-}"
    [[ "$h" =~ ^[0-9a-fA-F]{7,64}$ ]] || return 0
    [ "$m" = "CONFLICTING" ] && return 0
    mark="$PR_CI_GREEN_NOTED_DIR/$pr-$h"
    [ ! -e "$mark" ] || return 0
    pr_body_fill "$pr" || return 0   # can't see the hold banner: no note this pass
    [ "${PR_HOLD_CACHE[$pr]:-}" = "hold" ] && return 0
    IFS=$'\t' read -r m h b <<< "${PR_MERGE_CACHE[$pr]:-}"
    [[ "$h" =~ ^[0-9a-fA-F]{7,64}$ ]] || return 0
    [ "$m" = "CONFLICTING" ] && return 0
    mark="$PR_CI_GREEN_NOTED_DIR/$pr-$h"
    [ ! -e "$mark" ] || return 0
    # Read the cache directly: pr_risk_glyph returns nothing under WATCH_WINDOW_FLAG_RISK=0
    # (issue #1036), which would rate every PR "high or unrated".
    local mcmd
    case "${PR_RISK_CACHE[$pr]:-}" in
        🟢) risk="low";    mcmd="swarm-merge.sh $pr --auto-low";    cmd="$mcmd" ;;
        🟡) risk="medium"; mcmd="swarm-merge.sh $pr --auto-medium"; cmd="$mcmd" ;;
        *)  risk="";       mcmd="swarm-merge.sh $pr"; cmd="swarm-merge.sh $pr (high or unrated: needs the operator's merge decision)" ;;
    esac
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would write coord-inbox pr_ci_green note for PR #$pr (sha ${h:0:7})"
        return 0
    fi
    if coord_inbox_write pr_ci_green "$(printf 'PR #%s (worker iss-%s) is ready to merge: CI is green on %s and the worker is done. If a merge was refused earlier on swarm-hold:ci, re-run it now: %s. Check gh pr view %s --json labels first: a leftover swarm-hold:ci/:review still refuses (lift-hold.sh leaves them), so run pr-ready.sh %s once to clear it, then merge. One note per head sha.\n' "$pr" "$issue" "${h:0:7}" "$cmd" "$pr" "$pr")" \
        "$(coord_meta issue="$issue" pr="$pr" prs="$pr" headSha="$h" risk="$risk" mergeCommand="$mcmd")"; then
        log_event coord.inbox.write "trigger=pr_ci_green pr=$pr sha=$h risk=${risk:-none}"
        mkdir -p "$PR_CI_GREEN_NOTED_DIR" "$PR_CI_GREEN_RING_DIR" 2>/dev/null || true
        : > "$mark" 2>/dev/null || true
        : > "$PR_CI_GREEN_RING_DIR/$pr-$h" 2>/dev/null || true
    else
        echo "[$(date +%T)] WARN: failed to write coord-inbox pr_ci_green note for PR #$pr" >&2
    fi
    return 0
}

# pr_ci_green_markers_clear <pr> (issue #1036)
#
# A merged/closed PR never notes again, so drop its "<pr>-<sha>" markers
# (one per head sha noted) instead of letting the directory grow forever.
pr_ci_green_markers_clear() {
    local f
    for f in "$PR_CI_GREEN_NOTED_DIR/$1"-*; do
        [ -e "$f" ] && rm -f "$f" 2>/dev/null
    done
    return 0
}

# conflict_brief_pass_one <issue> <pr> <wt_dir> (issue #656)
#
# A ready PR can turn CONFLICTING after its worker finished, when another PR
# merges on top of it; until now nothing acted until someone tried to merge.
# Queue swarm-merge.sh's resolve-conflicts brief (_conflict-brief.sh) now,
# at most once per head commit, and never while the worker still has a
# brief queued (worker.md has it rebase before CI anyway). UNKNOWN (GitHub
# still computing) is not a conflict. Caller has run pr_open_details_load.
conflict_brief_pass_one() {
    local issue="$1" pr="$2" wt_dir="$3" m h b rc=0
    IFS=$'\t' read -r m h b <<< "${PR_MERGE_CACHE[$pr]:-}"
    [ "$m" = "CONFLICTING" ] || return 0
    # Cheap local dedups first, so an already-briefed PR costs no gh read.
    # issue #1081: a sidelined worker (issue #622) is briefed too. Nothing else
    # tells the coordinator its ready PR conflicts (five PRs sat 13-15h on
    # corpusminder-spring), and the queued brief is exactly what
    # sideline_wake_pass delivers when a slot is free. Once per head still holds.
    [ -n "$h" ] && [ "${CONFLICT_BRIEF_SENT[$pr]:-}" = "$h" ] && return 0
    worker_brief_pending "$wt_dir" && return 0
    # Mirror mode: one gh read gives the hold banner and the real base branch.
    # Unreadable -> skip this pass (not recorded, so the next tick retries).
    pr_body_fill "$pr" || return 0
    IFS=$'\t' read -r m h b <<< "${PR_MERGE_CACHE[$pr]:-}"
    # issue #757: drafts get the brief too (a worker that parked before
    # pr-ready.sh leaves a draft that conflicts after a sibling merges), but a
    # coordinator-held draft stays the coordinator's to resolve.
    [ "${PR_HOLD_CACHE[$pr]:-}" = "hold" ] && return 0
    # A comment-only hold (the body banner was rewritten away) counts too.
    # Not recorded in CONFLICT_BRIEF_SENT, so a lifted hold is briefed next tick.
    pr_comment_hold "$pr" && return 0
    # The brief says "merge origin/<base>": a missing base would name a branch
    # that does not exist. Fall back to origin's default branch; no answer, no brief.
    [ -n "$b" ] || b="$(checkout_default_branch "$PROJECT_DIR")"
    [ -n "$b" ] || { log_event watch.conflict_brief "issue=$issue pr=$pr head=${h:0:8} action=skipped reason=no_base_branch"; return 0; }
    queue_conflict_brief "$wt_dir" "$pr" "$b" "mergeable=CONFLICTING" \
        "The watcher saw PR #$pr turn conflicting" >/dev/null || rc=$?
    CONFLICT_BRIEF_SENT[$pr]="$h"
    case "$rc" in
        0) log_event watch.conflict_brief "issue=$issue pr=$pr head=${h:0:8} action=brief-queued"
           echo "[$(date +%T)] pr-poll: PR #$pr conflicts — resolve-conflicts brief queued to iss-$issue" ;;
        2) log_event watch.conflict_brief "issue=$issue pr=$pr head=${h:0:8} action=already-queued" ;;
        *) log_event watch.conflict_brief "issue=$issue pr=$pr head=${h:0:8} action=requeue-failed" ;;
    esac
}

# sidelined_ci_failing_note <issue> <pr> <is_draft> <wt_dir> (issue #1081)
#
# A ready PR whose worker is sidelined (issue #622: no window, no brief) has
# nobody watching its CI; ready_sweep_pass only notes parked DRAFTS, so a red
# head sat 13-15h. Write ONE ci_failing inbox note per PR + head sha and queue
# the doorbell file for ci_failing_ring_pass (never rings here). Drafts are
# left to ready_sweep_pass, coordinator-held PRs to the coordinator. The dedup
# entry drops when CI passes or the head changes (it is keyed on the head sha),
# not on a pending flap (issue #1187): a PR that passes then breaks again notes again; fail->pending->fail on one head does not. Caller has run pr_open_details_load.
declare -gA SIDELINED_CI_NOTED=()   # issue #1081: pr -> head sha already noted red
sidelined_ci_failing_note() {
    local issue="$1" pr="$2" is_draft="$3" wt_dir="$4" m h b
    [ -e "$wt_dir/.swarm/sidelined" ] || { unset "SIDELINED_CI_NOTED[$pr]" 2>/dev/null; return 0; }
    [ "$is_draft" = "true" ] && return 0
    # issue #1187: keep the entry across a pending/none flap; only a pass
    # (or the head changing, below) clears it, so a flapping state cannot re-alert.
    if [ "${PR_CI_CACHE[$pr]:-none}" != "fail" ]; then
        [ "${PR_CI_CACHE[$pr]:-none}" != "pass" ] || unset "SIDELINED_CI_NOTED[$pr]" 2>/dev/null
        return 0
    fi
    # Cheap local dedup first, so an already-noted PR costs no gh read.
    IFS=$'\t' read -r m h b <<< "${PR_MERGE_CACHE[$pr]:-}"
    [ -n "$h" ] && [ "${SIDELINED_CI_NOTED[$pr]:-}" = "$h" ] && return 0
    pr_body_fill "$pr" || return 0   # can't see the hold banner: no note this pass
    [ "${PR_HOLD_CACHE[$pr]:-}" = "hold" ] && return 0
    IFS=$'\t' read -r m h b <<< "${PR_MERGE_CACHE[$pr]:-}"
    [[ "$h" =~ ^[0-9a-fA-F]{7,64}$ ]] || return 0
    [ "${SIDELINED_CI_NOTED[$pr]:-}" = "$h" ] && return 0
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would write coord-inbox ci_failing note for PR #$pr (sidelined iss-$issue, sha ${h:0:7})"
        return 0
    fi
    if coord_inbox_write ci_failing "$(printf 'PR #%s (worker iss-%s, sidelined) has red CI on %s and nobody is watching it: the worker was sidelined, so no window or brief exists. Queue a fix brief with requeue.sh %s <brief-file> (the watcher wakes the worker when a slot is free) or push the fix yourself. One note per head sha.\n' "$pr" "$issue" "${h:0:7}" "$issue")" \
        "$(coord_meta issue="$issue" pr="$pr" prs="$pr" headSha="$h")"; then
        log_event coord.inbox.write "trigger=ci_failing pr=$pr sha=$h sidelined=1"
        mkdir -p "$CI_FAILING_RING_DIR" 2>/dev/null && : > "$CI_FAILING_RING_DIR/$pr-$h" 2>/dev/null || true
        SIDELINED_CI_NOTED[$pr]="$h"
    else
        echo "[$(date +%T)] WARN: failed to write coord-inbox ci_failing note for sidelined PR #$pr" >&2
    fi
    return 0
}

pr_poll_pass() {
    PR_RISK_LOADED=0
    local prs mirror="" close_skipped=0 poll_mirror=0
    # issue #1210: GITHUB_SOURCE=cminder reads the mirror (0 gh calls). The
    # mirror has no createdAt, so updatedAtGh stands in for pr_predates_worktree
    # (for a terminal PR that is its close time; kill-finished-workers.sh
    # re-checks with gh before any reap). With closeSkipped=true the mirror may
    # still show a closed PR as OPEN, so reap decisions are skipped this pass.
    if github_source_is_cminder && mirror="$(github_refs_fetch PR ALL 500)"; then
        poll_mirror=1
        [ "$(jq -r '.sync.closeSkipped // false' <<< "$mirror")" != "true" ] || close_skipped=1
        prs="$(jq -r '.refs[] | select(.branch != null and .branch != "")
                | "\(.branch)\t\(.state | ascii_upcase)\t\(.number)\t\(.createdAtGh // .createdAt // .updatedAtGh // "")\t\(.isDraft // false)\t\(.createdAtGh // .createdAt // "-")"' <<< "$mirror" 2>/dev/null)" || prs=""
        if [ "$close_skipped" = "1" ]; then
            log_skip github_source.close_skipped pr_poll "reason=close_skipped_no_reap"
        fi
    else
        # issue #1209: the old `gh pr list --state all --limit 500` cost 5
        # paginated GraphQL calls a minute per repo, idle or not. Now: (1) no
        # live worktree = nothing to reap or flag, so no gh call at all; (2) the
        # shared one-page open-PR snapshot; (3) for each live worktree whose
        # branch is NOT in the open list, one `gh pr list --head <branch>
        # --state all --limit 1` (the branch's own newest PR, however old, so a
        # long-lived PR that merges after many newer ones is still seen):
        #   - at once when the branch was in the previous poll's open list (it
        #     just merged/closed);
        #   - otherwise (never seen open, or the watcher just restarted) once,
        #     then at most every PR_BRANCH_LOOKUP_SECS while it stays PR-less;
        #   - a terminal result is kept (PR_TERM_PR) and never looked up again;
        #   - a failed lookup is not remembered, so the next poll retries it.
        # The orphan sweep (reap-orphan-worktrees.sh) is NOT a backstop here: it
        # treats a worktree with a live iss-N window as in use, so a missed
        # terminal PR would leave the slot and window flag until something else
        # cleaned up.
        local wt_issues i b now row lookup last
        local -A now_open=() live_branches=()
        wt_issues="$(live_worktree_issues)"
        if [ -z "$wt_issues" ]; then
            ORPHAN_PR_LOGGED=(); FOLLOWUP_SKIP_LOGGED=()   # what the per-PR loop would have dropped
            PR_PREV_OPEN_BRANCHES=(); PR_TERM_PR=(); PR_BRANCH_LOOKUP_AT=()
            return 0
        fi
        pr_open_snapshot || { log_event pr_poll.error "reason=gh_pr_list_failed"; return 0; }
        prs="$(jq -r '.[] | "\(.headRefName)\tOPEN\t\(.number)\t\(.createdAt)\t\(.isDraft)"' <<< "$PR_OPEN_SNAP" 2>/dev/null)" || prs=""
        while IFS= read -r b; do
            [ -z "$b" ] || now_open[$b]=1
        done < <(jq -r '.[].headRefName' <<< "$PR_OPEN_SNAP" 2>/dev/null)
        now="$(date +%s)"
        for i in $wt_issues; do
            b="fix/issue-$i"
            live_branches[$b]=1
            if [ -n "${now_open[$b]:-}" ]; then
                unset "PR_TERM_PR[$b]" "PR_BRANCH_LOOKUP_AT[$b]"
                continue
            fi
            if [ -n "${PR_TERM_PR[$b]:-}" ]; then
                prs="${prs:+$prs$'\n'}${PR_TERM_PR[$b]}"
                continue
            fi
            lookup=0
            if [ -n "${PR_PREV_OPEN_BRANCHES[$b]:-}" ]; then
                lookup=1
            else
                last="${PR_BRANCH_LOOKUP_AT[$b]:-}"
                if [ -z "$last" ] || [ $((now - last)) -ge "$PR_BRANCH_LOOKUP_SECS" ]; then lookup=1; fi
            fi
            [ "$lookup" = "1" ] || continue
            if row="$(cd "$PROJECT_DIR" && gh pr list --head "$b" --state all --limit 1 \
                    --json headRefName,state,number,createdAt,isDraft \
                    --jq '.[0] // empty | "\(.headRefName)\t\(.state)\t\(.number)\t\(.createdAt)\t\(.isDraft)"' 2>/dev/null)"; then
                if [ -z "$row" ]; then
                    PR_BRANCH_LOOKUP_AT[$b]="$now"      # no PR yet: look again in a few minutes
                else
                    prs="${prs:+$prs$'\n'}$row"
                    case "$(cut -f2 <<< "$row")" in
                        MERGED|CLOSED) PR_TERM_PR[$b]="$row"; unset "PR_BRANCH_LOOKUP_AT[$b]" ;;
                        *) PR_BRANCH_LOOKUP_AT[$b]="$now" ;;
                    esac
                fi
            else
                log_event pr_poll.error "reason=gh_pr_list_failed branch=$b"   # not remembered: next poll retries
            fi
        done
        for b in "${!PR_TERM_PR[@]}" "${!PR_BRANCH_LOOKUP_AT[@]}"; do
            [ -n "${live_branches[$b]:-}" ] || unset "PR_TERM_PR[$b]" "PR_BRANCH_LOOKUP_AT[$b]"
        done
        PR_PREV_OPEN_BRANCHES=()
        for b in "${!now_open[@]}"; do PR_PREV_OPEN_BRANCHES[$b]=1; done
    fi
    [ -n "$prs" ] || return 0

    local reap_hit=0 branch state pr_number created_at is_draft real_created lazy_pr issue wt_dir
    while IFS=$'\t' read -r branch state pr_number created_at is_draft real_created; do
        # real_created: the PR's true creation time. gh path: created_at itself.
        # Mirror: "-" when it has none (created_at then holds updatedAtGh, fine for
        # the terminal-PR reap guard but NOT for maybe_run_check's follow-up guard,
        # which reads the real time with gh when it needs it).
        # lazy_pr: set only in mirror mode, so maybe_run_check may read the time via gh.
        lazy_pr=""
        if [ "$poll_mirror" = "0" ]; then real_created="$created_at"
        else
            lazy_pr="$pr_number"
            [ "$real_created" != "-" ] || real_created=""
        fi
        [ -z "$branch" ] && continue
        case "$branch" in
            fix/issue-*) : ;;
            *) continue ;;
        esac
        issue="${branch#fix/issue-}"
        [[ "$issue" =~ ^[0-9]+$ ]] || continue
        wt_dir="$WORKSPACE/wt-issue-$issue"
        if [ ! -d "$wt_dir" ] || ! is_own_worktree_dir "$wt_dir"; then
            # Already reaped, never provisioned here, or (issue #357) this
            # PR's issue number happens to collide with a SIBLING project's
            # worktree under the same flat $WORKSPACE — either way, drop
            # any stale dedup entry so a future worktree reusing this issue
            # number starts fresh (see ORPHAN_PR_LOGGED comment above).
            unset "ORPHAN_PR_LOGGED[$issue]" 2>/dev/null || true
            unset "FOLLOWUP_SKIP_LOGGED[$issue]" 2>/dev/null || true
            continue
        fi

        # issue #594: 👀 means "a PR is open and ready for someone to
        # merge" — OPEN and not a draft. A draft PR (still being written
        # per worker.md's "draft first, ready only once the body is
        # final") isn't ready for merge attention yet, so it gets no flag
        # rather than a misleading 👀; MERGED/CLOSED clears whatever this
        # window had. Never touches ✋ or 📬 (different flag,
        # clear_window_flag only acts when the CURRENT value is exactly
        # the one passed in — see _window-flags.sh).
        #
        # issue #594 self-review, round 2: `--state all` returns every PR
        # that ever existed for a branch name (same issue #185 recycled-
        # branch hazard the MERGED/CLOSED reap guard below already handles).
        # Without the pr_predates_worktree guard here too, a reused branch
        # name's OLD terminal PR would clear the 🟡 a NEW open PR on the
        # live worktree just set in this same pass — the flag would never
        # actually show. Only clear for a terminal PR that belongs to
        # THIS worktree's own lifetime.
        #
        # Ready AND idle: pr-ready.sh readies a PR on the first
        # APPROVE_WITH_CAVEATS round, and the worker routinely keeps
        # iterating on those caveats for another hour — a ready flag on a
        # visibly busy pane reads as "stalled/waiting on you" when it
        # isn't. So 👀 only shows while worker_pane_busy is false; this
        # pass reruns every WATCH_PR_POLL_SECS, so the flag appears within
        # one poll of the worker going idle.
        #
        # The bare 🟡 clears below migrate windows flagged by the pre-👀
        # glyph (a watcher restart against a live session) — duct tape,
        # safe to drop once no swarm predates the change.
        #
        # issue #618: an idle worker's open PR picks exactly one of
        # ❌ (a CI check failed — draft or not), ✅ (ready, CI all green,
        # and the worker declared done: no brief left in inbox/processing),
        # or 👀 (ready, but CI still running/absent or the brief not yet
        # declared done). A coordinator-held PR stays draft, so it never
        # reaches ✅. pr_flag_apply clears whichever of the three this
        # window no longer qualifies for before setting the new one, since
        # set_window_flag never moves a window DOWN the rank ladder.
        case "$state" in
            OPEN)
                clear_window_flag "iss-$issue" "🟡" "legacy_glyph pr=$pr_number"
                local want="" why ci
                if worker_pane_busy "iss-$issue"; then
                    why="pr_busy"
                else
                    # Load in THIS shell: pr_ci_state/pr_risk_glyph run in
                    # $(...) subshells below, which can't fill the cache.
                    pr_open_details_load
                    ci="$(pr_ci_state "$pr_number")"
                    if [ "$ci" = "fail" ]; then
                        want="❌" why="pr_ci_failed_idle"
                    elif [ "$is_draft" = "true" ]; then
                        why="pr_draft"
                    elif [ "$ci" = "pass" ] && ! worker_brief_pending "$wt_dir"; then
                        want="✅$(pr_risk_glyph "$pr_number")" why="pr_done_idle"
                    else
                        want="👀$(pr_risk_glyph "$pr_number")" why="pr_ready_idle ci=$ci"
                    fi
                fi
                pr_flag_apply "$issue" "$want" "$why pr=$pr_number"
                [ "$why" != "pr_done_idle" ] || pr_ci_green_note "$issue" "$pr_number"
                if [ "$WATCH_SIDELINED_CI_NOTE" = "1" ] && [ -e "$wt_dir/.swarm/sidelined" ]; then
                    pr_open_details_load
                    sidelined_ci_failing_note "$issue" "$pr_number" "$is_draft" "$wt_dir"
                fi
                if [ "$WATCH_CONFLICT_BRIEF" = "1" ]; then
                    pr_open_details_load
                    conflict_brief_pass_one "$issue" "$pr_number" "$wt_dir"
                fi
                ;;
            MERGED|CLOSED)
                unset "SIDELINED_CI_NOTED[$pr_number]" 2>/dev/null
                pr_ci_green_markers_clear "$pr_number"
                if ! pr_predates_worktree "$created_at" "$wt_dir"; then
                    clear_window_flag "iss-$issue" "🟡" "legacy_glyph pr=$pr_number"
                    pr_flag_apply "$issue" "" "pr_${state,,} pr=$pr_number"
                fi
                ;;
        esac

        # issue #237: in the default merged mode, a CLOSED-without-merge PR
        # is not reap-eligible at all — skip it here so it never triggers
        # stale_pr_ignored/orphan_no_window logging or a wasted
        # cleanup_eligible_workers pass for a worker WATCHER_AUTOCLOSE_MODE
        # says to leave alone. finalized mode keeps the original MERGED-or-
        # CLOSED behavior.
        if [ "$close_skipped" = "0" ] && { [ "$state" = "MERGED" ] || { [ "$state" = "CLOSED" ] && [ "$WATCHER_AUTOCLOSE_MODE" = "finalized" ]; }; }; then
            if pr_predates_worktree "$created_at" "$wt_dir"; then
                log_event watch.pr_poll "reason=stale_pr_ignored issue=$issue branch=$branch pr=$pr_number state=$state"
            elif has_live_window "$issue"; then
                reap_hit=1
            else
                # issue #225: this worktree outlived its tmux window
                # (session restart, docker daemon restart — cf. #217).
                # cleanup_eligible_workers's kill-finished-workers.sh only
                # iterates LIVE iss-N windows, so routing this into reap_hit
                # would just re-run that pass forever with killed=0 every
                # cycle. Log once per issue and leave the actual reap to
                # orphan_sweep_pass (reap-orphan-worktrees.sh), which walks
                # worktree DIRECTORIES instead of tmux windows.
                if [ -z "${ORPHAN_PR_LOGGED[$issue]:-}" ]; then
                    log_event watch.pr_poll "reason=orphan_no_window issue=$issue branch=$branch pr=$pr_number state=$state"
                    ORPHAN_PR_LOGGED[$issue]=1
                fi
            fi
        fi

        if [ "$WATCH_CHECK_ON_DONE" = "1" ]; then
            maybe_run_check "$wt_dir" "$issue" "" "$real_created" "$lazy_pr"
        fi
    done <<< "$prs"

    if [ "$reap_hit" = "1" ]; then
        log_event watch.pr_poll "reason=terminal_pr_detected"
        if [ "$WATCHER_AUTOCLOSE" = "1" ]; then
            echo "[$(date +%T)] pr-poll: terminal PR(s) detected on unreaped worktree(s) — running autoclose"
            cleanup_eligible_workers pr_poll
        else
            echo "[$(date +%T)] pr-poll: terminal PR(s) detected but WATCHER_AUTOCLOSE=0 — not reaping"
        fi
    fi
}

# orphan_sweep_pass
#
# issue #225: the reap in cleanup_eligible_workers (kill-finished-workers.sh)
# only ever sees LIVE iss-N tmux windows, so a worktree whose window is
# already gone (session restart, docker daemon restart — cf. #217) can never
# be cleared by pr_poll_pass's reap_hit path above — it just gets logged
# once as orphan_no_window and would otherwise sit there forever. This runs
# reap-orphan-worktrees.sh, which walks worktree DIRECTORIES instead of tmux
# windows and has its own independent safety predicate (min-age, clean tree,
# PR finalized), on a much slower cadence (WATCH_ORPHAN_SWEEP_SECS) since
# it's a heavier full-directory sweep rather than a single gh round-trip.
# Failures are non-fatal, same policy as cleanup_eligible_workers.
#
# issue #237: deliberately NOT gated by WATCHER_AUTOCLOSE_MODE — always
# --pr-finalized. Every target here already has no live tmux window (that's
# the whole reason it's an orphan), so there's no scrollback left to
# preserve either way; the "leave CLOSED-without-merge open for inspection"
# motivation behind WATCHER_AUTOCLOSE_MODE doesn't apply to a window that's
# already gone.
orphan_sweep_pass() {
    local dry_arg=""
    [ "$DRY_RUN" = "1" ] && dry_arg="--dry-run"

    local out reaped
    out="$(cd "$PROJECT_DIR" && "$REAP_ORPHAN" --pr-finalized --yes $dry_arg 2>&1 || true)"
    reaped="$(sed -nE 's/^Done\. Reaped ([0-9]+) worktree\(s\).*/\1/p' <<<"$out" | tail -1)"
    reaped="${reaped:-0}"
    if [ "$reaped" != "0" ] || [ "$DRY_RUN" = "1" ]; then
        log_event watch.orphan_sweep "mode=pr-finalized dry_run=$DRY_RUN reaped=$reaped"
    fi
}

# stale_checkout_pass
#
# issue #641: this watcher executes scripts/ from $LLM_SWARM_DIR. If that
# checkout falls behind origin/<default> nothing says so, and the swarm keeps
# running pre-fix logic after a fix merged. Reads only the already-fetched
# remote-tracking ref (no network); silent when there is no origin or the
# checkout is not on the default branch. Notes once when first behind, again
# only when the gap doubles, and re-arms when the checkout catches up.
STALE_CHECKOUT_LAST_NOTED=0
stale_checkout_pass() {
    local n
    n="$(checkout_behind_count "$LLM_SWARM_DIR")"
    if [ -z "$n" ] || [ "$n" -eq 0 ]; then
        STALE_CHECKOUT_LAST_NOTED=0
        return 0
    fi
    if [ "$STALE_CHECKOUT_LAST_NOTED" -gt 0 ] && [ "$n" -lt $((STALE_CHECKOUT_LAST_NOTED * 2)) ]; then
        return 0
    fi
    echo "[$(date +%T)] WARN: runner checkout $LLM_SWARM_DIR is $n commit(s) behind origin; running pre-fix scripts"
    log_event watch.stale_checkout "behind=$n dir=$LLM_SWARM_DIR"
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would write coord-inbox stale-checkout note ($n behind)"
    elif coord_inbox_write stale_checkout "The runner checkout $LLM_SWARM_DIR is $n commit(s) behind origin (last fetched state), so this swarm is still running old script logic. Fix: git -C $LLM_SWARM_DIR pull --ff-only (needs a clean checkout on the default branch), then restart the watcher. Checked from the local remote ref only; fetch first if it looks too small."; then
        log_event coord.inbox.write "trigger=stale_checkout behind=$n"
    else
        echo "[$(date +%T)] WARN: failed to write coord-inbox stale-checkout note" >&2
        return 0
    fi
    STALE_CHECKOUT_LAST_NOTED=$n
}

# ready_sweep_pass
#
# issue #602: a worker runs pr-ready.sh seconds after pushing, gets refused
# because CI is still running, and exits. Nothing re-ran it, so drafts sat
# for hours with green CI (fand-app #1533/#1534). ready-sweep.sh retries
# drafts whose SWARM_DRAFT_REASON banner says ci-pending/ci-unknown. It keys
# off the PR list, not worktrees, because the worktree is often reaped first.
#
# issue #635: a "#P stale-wait: waiting on #N, ..." line means PR P's Next
# line still waits on a merge that already happened (fand-etl #1477 sat 16h
# that way). Each P:N pair gets ONE coord-inbox note, deduped in
# STALE_WAIT_NOTED; queueing any named brief stays the coordinator's call.
ready_sweep_pass() {
    local dry_arg="" out line key pr trig k
    local -A cfseen=()
    local -A ccseen=()
    local -A seen=()
    local -A pgseen=()
    local -A rfseen=()
    [ "$DRY_RUN" = "1" ] && dry_arg="--dry-run"
    out="$(cd "$PROJECT_DIR" && WATCH_STALE_WAIT_CHECK="$WATCH_STALE_WAIT_CHECK" "$READY_SWEEP" $dry_arg 2>&1)" || {
        log_event watch.ready_sweep "reason=sweep_failed"
        return 0
    }
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        echo "[$(date +%T)] ready-sweep: $line"
        # issue #739: a moved head whose CI could not be read as red (rate limit, re-run, pending).
        # Keep that head's dedup key alive; the key clears only when the head changes or the PR leaves.
        # Echoed but NOT logged as an event: it repeats every sweep for every moved-head draft (#869).
        if [[ "$line" =~ ^#([0-9]+)\ ci-failing-unconfirmed:.*\(sha=([0-9a-fA-F]+)\) ]]; then
            cfseen["${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"]=1
            continue
        fi
        log_event watch.ready_sweep "result=\"$line\""
        if [[ "$line" =~ ^#([0-9]+)\ ci-failing:.*\(sha=([0-9a-fA-F]+)\) ]]; then
            pr="${BASH_REMATCH[1]}" key="${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"
            cfseen[$key]=1
            [ -z "${CI_FAILING_NOTED[$key]:-}" ] || continue
            if [ "$DRY_RUN" = "1" ]; then
                echo "[DRY] would write coord-inbox ci-failing note for parked PR #$pr (sha ${BASH_REMATCH[2]})"
            elif coord_inbox_write ci_failing "Parked draft PR #$pr has red CI on ${BASH_REMATCH[2]:0:7}; its worker may already have ended (check for a live iss window first). If nobody owns the fix, queue a fix brief or push it yourself, then re-run pr-ready.sh $pr. One note per head sha." \
                "$(coord_meta pr="$pr" prs="$pr" headSha="${BASH_REMATCH[2]}")"; then
                log_event coord.inbox.write "trigger=ci_failing pr=$pr sha=${BASH_REMATCH[2]}"
                # coord_inbox_write drops a self-marker, so on_inbox_drop stays silent. Do NOT ring here:
                # coord_ring_doorbell can block on llm-start.sh under COORD_WAKE_LOCK and this pass runs in
                # run_watch_timer_loop. Queue it for ci_failing_ring_pass (capacity-loop process) instead.
                mkdir -p "$CI_FAILING_RING_DIR" 2>/dev/null && : > "$CI_FAILING_RING_DIR/$pr-${BASH_REMATCH[2]}" 2>/dev/null || true
            else
                echo "[$(date +%T)] WARN: failed to write coord-inbox ci-failing note for PR #$pr" >&2
                continue
            fi
            CI_FAILING_NOTED[$key]=1
            continue
        fi
        if [[ "$line" =~ ^#([0-9]+)\ ci-cancelled:.*\(sha=([0-9a-fA-F]+)\) ]]; then
            pr="${BASH_REMATCH[1]}" key="${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"
            ccseen[$key]=1
            [ -z "${CI_CANCELLED_NOTED[$key]:-}" ] || continue
            if [ "$DRY_RUN" = "1" ]; then
                echo "[DRY] would write coord-inbox ci-cancelled note for parked PR #$pr (sha ${BASH_REMATCH[2]})"
            elif coord_inbox_write ci_cancelled "Parked draft PR #$pr had its CI cancelled on ${BASH_REMATCH[2]:0:7} (runner offline or queued runs dropped), not a test failure. Re-run the cancelled run (gh run rerun <run-id>; find it with gh pr checks $pr), then run pr-ready.sh $pr once it is green. One note per head sha."; then
                log_event coord.inbox.write "trigger=ci_cancelled pr=$pr sha=${BASH_REMATCH[2]}"
            else
                echo "[$(date +%T)] WARN: failed to write coord-inbox ci-cancelled note for PR #$pr" >&2
                continue
            fi
            CI_CANCELLED_NOTED[$key]=1
            continue
        fi
        if [[ "$line" =~ ^#([0-9]+)\ (ci-pending|ci-unknown):\ still\ draft\ \(exit\ (1|124)\) ]]; then
            pr="${BASH_REMATCH[1]}" key="${BASH_REMATCH[1]}:${BASH_REMATCH[3]}"
            rfseen[$key]=1
            [ -z "${RETRY_FAILED_NOTED[$key]:-}" ] || continue
            if [ "$DRY_RUN" = "1" ]; then
                echo "[DRY] would write coord-inbox ready-retry note for PR #$pr (exit ${BASH_REMATCH[3]})"
            elif coord_inbox_write ready_retry_failed "Retrying pr-ready.sh on draft PR #$pr failed (exit ${BASH_REMATCH[3]}$([ "${BASH_REMATCH[3]}" = 124 ] && echo ', timed out')). The sweep will keep retrying, but check the PR: run pr-ready.sh $pr yourself and read its output. One note per PR and exit code."; then
                log_event coord.inbox.write "trigger=ready_retry_failed pr=$pr exit=${BASH_REMATCH[3]}"
            else
                echo "[$(date +%T)] WARN: failed to write coord-inbox ready-retry note for PR #$pr" >&2
                continue
            fi
            RETRY_FAILED_NOTED[$key]=1
            continue
        fi
        if [[ "$line" =~ ^#([0-9]+)\ parked-green:.*risk=([a-z]+),\ issue=([0-9]+|none),\ sha=([0-9a-fA-F]+) ]]; then
            pr="${BASH_REMATCH[1]}" key="${BASH_REMATCH[1]}:${BASH_REMATCH[4]}"
            local pg_risk="${BASH_REMATCH[2]}" pg_sha="${BASH_REMATCH[4]}" pg_issue="${BASH_REMATCH[3]}"
            pgseen[$key]=1
            [ -z "${PARKED_GREEN_HANDLED[$key]:-}" ] || continue
            # Note-only: this pass never runs pr-ready.sh on a banner-less draft (the
            # worker may still be working). The coordinator decides.
            # A comment-only coordinator hold (ready-sweep.sh only sees the body
            # banner). Not marked handled: re-checked next sweep, so a lift is picked up.
            if pr_comment_hold "$pr"; then continue; fi
            if [ "$DRY_RUN" = "1" ]; then
                echo "[DRY] would write coord-inbox parked-green note for draft PR #$pr (risk $pg_risk, sha ${pg_sha:0:7})"
                continue
            fi
            if coord_inbox_write parked_green "Draft PR #$pr is green with no banner; its worker may have parked (risk $pg_risk, head ${pg_sha:0:7}). Check for a live iss window first; if none, run pr-ready.sh $pr (it runs the self-review for this risk level). One note per head sha." \
                "$(coord_meta pr="$pr" prs="$pr" headSha="$pg_sha" risk="$pg_risk" issue="${pg_issue//none/}")"; then
                log_event coord.inbox.write "trigger=parked_green pr=$pr sha=$pg_sha"
            else
                echo "[$(date +%T)] WARN: failed to write coord-inbox parked-green note for PR #$pr" >&2
                continue
            fi
            PARKED_GREEN_HANDLED[$key]=1
            continue
        fi
        [[ "$line" =~ ^#([0-9]+)\ stale-wait:\ waiting\ on\ #([0-9]+) ]] || continue
        pr="${BASH_REMATCH[1]}" trig="${BASH_REMATCH[2]}" key="$pr:$trig"
        seen[$key]=1
        [ -z "${STALE_WAIT_NOTED[$key]:-}" ] || continue
        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would write coord-inbox stale-wait note for PR #$pr (waits on merged #$trig)"
        elif coord_inbox_write stale_wait "PR #$pr's **Next:** line is still waiting on #$trig to merge, but #$trig merged at ${line##*merged at }. Do that action now (or queue the brief it names), then rewrite PR #$pr's Next line to who acts next — waiting on what."; then
            log_event coord.inbox.write "trigger=stale_wait pr=$pr waits_on=$trig"
        else
            echo "[$(date +%T)] WARN: failed to write coord-inbox stale-wait note for PR #$pr" >&2
            continue
        fi
        STALE_WAIT_NOTED[$key]=1
    done <<<"$out"
    for k in "${!STALE_WAIT_NOTED[@]}"; do
        [ -n "${seen[$k]:-}" ] || unset 'STALE_WAIT_NOTED[$k]'
    done
    for k in "${!CI_FAILING_NOTED[@]}"; do
        [ -n "${cfseen[$k]:-}" ] || unset 'CI_FAILING_NOTED[$k]'
    done
    for k in "${!CI_CANCELLED_NOTED[@]}"; do
        [ -n "${ccseen[$k]:-}" ] || unset 'CI_CANCELLED_NOTED[$k]'
    done
    for k in "${!RETRY_FAILED_NOTED[@]}"; do
        [ -n "${rfseen[$k]:-}" ] || unset 'RETRY_FAILED_NOTED[$k]'
    done
    for k in "${!PARKED_GREEN_HANDLED[@]}"; do
        [ -n "${pgseen[$k]:-}" ] || unset 'PARKED_GREEN_HANDLED[$k]'
    done
}

# swarm_already_reaped <issue> <since-iso8601>
#
# issue #392 noise control: true if a reap.window event for this issue was
# logged at/after $since — i.e. this swarm's OWN pr_poll_pass/
# cleanup_eligible_workers pipeline already reaped it within the very
# window activity_poll_pass is looking at, so announcing it again here
# would just be the swarm waking itself over its own action. String
# comparison against the log line's leading ISO8601 timestamp field is
# enough (no date-parsing dependency needed): the format is fixed-width, so
# lexicographic order matches chronological order.
swarm_already_reaped() {
    local issue="$1" since="$2"
    [ -f "$EVENTS_LOG" ] || return 1
    awk -v since="$since" -v needle="issue=$issue " '
        $1 >= since && $2 == "reap.window" && index($0, needle) { found=1; exit }
        END { exit !found }
    ' "$EVENTS_LOG"
}

# swarm_self_merged <field> <value> <since-iso8601>
#
# issue #1166: true if swarm-merge.sh logged `merge.done` with <field>=<value>
# (field is pr or issue) at/after $since. The swarm merged that PR itself, so
# announcing it as outside activity is noise. Merges done in the web UI or via
# raw `gh pr merge` log no merge.done and are still announced. Same awk/cursor
# idiom as swarm_already_reaped.
swarm_self_merged() {
    local field="$1" value="$2" since="$3"
    [ -f "$EVENTS_LOG" ] || return 1
    awk -v since="$since" -v needle="$field=$value " '
        $1 >= since && $2 == "merge.done" && index($0 " ", needle) { found=1; exit }
        END { exit !found }
    ' "$EVENTS_LOG"
}

# activity_worktree_still_live <issue>
#
# issue #392 self-review: deliberately NOT is_own_worktree_dir (used by
# pr_poll_pass et al) for two reasons, both because that helper's
# safety direction is backwards for THIS caller:
#   1. is_own_worktree_dir alone never checks `-d` — it only asks git
#      whether the path is a REGISTERED worktree, which stays true for a
#      prunable entry whose directory a reap already `rm -rf`'d
#      (kill-worktree.sh does exactly that; provision-worker.sh's own
#      operator-facing docs describe manual removal the same way) until a
#      `git worktree prune` happens to run. pr_poll_pass avoids this with
#      its own `[ ! -d "$wt_dir" ] || ! is_own_worktree_dir "$wt_dir"`
#      combination (mirrored in own_wt_dir_for_issue) — replicated here.
#   2. On a git error (or an empty worktree list), is_own_worktree_dir
#      fails OPEN — "yes, treat this as live" — which is the right default
#      for pr_poll_pass/orphan_sweep_pass (uncertain -> don't reap
#      something real) but the WRONG default here: for this poll, "treat
#      as live" means "don't announce it," and staying silent on a
#      genuine out-of-band merge/close is the exact failure #392 exists to
#      close. So this fails CLOSED instead — on any git error, "not
#      confirmed live" (proceed to announce) rather than "assume live"
#      (silently skip forever, since a merge announcement not made this
#      tick will fall out of the cursor's window and never come back).
activity_worktree_still_live() {
    local issue="$1"
    # Deliberately a SEPARATE `local` from the one above, not `local
    # issue="$1" wt_dir="...$issue"` (shellcheck SC2318): bash does not
    # make an earlier name=value in the SAME `local` statement visible to
    # a later one in that statement, so `wt_dir` would silently pick up
    # whatever `issue` already meant in an ANCESTOR call frame (bash
    # locals are dynamically scoped) — under `set -u`, with no such
    # ancestor variable, that's a hard "unbound variable" crash instead.
    local wt_dir="$WORKSPACE/wt-issue-$issue"
    [ -d "$wt_dir" ] || return 1
    local wt_list
    wt_list="$(git -C "$PROJECT_DIR" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2}')" || return 1
    grep -Fxq "$wt_dir" <<< "$wt_list"
}

# activity_poll_pass
#
# issue #392: pr_poll_pass/orphan_sweep_pass above exist to REAP — both only
# ever look at PRs/worktrees this swarm still has a live tmux window or
# worktree directory for. Once a worker is reaped, its PR/issue drops out of
# both passes entirely, so an operator action taken later, entirely
# out-of-band (merging/closing a PR, closing an issue, straight in the
# GitHub web UI), produces no wake at all: no new outcome.json (the wake
# channel is worker-outcome-file-driven), no live worktree left to poll
# from, nothing. See WATCH_ACTIVITY_POLL_SECS's header comment for the
# incident this closes.
#
# Runs on its own timer, independent of the reap passes: two `gh ... list
# --search "<field>:>=<cursor>"` calls per tick using LAST_ACTIVITY_POLL_TS
# as a moving cursor, so each merge/close is returned exactly once — the
# NEXT tick's window starts right after this tick's — rather than needing a
# separate per-item dedup map. The cursor only advances once BOTH queries
# have actually succeeded, so a transient gh failure re-tries the same
# window next tick instead of silently skipping it.
#
# issue #392 self-review (second finding): the cursor must also NOT advance
# past an item that was found but never successfully announced (on_activity
# returned 1 — debounced, or its llm-start.sh call failed). ACTIVITY_
# ANNOUNCED_PR/_ISSUE only guards against DOUBLE-announcing something still
# inside the gh query window; once the cursor moves past an item's merge/
# close time, gh's `merged:>=cursor` search will never return it again,
# REGARDLESS of dedup-map state — so advancing unconditionally, before
# knowing whether the wake actually landed, would drop that item forever
# (the exact "parked on pending" bug #392 exists to fix — the two ARE the
# same bug at different layers). So the cursor only advances when every
# candidate this tick either produced no pending items at all (nothing to
# lose) or on_activity actually succeeded for the pending ones; a
# debounced/failed on_activity call leaves LAST_ACTIVITY_POLL_TS exactly
# where it was, so the identical window (now growing, since $since stays
# fixed while real time passes) is re-queried — and the item re-found — on
# the very next tick.
#
# issue #392 self-review: swarm_already_reaped only catches a merge the
# swarm's OWN reap.window pipeline has already LOGGED — there's a real gap
# between a swarm-driven merge and that log line landing (up to
# WATCH_PR_POLL_SECS, longer if the kill gate defers), during which this
# poll would otherwise announce the swarm's own merge as if an operator did
# it out-of-band. This feature exists for workers "reaped long ago" (see
# header comment above) — a still-live worktree/window means pr_poll_pass's
# own reap machinery hasn't gotten to it yet, which is exactly that gap, so
# a merged PR (or closed issue) whose $WORKSPACE/wt-issue-<N> worktree
# still exists is skipped here too (reason=skipped_worktree_live) and left
# for pr_poll_pass to handle on its own next tick.
activity_poll_pass() {
    local since="$LAST_ACTIVITY_POLL_TS"
    local now_epoch new_cursor
    now_epoch=$(date +%s)

    local merged_prs closed_issues from_mirror=0 mirror_cap=""
    # issue #1210: GITHUB_SOURCE=cminder asks the mirror for refs updated since
    # the cursor (0 gh calls). Both reads must succeed and closeSkipped must be
    # false (a skipped close pass can miss a merge for good); otherwise this
    # pass falls back to the two gh searches below. updatedSince also returns a
    # merged PR that merely got a comment; ACTIVITY_ANNOUNCED_* dedups repeats.
    if github_source_is_cminder; then
        local m_pr m_is
        if m_pr="$(github_refs_fetch PR MERGED 100 "$since")" && m_is="$(github_refs_fetch ISSUE CLOSED 100 "$since")"; then
            if [ "$(jq -r '.sync.closeSkipped // false' <<< "$m_pr")" = "true" ] \
                || [ "$(jq -r '.sync.closeSkipped // false' <<< "$m_is")" = "true" ]; then
                github_source_note fallback "reason=close_skipped"
            else
                # The mirror can lag GitHub by up to GITHUB_CMINDER_MAX_STALE_SECS: a merge
                # GitHub has but the mirror has not synced yet carries an update time
                # older than a wall-clock cursor, so it would never be returned. Cap
                # the next cursor at the older sync time (minus the overlap). No
                # usable sync time = no safe cap = use gh for this pass.
                local ok_epoch sync_ok
                for sync_ok in "$(jq -r '.sync.lastOkAt // ""' <<< "$m_pr")" "$(jq -r '.sync.lastOkAt // ""' <<< "$m_is")"; do
                    ok_epoch="$(date -d "$sync_ok" +%s 2>/dev/null)" || ok_epoch=""
                    if [ -z "$ok_epoch" ]; then mirror_cap=""; break; fi
                    if [ -z "$mirror_cap" ] || [ "$ok_epoch" -lt "$mirror_cap" ]; then mirror_cap="$ok_epoch"; fi
                done
                if [ -z "$mirror_cap" ]; then
                    github_source_note fallback "reason=no_sync_time"
                else
                    merged_prs="$(jq -r '.refs[] | "\(.number)\t\(.title)\t\(.branch // "")"' <<< "$m_pr" 2>/dev/null)" || merged_prs=""
                    closed_issues="$(jq -r '.refs[] | "\(.number)\t\(.title)"' <<< "$m_is" 2>/dev/null)" || closed_issues=""
                    from_mirror=1
                fi
            fi
        fi
    fi
    if [ "$from_mirror" = "0" ]; then
    merged_prs="$(cd "$PROJECT_DIR" && gh pr list --state merged --limit 100 \
            --search "merged:>=$since" \
            --json number,title,headRefName \
            --jq '.[] | "\(.number)\t\(.title)\t\(.headRefName)"' 2>/dev/null)" || {
        log_event activity_poll.error "reason=gh_pr_list_failed"
        return 0
    }
    closed_issues="$(cd "$PROJECT_DIR" && gh issue list --state closed --limit 100 \
            --search "closed:>=$since" \
            --json number,title \
            --jq '.[] | "\(.number)\t\(.title)"' 2>/dev/null)" || {
        log_event activity_poll.error "reason=gh_issue_list_failed"
        return 0
    }
    fi

    # Both queries succeeded. Compute the candidate next cursor —
    # ACTIVITY_POLL_OVERLAP_SECS BEHIND now, not AT now (issue #392
    # self-review): gh's search index can lag the actual merge/close by a
    # few seconds, so cutting the cursor exactly at query time risks
    # permanently skipping an item indexed just after this query ran. The
    # ACTIVITY_ANNOUNCED_PR/_ISSUE maps guard the resulting overlap window
    # against double-announcing — but do NOT assign this to
    # LAST_ACTIVITY_POLL_TS yet: whether it's safe to advance at all
    # depends on whether every pending item below actually gets announced
    # (see this function's header comment, second self-review finding).
    new_cursor="$(date -u -d "@$((now_epoch - ACTIVITY_POLL_OVERLAP_SECS))" +'%Y-%m-%dT%H:%M:%SZ')"
    # Never move backwards — a since that already exceeds the overlapped
    # cursor (WATCH_ACTIVITY_POLL_SECS < ACTIVITY_POLL_OVERLAP_SECS) would
    # otherwise re-query a window this tick already covered.
    if [ "$from_mirror" = "1" ] && [ -n "$mirror_cap" ]; then
        local cap_cursor
        cap_cursor="$(date -u -d "@$((mirror_cap - ACTIVITY_POLL_OVERLAP_SECS))" +'%Y-%m-%dT%H:%M:%SZ')"
        [[ "$cap_cursor" > "$new_cursor" ]] || new_cursor="$cap_cursor"
    fi
    [[ "$new_cursor" > "$since" ]] || new_cursor="$since"

    if [ -z "$merged_prs" ] && [ -z "$closed_issues" ]; then
        LAST_ACTIVITY_POLL_TS="$new_cursor"
        return 0
    fi

    # ACTIVITY_ANNOUNCED_PR/_ISSUE are only marked AFTER a successful
    # (non-debounced) on_activity call below — not here, per-item — so a
    # debounced wake (on_activity returns 1) doesn't permanently lose these
    # items: leaving them unmarked means a later tick, while they're still
    # inside the gh query's cursor window, gets to retry announcing them.
    local pr_number title branch issue lines="" pending_prs=() pending_issues=()
    while IFS=$'\t' read -r pr_number title branch; do
        [ -n "$pr_number" ] || continue
        [ -n "${ACTIVITY_ANNOUNCED_PR[$pr_number]:-}" ] && continue
        issue=""
        case "$branch" in
            fix/issue-*)
                issue="${branch#fix/issue-}"
                [[ "$issue" =~ ^[0-9]+$ ]] || issue=""
                ;;
        esac
        if [ -n "$issue" ] && swarm_already_reaped "$issue" "$since"; then
            log_event watch.activity_poll "reason=skipped_self_reaped pr=$pr_number issue=$issue"
            continue
        fi
        if [ -n "$issue" ] && activity_worktree_still_live "$issue"; then
            log_event watch.activity_poll "reason=skipped_worktree_live pr=$pr_number issue=$issue"
            continue
        fi
        if swarm_self_merged pr "$pr_number" "$since"; then
            log_event watch.activity_poll "reason=skipped_self_merged pr=$pr_number issue=${issue:-none}"
            continue
        fi
        pending_prs+=("$pr_number")
        lines="$lines"$'\n'"PR #$pr_number merged: $title"
    done <<< "$merged_prs"

    local issue_number
    while IFS=$'\t' read -r issue_number title; do
        [ -n "$issue_number" ] || continue
        [ -n "${ACTIVITY_ANNOUNCED_ISSUE[$issue_number]:-}" ] && continue
        # A merged PR with "Closes #N" auto-closes issue #N too — without
        # these two checks, a merge already suppressed above (self-reaped
        # or worktree-live) would still slip through here as a same-event
        # "Issue #N closed" line.
        if swarm_already_reaped "$issue_number" "$since"; then
            log_event watch.activity_poll "reason=skipped_self_reaped issue=$issue_number"
            continue
        fi
        if activity_worktree_still_live "$issue_number"; then
            log_event watch.activity_poll "reason=skipped_worktree_live issue=$issue_number"
            continue
        fi
        if swarm_self_merged issue "$issue_number" "$since"; then
            log_event watch.activity_poll "reason=skipped_self_merged issue=$issue_number"
            continue
        fi
        pending_issues+=("$issue_number")
        lines="$lines"$'\n'"Issue #$issue_number closed: $title"
    done <<< "$closed_issues"

    lines="${lines#$'\n'}"
    if [ -z "$lines" ]; then
        # Every candidate this tick was already handled (self-reaped,
        # worktree-live, or previously announced) — nothing pending means
        # nothing to lose, so it's safe to advance past this whole window.
        LAST_ACTIVITY_POLL_TS="$new_cursor"
        return 0
    fi

    log_event watch.activity_poll "reason=detected count=$(grep -c . <<< "$lines")"
    if on_activity "$lines"; then
        local p
        for p in "${pending_prs[@]}"; do ACTIVITY_ANNOUNCED_PR[$p]=1; done
        for p in "${pending_issues[@]}"; do ACTIVITY_ANNOUNCED_ISSUE[$p]=1; done
        # Only NOW is it safe to advance the cursor: every pending item was
        # actually announced. A debounced/failed on_activity call (return
        # 1) intentionally leaves LAST_ACTIVITY_POLL_TS untouched — see
        # this function's header comment.
        LAST_ACTIVITY_POLL_TS="$new_cursor"
    fi
}

# oob_default_branch
#
# issue #1203: echoes the default branch name from the local remote refs
# (origin/HEAD, else origin/main or origin/master); empty when unknown.
oob_default_branch() {
    local ref
    ref="$(git -C "$PROJECT_DIR" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)"
    if [ -z "$ref" ]; then
        for ref in origin/main origin/master; do
            git -C "$PROJECT_DIR" show-ref --verify --quiet "refs/remotes/$ref" 2>/dev/null && break
            ref=""
        done
    fi
    printf '%s' "${ref#origin/}"
}

# oob_merge_alert_pass
#
# issue #1203: alert on a PR merged into the default branch outside
# swarm-merge.sh / worker-merge.sh. See WATCH_OOB_MERGE_ALERT's header comment.
# A merge is "ours" when events.log has `merge.done pr=<N>` (swarm-merge.sh) or
# the PR carries a SWARM_WORKER_MERGE audit comment (worker-merge.sh). Anything
# else gets one urgent coord-inbox note and one Needs-you item.
#
# Cursor: like activity_poll_pass it advances only after a successful gh query,
# but it trails now by the grace window plus the overlap, so a merge too young
# to judge is re-queried next pass (independent of the sweep interval: an
# unjudged merge is always newer than now-grace, hence newer than the cursor).
# It also stays put when any alert or comment read in the pass failed, so that
# merge is re-queried however old it has become. OOB_MERGE_ALERTED stops the
# overlap from re-alerting, and is marked only after the inbox note landed.
# GitHub quota: the list query carries no comments; a PR's comments are read
# (gh pr view) only when it has no merge.done event and is about to alert.
oob_merge_alert_pass() {
    [ "$WATCH_OOB_MERGE_ALERT" = "1" ] || return 0
    local since="$LAST_OOB_MERGE_TS" now_epoch cutoff new_cursor rows
    now_epoch=$(date +%s)
    cutoff="$(date -u -d "@$((now_epoch - WATCH_OOB_MERGE_GRACE_SECS))" +'%Y-%m-%dT%H:%M:%SZ')"
    rows="$(cd "$PROJECT_DIR" && gh pr list --state merged --limit 100 \
            --search "merged:>=$since" \
            --json number,title,url,baseRefName,headRefOid,mergeCommit,mergedAt,mergedBy \
            --jq '.[] | [.number, (.url // "-"), (.baseRefName // "-"), (.headRefOid // "-"), ((.mergeCommit.oid) // "-"), (.mergedAt // "-"), ((.mergedBy.login) // "-"), ((.title // "-") | gsub("[\\t\\n\\r]"; " "))] | @tsv' 2>/dev/null)" || {
        log_event oob_merge.error "reason=gh_pr_list_failed"
        return 0
    }
    new_cursor="$(date -u -d "@$((now_epoch - WATCH_OOB_MERGE_GRACE_SECS - ACTIVITY_POLL_OVERLAP_SECS))" +'%Y-%m-%dT%H:%M:%SZ')"
    [[ "$new_cursor" > "$since" ]] || new_cursor="$since"

    local default_branch
    default_branch="$(oob_default_branch)"
    local num url base head merge_sha merged_at by worker title failed=0
    # Every field is non-empty ("-" placeholder): read collapses adjacent tabs.
    while IFS=$'\t' read -r num url base head merge_sha merged_at by title; do
        [ -n "$num" ] || continue
        [ "$by" != "-" ] || by=""
        [ "$merge_sha" != "-" ] || merge_sha=""
        [ -z "${OOB_MERGE_ALERTED[$num]:-}" ] || continue
        # Only the default branch matters; with it unknown, judge every base.
        [ -z "$default_branch" ] || [ "$base" = "$default_branch" ] || continue
        # Too young to judge: the merge scripts record themselves after gh returns.
        [[ "$merged_at" > "$cutoff" ]] && continue
        if swarm_self_merged pr "$num" "0"; then
            OOB_MERGE_ALERTED[$num]=1
            continue
        fi
        # Comments are read only here, for a PR about to alert (issue #1203: the
        # list query used to fetch every PR's comments, burning GraphQL quota).
        worker="$(cd "$PROJECT_DIR" && gh pr view "$num" --json comments \
                --jq '([.comments[]?.body] | any(test("<!-- SWARM_WORKER_MERGE:"))) | tostring' 2>/dev/null)" || {
            log_event oob_merge.error "reason=gh_pr_view_failed pr=$num"
            failed=1
            continue
        }
        if [ "$worker" = "true" ]; then
            OOB_MERGE_ALERTED[$num]=1
            continue
        fi
        if oob_merge_alert "$num" "$url" "$head" "$merge_sha" "${by:-unknown}" "$merged_at" "$title"; then
            OOB_MERGE_ALERTED[$num]=1
        else
            failed=1
        fi
    done <<< "$rows"
    # A failed alert or comment read keeps the old cursor so the next pass
    # re-queries that merge (OOB_MERGE_ALERTED keeps the rest from re-alerting).
    [ "$failed" = "0" ] && LAST_OOB_MERGE_TS="$new_cursor"
    return 0
}

# oob_merge_alert <pr> <url> <head> <merge-sha> <merged-by> <merged-at> <title>
#
# issue #1203: files the coord-inbox note (urgent: kind oob_merge is not in the
# batched list) and the Needs-you item. Returns non-zero only when the inbox
# note could not be written, so the caller retries next pass.
oob_merge_alert() {
    local pr="$1" url="$2" head="$3" merge_sha="$4" by="$5" merged_at="$6" title="$7"
    local proj revert body label
    proj="$(basename "$PROJECT_DIR")"
    revert="gh pr revert $pr"
    log_event oob_merge.detected "pr=$pr by=$by head=${head:0:12} merged_at=$merged_at"
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would alert: PR #$pr merged outside the merge scripts by $by"
        return 0
    fi
    body="$(printf 'PR #%s merged outside the swarm'"'"'s merge scripts by %s, head %s (issue #1203).\n\nTitle: %s\nURL: %s\nMerged at: %s\nMerge commit: %s\n\nNo merge.done event in events.log and no SWARM_WORKER_MERGE audit comment exist for this PR, so it did not go through swarm-merge.sh or worker-merge.sh: none of their gates (CI, review, holds, migration check) ran. This may simply be the operator merging in the GitHub web UI; if so, dismiss it.\n\nInspect: gh pr view %s\nRevert (opens a revert PR, changes nothing directly): %s\n' \
        "$pr" "$by" "${head:0:12}" "$title" "$url" "$merged_at" "${merge_sha:-unknown}" "$pr" "$revert")"
    coord_inbox_write oob_merge "$body" || {
        echo "[$(date +%T)] WARN: failed to write coord-inbox oob_merge entry for PR #$pr" >&2
        return 1
    }
    log_event coord.inbox.write "trigger=oob_merge pr=$pr"
    if [ -x "$SCRIPT_DIR/needs-you.sh" ]; then
        label="$(timeout 60 "$SCRIPT_DIR/needs-you.sh" add --project "$PROJECT_DIR" --kind todo --check-source operator \
            --title "PR $pr merged outside the swarm's merge scripts by $by (head ${head:0:12})" \
            --background "PR $pr in $proj was merged into the default branch without going through the swarm's merge scripts, so none of their checks (CI green, self-review, hold labels, migration collision) ran for it. It was merged by $by; if that was you in the GitHub web UI, nothing is wrong and you can dismiss this." \
            --do "Run \`gh pr view $pr\` to see who merged it and what changed; if it should not have landed, run \`$revert\`." \
            --url "$url" \
            --risk "Unreviewed code may be on the default branch, and other PRs may now build on it" \
            --rec "Check the PR now; dismiss if the merge was yours." \
            --default "Nothing is reverted; the merge stays on the default branch." \
            2>/dev/null)" || label=""
        [ -n "$label" ] || log_event oob_merge.needs_you_failed "pr=$pr"
    fi
    return 0
}

# wt_reap_event_since <issue> <since-iso8601>
#
# True if a `reap.worktree` event (kill-worktree.sh, and now
# reap-orphan-worktrees.sh's dangling path / swarm-merge.sh's fallback
# removal — all three log it, issue #439) for this issue was logged
# at/after $since. Mirrors swarm_already_reaped's exact awk/cursor idiom
# above — events.log's fixed-width ISO8601 timestamp field sorts
# lexicographically, so no date-parsing dependency is needed.
#
# issue #439 self-review (round 4): deliberately `reap.worktree` ONLY, not
# `reap.window` too, despite kill-finished-workers.sh logging reap.window
# for EVERY kill (including its default window-only mode, with no
# --with-worktree, which never touches the worktree directory at all).
# Trusting reap.window here would let an unrelated window-only kill for
# this issue mask a genuinely unblessed worktree removal that happened to
# land in the same lookback window — every path that actually removes a
# worktree (kill-worktree.sh, reap-orphan-worktrees.sh's dangling `rm -rf`,
# swarm-merge.sh's fallback removal) already logs reap.worktree itself, so
# reap.window brings no additional real coverage, only a false-negative
# risk.
#
# issue #835: also accepts `worktree.discarded` — provision-worker.sh logs it
# when a cap refusal (spawn_stagger, host_load, ...) removes the empty
# worktree that same call created. That removal is blessed; without this the
# sweep raised a worktree_vanished alarm for it. A bare rm -rf logs neither.
wt_reap_event_since() {
    local issue="$1" since="$2"
    [ -f "$EVENTS_LOG" ] || return 1
    awk -v since="$since" -v needle="issue=$issue " '
        $1 >= since && ($2 == "reap.worktree" || $2 == "worktree.discarded") && index($0, needle) { found=1; exit }
        END { exit !found }
    ' "$EVENTS_LOG"
}

# unblessed_worktree_vanish_notify <issue> <dir>
#
# issue #439: writes a coord-inbox entry (issue #430 idiom — durable, no
# doorbell) pointing at the same salvage/PR-history trail a human would
# have to check by hand. By the time this fires the worktree is already
# gone, so there's nothing left here to act on urgently — the value is
# making sure the coordinator goes and checks .swarm/salvaged/ and the
# issue's own PR history before trusting that nothing was lost.
unblessed_worktree_vanish_notify() {
    local issue="$1" dir="$2"
    local body
    body="A worktree this swarm was tracking (issue #$issue, $dir) disappeared with no reap.worktree event logged for it since it was last confirmed present. That's the signature of a bare \`git worktree remove\` or \`rm -rf\` run outside every blessed reap path (kill-worktree.sh and its callers all log reap.worktree on removal — issue #439) — no salvage ran, so any brief still sitting in that worktree's .swarm/tasks/{inbox,processing,outbox}/ was destroyed, not preserved under .swarm/salvaged/iss-$issue/.
Check .swarm/salvaged/iss-$issue/ (won't exist if nothing was queued), check issue #$issue's PR history for a SWARM_PENDING_BRIEF marker that never got a matching cleared/orphaned follow-up, and re-file any lost work as a fresh issue if the PR already merged past it."
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would write coord-inbox worktree-vanished entry for issue #$issue"
        return 0
    fi
    if coord_inbox_write worktree_vanished "$body"; then
        log_event coord.inbox.write "trigger=worktree_vanished issue=$issue"
    else
        echo "[$(date +%T)] WARN: failed to write coord-inbox worktree-vanished entry for issue #$issue" >&2
    fi
}

# worktree_vanish_sweep_pass
#
# issue #439: detects a worktree removed outside every blessed reap path —
# see WATCH_WORKTREE_SWEEP_SECS's header comment for the full incident
# (SAMlytics wt-issue-296: a queued follow-up brief destroyed with no event
# and no salvage). Diffs the current own-worktree inventory
# (own_worktree_dirs_for_scan, the same #357-safe enumeration pr_poll_pass/
# activity_poll_pass use) against KNOWN_WORKTREE_SEEN. The first tick only
# seeds the map — a worktree already gone before the watcher started was
# never "watched" disappear, so it's not this sweep's business. Every dir
# still present each tick gets its last-seen timestamp bumped, which is
# also what bounds wt_reap_event_since's search window tightly (only needs
# to cover the gap since the previous tick, not this worktree's entire
# life).
#
# issue #439 self-review (round 3): "current" REQUIRES `[ -d "$dir" ]`, not
# just git's own registration. `git worktree list` (what
# own_worktree_dirs_for_scan reads) keeps listing a worktree whose
# directory was `rm -rf`'d directly — as opposed to `git worktree
# remove`d — until something runs `git worktree prune` or otherwise
# touches the registration, which can be long after the directory itself
# (and anything queued inside it) is already gone. Without this check, a
# bare `rm -rf` — the SAMlytics incident's actual leading hypothesis,
# alongside `git worktree remove --force` — would stay "present" in this
# diff forever, and the eventual dangling-registration cleanup
# (reap_dangling) would then log a blessed reap.worktree for it, silently
# retconning a real unblessed removal into a non-event.
#
# issue #439 self-review (round 5, corrected round 10): guards against a
# transient git failure being misread as "every tracked worktree vanished
# in the same tick". own_worktree_dirs_for_scan can legitimately return
# EMPTY with no error at all when git itself is healthy but this project
# genuinely has zero registered worktrees right now — a real, common tick
# this sweep must still process correctly (e.g. a bulk
# `kill-finished-workers.sh --all --with-worktree` reaping everything at
# once is exactly this case, and every one of those removals already has
# its own reap.worktree event). The DIFFERENT failure this guards against
# is `git worktree list` itself glitching for a tick while the repo is
# otherwise fine.
#
# Round 10: probes `git worktree list` directly, not `rev-parse
# --git-common-dir` (round 5's original probe). Those are different git
# operations that fail independently — a round-9 self-review caveat
# confirmed a `worktree list`-specific glitch could return empty with
# rc 0 while `rev-parse --git-common-dir` (much cheaper plumbing, no
# worktree-registry read at all) still succeeds fine, defeating the whole
# point of this guard. own_worktree_dirs_for_scan's own health probe
# (used only on ITS empty-fallback path) has the same mismatch, but that
# path already has a second fallback (the raw wt-issue-* glob) covering
# it; this sweep has no such fallback, so it needs the precise probe.
worktree_vanish_sweep_pass() {
    local dir issue now_epoch since found seen
    now_epoch=$(date +%s)

    if ! git -C "$PROJECT_DIR" worktree list >/dev/null 2>&1; then
        log_event watch.worktree_sweep.error "reason=git_unavailable"
        return 1
    fi

    local -a current_dirs=()
    # issue #835: key on the canonical path so two spellings of one worktree
    # (/opt/work/... vs /mnt/wd1t/... symlink) are one entry, one alarm.
    while IFS= read -r dir; do
        [ -n "$dir" ] && [ -d "$dir" ] && current_dirs+=("$(realpath -m -- "$dir" 2>/dev/null || printf '%s' "$dir")")
    done < <(own_worktree_dirs_for_scan "$PROJECT_DIR")

    if [ "$WT_INVENTORY_SEEDED" != "1" ]; then
        for dir in "${current_dirs[@]}"; do
            KNOWN_WORKTREE_SEEN["$dir"]=$now_epoch
        done
        WT_INVENTORY_SEEDED=1
        return 0
    fi

    for dir in "${!KNOWN_WORKTREE_SEEN[@]}"; do
        found=0
        for seen in "${current_dirs[@]}"; do
            [ "$seen" = "$dir" ] && { found=1; break; }
        done
        [ "$found" = "1" ] && continue

        issue="$(basename "$dir" | sed -nE 's/^wt-issue-([0-9]+)$/\1/p')"
        # issue #439 self-review (round 6, widened in round 7): padded
        # back by TWO sweep intervals, not the bare last-seen timestamp.
        # A `git worktree remove` on a large worktree (or the compose-down
        # step immediately before it) can take real wall-clock time — long
        # enough to span a tick or two — during which the directory still
        # exists (still present in this tick's scan), so its last-seen
        # timestamp keeps advancing while the removal is still in flight.
        # issue #446 self-review moved kill-worktree.sh's reap.worktree
        # logging to AFTER a successful removal, not before as this
        # comment originally said — so the event now lands essentially
        # back-to-back with the directory's actual disappearance, rather
        # than sitting on record however long the removal then takes. The
        # 2x buffer is no longer load-bearing for that original multi-tick
        # scenario, but it's kept anyway as cheap defense-in-depth against
        # ordinary tick-cadence slop and the sub-second gap between the
        # removal finishing and the log line executing (see
        # kill-worktree.sh's own comment on that trade-off). Without
        # enough buffer, the eventual tick that finally sees the dir gone
        # could compute a `since` later than that event's own timestamp,
        # and wt_reap_event_since's `$1 >= since` would then miss it — a
        # blessed removal gets flagged as unblessed (noise: one spurious
        # coord-inbox entry, not data loss — the worktree and its salvage
        # state are exactly what they'd be either way). Same
        # bounded-overlap idiom as ACTIVITY_POLL_OVERLAP_SECS elsewhere in
        # this file.
        since="$(date -u -d "@$(( KNOWN_WORKTREE_SEEN[$dir] - 2 * WATCH_WORKTREE_SWEEP_SECS ))" +'%Y-%m-%dT%H:%M:%SZ')"
        if [ -z "$issue" ] || ! wt_reap_event_since "$issue" "$since"; then
            log_event watch.worktree_vanished "issue=${issue:-?} dir=$dir reason=no_reap_event"
            unblessed_worktree_vanish_notify "${issue:-?}" "$dir"
        fi
        unset 'KNOWN_WORKTREE_SEEN[$dir]'
    done

    for dir in "${current_dirs[@]}"; do
        KNOWN_WORKTREE_SEEN["$dir"]=$now_epoch
    done
}

# post_pending_brief_marker_sweep <pr#> <worktree-dir> <brief-file>
#
# issue #439: posts the same `<!-- SWARM_PENDING_BRIEF: queued -->` anchor
# comment/idempotency contract as requeue.sh's notify_pr_pending_brief —
# worker-listener.sh's clear_pr_pending_brief_marker clears either one the
# same way — but written from the watcher's own vantage point: it doesn't
# know which requeue.sh call is responsible or what the listener's pane
# state was at queue time, only that a real brief is sitting unclaimed
# right now. Mirrors kill-worktree.sh's notify_pr_brief_orphaned in
# independently composing its own body rather than sourcing requeue.sh's —
# same self-contained-scripts convention as this file's other local
# helpers (see e.g. mtime_epoch elsewhere in this codebase).
post_pending_brief_marker_sweep() {
    local pr="$1" wt="$2" brief_file="$3"
    local -a comment_body=()
    comment_body+=('<!-- SWARM_PENDING_BRIEF: queued -->')
    comment_body+=(':warning: **Swarm: a follow-up brief is queued for the worker on this PR** (found by coordinator-watch.sh'"'"'s periodic sweep, issue #439 — most likely queued before this PR existed, so requeue.sh'"'"'s own marker never posted).')
    comment_body+=('')
    comment_body+=('Merging now may ship without that queued fix.')

    if [ -r "$brief_file" ]; then
        local max_lines=20 total excerpt
        total="$(wc -l < "$brief_file" 2>/dev/null || echo 0)"
        excerpt="$(head -n "$max_lines" "$brief_file" 2>/dev/null | cut -c1-200 | sed -e 's/`\{6,\}/[fence]/g')"
        if [ -n "$excerpt" ]; then
            comment_body+=('')
            comment_body+=('<details><summary><b>What was queued</b> (head of the brief — judge severity without leaving this page)</summary>')
            comment_body+=('')
            comment_body+=('``````text')
            comment_body+=("$excerpt")
            [ "${total:-0}" -gt "$max_lines" ] && comment_body+=("$(printf '… truncated (%s more lines)' "$((total - max_lines))")")
            comment_body+=('``````')
            comment_body+=('</details>')
        fi
    fi

    comment_body+=('')
    comment_body+=('**Next steps — pick one:**')
    comment_body+=('')
    comment_body+=("$(printf '1. **Check whether it is still pending** — on the swarm host:\n   ```bash\n   ls -1 %s/.swarm/tasks/{inbox,processing}\n   ```\n   A file in `inbox/` means not yet claimed; in `processing/` means the worker is on it.' "$wt")")
    comment_body+=('2. **Merge anyway.** Nothing re-dispatches the brief for you. If the worktree is later reaped, the brief is salvaged and a `SWARM_BRIEF_ORPHANED` comment appears here — but that is a record, not a fix.')
    comment_body+=("$(printf '3. **Cancel it** if the brief is obsolete — remove the file(s) listed above from `%s/.swarm/tasks/inbox/`.' "$wt")")
    comment_body+=('')
    comment_body+=('<sub>scripts/coordinator-watch.sh pending_brief_marker_sweep_pass — issue #439 (marker gap when a brief predates its PR).</sub>')

    local comment
    comment="$(printf '%s\n' "${comment_body[@]}")"
    # issue #439 self-review (round 6): `cd "$wt" &&`, matching every other
    # gh call in this file (e.g. activity_poll_pass) — gh resolves the
    # target repo from the CALLER's cwd absent -R, so a coordinator-watch.sh
    # invoked against a project dir different from wherever it happens to
    # be running from would otherwise silently query the wrong repo (or
    # fail) for every one of this pass's PR lookups.
    (cd "$wt" && gh pr comment "$pr" --body "$comment") >/dev/null 2>&1
}

# pending_brief_marker_sweep_pass
#
# issue #439: backstop for requeue.sh's SWARM_PENDING_BRIEF marker — see
# WATCH_PENDING_BRIEF_SWEEP_SECS's header comment for the SAMlytics gap
# this closes (a brief queued before its target PR existed never gets a
# marker at all). For every own worktree with a real unclaimed brief
# (worker_pending_brief) and an OPEN PR whose latest SWARM_PENDING_BRIEF
# marker isn't already "queued", posts one now.
#
# issue #439 self-review (round 7): requeue.sh writes the inbox file
# BEFORE posting its own marker (mktemp+mv, then the PR comment) — a
# sweep tick landing in that narrow window sees a real brief and an OPEN
# PR with no "queued" marker yet, and posts its own. Harmless (both
# comments say the same thing, and worker-listener.sh's clear step
# handles either), just not perfectly idempotent — a rare double "queued"
# comment on the PR, not a functional bug.
pending_brief_marker_sweep_pass() {
    command -v gh >/dev/null 2>&1 || return 0

    local wt branch json pr_num pr_state last brief_file issue comments_raw comments_rc
    local -a dirs=()
    while IFS= read -r wt; do
        [ -n "$wt" ] && dirs+=("$wt")
    done < <(own_worktree_dirs_for_scan "$PROJECT_DIR")

    for wt in "${dirs[@]}"; do
        [ -d "$wt" ] || continue
        worker_pending_brief "$wt" || continue
        branch="$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null)" || continue
        [ -n "$branch" ] || continue
        # cd "$wt" && for both gh calls below: gh resolves the target repo
        # from the caller's cwd absent -R (self-review round 6) — every
        # own worktree here belongs to the same repo as PROJECT_DIR, so
        # either cwd works, but $wt is already at hand.
        json="$(cd "$wt" && gh pr view "$branch" --json number,state -q '"\(.number)\t\(.state)"' 2>/dev/null)" || continue
        [ -n "$json" ] || continue
        IFS=$'\t' read -r pr_num pr_state <<< "$json"
        [ "$pr_state" = "OPEN" ] || continue

        # issue #439 self-review (round 9): the comments lookup's success
        # is checked SEPARATELY from whether it found a marker. Folding a
        # failed `gh pr view` into the same "no marker found" bucket as a
        # genuinely marker-less PR would repost a fresh "queued" comment
        # on every tick gh has a transient hiccup, for as long as the
        # hiccup lasts — worse than round 7's harmless one-time race.
        comments_rc=0
        comments_raw="$(cd "$wt" && gh pr view "$pr_num" --json comments \
            -q '[.comments[] | select(.body | test("SWARM_PENDING_BRIEF:"))] | last | .body // empty' 2>/dev/null)" \
            || comments_rc=$?
        [ "$comments_rc" -eq 0 ] || continue
        # Anchored to the marker line itself, same reason as requeue.sh's
        # notify_pr_pending_brief (its body text mentions the OTHER state
        # in prose, which a bare substring match would also catch).
        last="$(printf '%s' "$comments_raw" \
            | grep -oE '^<!-- SWARM_PENDING_BRIEF: (queued|cleared) -->$' \
            | sed -E 's/^<!-- SWARM_PENDING_BRIEF: (queued|cleared) -->$/\1/' || true)"
        [ "$last" = "queued" ] && continue

        issue="$(basename "$wt" | sed -nE 's/^wt-issue-([0-9]+)$/\1/p')"
        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would post SWARM_PENDING_BRIEF: queued on PR #$pr_num (issue #${issue:-?})"
            continue
        fi
        brief_file="$(worker_pending_brief_path "$wt")"
        if post_pending_brief_marker_sweep "$pr_num" "$wt" "$brief_file"; then
            log_event watch.pending_brief_sweep "pr=$pr_num dir=$wt reason=posted"
        fi
    done
}

# pr_status_desc <state> <text>  — clamp to GitHub's 140-char description cap.
pr_status_desc() { printf '%.140s' "$1"; }

declare -gA PR_STATUS_LAST=()      # issue #536: pr -> "<sha>|<state>|<stable description key>"
PR_STATUS_BACKOFF_UNTIL=0          # issue #536: epoch; skip the pass until then after an API error

# pr_status_sweep_pass
#
# issue #536: posts a `swarm/worker` commit status on the head SHA of every
# open PR whose head branch is an own worktree's branch, so a draft PR shows
# whether its worker is busy, idle, dead or held. Reuses worker_pane_state /
# worker_pane_busy (no new pane parser). Precedence: hold banner, then
# non-draft (success), then window liveness (draft with no window, or a window
# whose pane is a bare shell = failure; only a live CLI reads busy or idle).
# Dedupe key is (sha, state, description WITHOUT the "as of HH:MM" time) so a
# worker that stays busy doesn't repost every cycle; a new push changes the
# SHA and reposts. Fails open: an API error logs pr.status.skip
# reason=api_error, backs off for 4x the interval only on an auth or
# rate-limit error (any other error skips just that PR), and never aborts the cycle.
idle_park_marker_live() {
    # True only if run_idle_shell's park marker exists AND was touched within
    # IDLE_PARK_HEARTBEAT_MAX seconds (#925). The idle shell lives in the
    # worker's Docker container (own PID namespace), so a pid read from a file
    # means nothing to `kill -0` on the host; the listener's poll loop instead
    # touches the marker every ~2s, and the file mtime crosses the container
    # boundary through the shared worktree mount. No heartbeat = listener gone.
    local wt="$1" m="$1/.swarm/tasks/.idle-parked" mt
    [ -f "$m" ] || return 1
    mt="$(stat -c %Y "$m" 2>/dev/null || stat -f %m "$m" 2>/dev/null)" || return 1
    [[ "$mt" =~ ^[0-9]+$ ]] || return 1
    [ $(( $(date +%s) - mt )) -le "${IDLE_PARK_HEARTBEAT_MAX:-30}" ]
}

# pr_comment_hold_cached <pr> <updatedAt> (issue #1209)
#
# Echoes "held" or "-". Reads the PR's comments with ONE `gh pr view` only when
# <updatedAt> differs from the one last read (a new comment moves it); the
# snapshot deliberately carries no `comments`. Run in a $(...) subshell by the
# caller, so the cache lives in files, not variables. A failed read fails open
# (not held) and is not cached, so the next sweep retries.
pr_comment_hold_cached() {
    local pr="$1" upd="$2" dir f sig="" st
    dir="${PROJECT_DIR:-.}/.swarm/pr-hold-cache"
    f="$dir/$pr"
    if [ -n "$upd" ] && [ -f "$f" ]; then
        { IFS=$'\t' read -r sig st; } < "$f" 2>/dev/null || true
        if [ "$sig" = "$upd" ]; then printf '%s' "$st"; return 0; fi
    fi
    if st="$(cd "$PROJECT_DIR" && gh pr view "$pr" --json comments --jq "$PR_COMMENT_HOLD_JQ" 2>/dev/null </dev/null)"; then
        [ "$st" = "held" ] || st="-"
        if [ -n "$upd" ] && mkdir -p "$dir" 2>/dev/null; then
            printf '%s\t%s\n' "$upd" "$st" > "$f" 2>/dev/null || true
        fi
        printf '%s' "$st"
    else
        printf '%s' "-"
    fi
}

pr_status_sweep_pass() {
    [ "${SWARM_PR_STATUS:-1}" = "1" ] || return 0
    command -v gh >/dev/null 2>&1 || return 0
    local now
    now=$(date +%s)
    [ "$now" -ge "$PR_STATUS_BACKOFF_UNTIL" ] || return 0
    # issue #1209: only own-worktree PRs get a status, so no live worktree
    # means nothing to post: skip without calling GitHub.
    [ -n "$(live_worktree_issues)" ] || return 0
    pr_open_snapshot || return 0   # shared per-tick snapshot; failure = skip this sweep

    local pr branch sha draft hold upd issue wt wt_branch win state desc key hhmm rc apierr
    hhmm="$(date +%H:%M)"
    while IFS=$'\t' read -r pr branch sha draft hold upd; do
        [ -n "$pr" ] || continue
        # Only own-worker PRs: branch ends in issue-N AND that issue's own
        # worktree currently has this branch checked out.
        issue="$(printf '%s' "$branch" | sed -nE 's%.*issue-([0-9]+)$%\1%p')"
        [ -n "$issue" ] || continue
        wt="$(own_wt_dir_for_issue "$issue")" || continue
        wt_branch="$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null)" || continue
        [ "$wt_branch" = "$branch" ] || continue
        if [ -z "$sha" ]; then
            log_skip pr.status.skip "$pr" "pr=$pr reason=no_sha"
            continue
        fi

        # Comment-based hold (issue #757): read the PR's comments only for an own
        # PR, and only when its updatedAt moved since the last read (#1209).
        if [ "$hold" != "hold" ] && [ "$(pr_comment_hold_cached "$pr" "$upd")" = "held" ]; then
            hold=hold
        fi

        win="iss-$issue"
        if [ "$hold" = "hold" ]; then
            state=pending; desc="held by coordinator"; key="$desc"
        elif [ "$draft" != "true" ]; then
            state=success; desc="ready"; key="$desc"
        else
            local pstate
            pstate="$(worker_pane_state "$win")"
            if [ "$pstate" = "absent" ]; then
                state=failure; desc="no worker attached"; key="$desc"
            elif [ "$pstate" != "cli" ] && idle_park_marker_live "$wt"; then
                # Bare shell, but it is worker-listener's run_idle_shell prompt (it
                # writes this marker while parked and removes it on exit): a deliberate
                # park waiting for a brief, not a crash. A marker whose idle shell is
                # dead (cleanup skipped by a kill) is stale and falls through (#925).
                state=pending; desc="parked: idle shell, waiting for a brief"; key="$desc"
            elif [ "$pstate" != "cli" ]; then
                # Window exists but no CLI in the foreground and no idle-shell marker
                # (crashed or exited, bare shell left behind): a draft PR with no live
                # worker is a failure, not "idle".
                state=failure; desc="worker exited: no CLI in window"; key="$desc"
            elif [ "$pstate" = "cli" ] && worker_pane_busy "$win"; then
                state=pending; desc="working: iss-$issue, busy as of $hhmm"; key="working: iss-$issue"
            else
                state=pending; desc="idle: waiting on review/input"; key="$desc"
            fi
        fi
        desc="$(pr_status_desc "$desc")"

        if [ "${PR_STATUS_LAST[$pr]:-}" = "$sha|$state|$key" ]; then
            log_skip pr.status.skip "$pr" "pr=$pr reason=unchanged"
            continue
        fi
        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would post swarm/worker=$state on PR #$pr: $desc"
            continue
        fi
        rc=0
        apierr="$(cd "$PROJECT_DIR" && gh api "repos/{owner}/{repo}/statuses/$sha" \
            -f state="$state" -f context="swarm/worker" -f description="$desc" 2>&1 >/dev/null)" || rc=$?
        if [ "$rc" -ne 0 ]; then
            # Back off the whole sweep only on auth / rate-limit errors (every PR
            # would fail the same way). Anything else (a head that moved between
            # `gh pr list` and this post, a 422) is per-PR: skip just this one.
            if grep -qiE 'rate limit|abuse|secondary|HTTP 40[13]|bad credentials|requires authentication|gh auth login|token' <<<"$apierr"; then
                log_event pr.status.skip "pr=$pr reason=api_error rc=$rc backoff=1"
                PR_STATUS_BACKOFF_UNTIL=$(( now + 4 * WATCH_PR_STATUS_SWEEP_SECS ))
                return 0
            fi
            log_event pr.status.skip "pr=$pr reason=api_error rc=$rc backoff=0"
            continue
        fi
        PR_STATUS_LAST[$pr]="$sha|$state|$key"
        log_event pr.status.post "pr=$pr sha=${sha:0:7} state=$state desc=\"$desc\""
    done < <(jq -r '.[] | "\(.number)\t\(.headRefName)\t\(.headRefOid // "")\t\(.isDraft)\t\(if ((.body // "") | test("(?m)^> ⛔ \\*\\*COORDINATOR HOLD\\*\\*")) then "hold" else "-" end)\t\(.updatedAt // "")"' <<< "$PR_OPEN_SNAP" 2>/dev/null || true)
}

# stranded_brief_queue_lines <worktree-dir>
#
# issue #448: one "queue<TAB>age_minutes<TAB>path" line per real (non-tmp)
# file directly under <worktree>/.swarm/tasks/{inbox,processing}/, oldest
# file per queue first — same non-tmp filter worker_pending_brief_path uses
# for inbox/, extended to processing/ (a claimed-but-now-orphaned brief, the
# fand-app iss-1112 shape this issue exists to catch, sits there instead).
# Reads via process substitution (`< <(...)`), never a bare `x=$(...)`
# assignment, so a missing queue directory's `find` failure can't trip this
# script's `pipefail` — under pipefail a failing `find` outranks a
# downstream `sort`'s success regardless of position, so an unguarded bare
# assignment built the same way would abort the whole watcher under `set -e`
# (see count_queued_files's header comment in kill-finished-workers.sh for
# the same trap, guarded there with an explicit `[ -d ]` instead).
#
# mtime_epoch's output is captured into a variable (`|| true`, then skip on
# empty) rather than inlined in the arithmetic (coordinator review, PR #480):
# a file listed by `find` can vanish before the `stat` behind mtime_epoch
# runs (e.g. the coordinator archiving a stranded brief by hand mid-tick),
# and an empty result inlined as `$(( now - $(mtime_epoch "$f") ))` is a
# bash arithmetic syntax error that aborts the whole script immediately —
# it isn't a normal failing command, so `|| true` after it can't catch it,
# which silently kills run_watch_timer_loop's background process and every
# other periodic sweep along with it.
#
# Files younger than min_age_secs are excluded (self-review finding on
# #448): provision-worker.sh writes the brief into inbox/ before it runs
# lint-brief.sh/`docker ps` and finally opens the iss-N tmux window, so a
# sweep tick landing in that gap would otherwise report a worker that's
# only seconds away from existing. 120s is comfortably above that gap's
# observed cost and far below the default 60s sweep interval's own next
# retry, so a real strand is still caught within one or two ticks.
stranded_brief_queue_lines() {
    local wt_dir="$1" queue dir f now age_min age_secs m
    local min_age_secs=120
    now=$(date +%s)
    for queue in inbox processing; do
        dir="$wt_dir/.swarm/tasks/$queue"
        [ -d "$dir" ] || continue
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            m=$(mtime_epoch "$f") || true
            [ -n "$m" ] || continue
            age_secs=$(( now - m ))
            [ "$age_secs" -ge "$min_age_secs" ] || continue
            age_min=$(( age_secs / 60 ))
            printf '%s\t%sm\t%s\n' "$queue" "$age_min" "$f"
        done < <(find "$dir" -maxdepth 1 -type f -not -name '.tmp.*' 2>/dev/null | sort)
    done
}

# stranded_brief_body <issue> <worktree-dir> <lines>
#
# issue #448: composes the coord-inbox entry body — plain text, no `gh`
# calls (unlike post_pending_brief_marker_sweep's PR comment above, this
# never touches the network). Points at the same two resolutions
# prompts/coordinator.md's "Stranded worktree briefs" section already
# documents for llm-start.sh's one-shot startup version of this check
# (issue #376): re-provision or archive.
stranded_brief_body() {
    local issue="$1" wt_dir="$2" lines="$3"
    printf 'A queued or claimed brief in issue #%s'\''s worktree (%s) has no live iss-%s tmux window left to drain it. A session restart, or a parked/window-only reap (kill-finished-workers.sh with no --with-worktree, which deliberately keeps the worktree) can each leave this behind with no salvage and no other record (issue #448).\n\nQueued file(s) (queue, age, path):\n%s\n\nCheck `gh pr list --head fix/issue-%s`: if the PR already merged (or the work is otherwise moot), archive the file(s) above out of inbox/processing/ and say why. Otherwise re-provision with `provision-worker.sh --wake %s` — move any processing/ entry back to inbox/ first so it is picked up as a fresh claim rather than silently skipped (--wake resumes that exact brief instead of salvaging it aside for a fresh issue fetch, issue #578).\n' \
        "$issue" "$wt_dir" "$issue" "$lines" "$issue" "$issue"
}

# sibling_fields_line <dir>: the machine-readable last line of a watcher_dead / watcher_back
# note (issue #1143). cminder-events.sh lifts it into the event payload (project, dir) so
# corpusminder need not regex the project out of the text; it survives the note moving to processed/.
sibling_fields_line() {
    printf 'swarm-fields: '
    jq -nc --arg project "$(basename "$1")" --arg dir "$1" '{project:$project, dir:$dir}' 2>/dev/null \
        || printf '{"project":"%s","dir":"%s"}' "$(basename "$1")" "$1"
}

# sibling_watcher_running <dir>: true when watcher-check.sh --status says "running (pid N)".
sibling_watcher_running() {
    case "$("$WATCHER_CHECK" --status "$1" 2>/dev/null)" in running*) return 0 ;; *) return 1 ;; esac
}

# sibling_back_note <dir> <why>: one watcher_back coord-inbox note for a sibling that was
# reported dead and is running again (issue #1143). No doorbell: it is a recovery, and
# corpusminder's desk clears the banner on it.
sibling_back_note() {
    local dir="$1" why="$2" body
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would write coord-inbox watcher_back entry for $dir"
        return 0
    fi
    body="$(printf 'The coordinator-watch.sh watcher for sibling project %s is running again (%s). The earlier watcher_dead report for it no longer applies (issue #1143).\n%s' \
        "$dir" "$why" "$(sibling_fields_line "$dir")")"
    if coord_inbox_write watcher_back "$body"; then
        log_event watch.sibling_watcher_back "dir=$dir why=$why"
    else
        echo "[$(date +%T)] WARN: failed to write coord-inbox watcher_back entry for $dir" >&2
        return 1
    fi
}

# sibling_back_restart_scan <dead-dirs-now...> (issue #1143): SIBLING_DEAD_LOGGED is lost on a
# watcher restart, so once per process look at the watcher_dead notes in this swarm's
# coord-inbox and processed/ from the last 3 days. For each sibling that is running now and has
# no watcher_back note newer than its latest dead note, send watcher_back.
sibling_back_restart_scan() {
    local f dir newest back
    local -A latest=()
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        dir="$(sed -n 's/^swarm-fields: //p' "$f" | tail -n 1 | jq -r '.dir // empty' 2>/dev/null)" || dir=""
        [ -n "$dir" ] || dir="$(sed -n 's/.*sibling project \(\/[^ ]*\) is not running.*/\1/p' "$f" | tail -n 1)"
        [ -n "$dir" ] || continue
        # Sorted by file name (UTC timestamp), not path, so processed/ notes don't all outrank inbox ones; the last per dir wins.
        latest["$dir"]="$f"
    done < <(find "$COORD_INBOX_DIR" "$COORD_INBOX_PROCESSED_DIR" -maxdepth 1 -name '*-watcher_dead-*.md' -type f -mtime -3 2>/dev/null | awk -F/ '{print $NF "\t" $0}' | sort | cut -f2-)
    for dir in "${!latest[@]}"; do
        newest="${latest[$dir]}"
        [ -n "${SIBLING_DEAD_LOGGED[$dir]:-}" ] && continue
        sibling_watcher_running "$dir" || continue
        back="$(find "$COORD_INBOX_DIR" "$COORD_INBOX_PROCESSED_DIR" -maxdepth 1 -name '*-watcher_back-*.md' -type f -newer "$newest" 2>/dev/null \
            | while IFS= read -r f; do
                [ "$(sed -n 's/^swarm-fields: //p' "$f" | tail -n 1 | jq -r '.dir // empty' 2>/dev/null)" = "$dir" ] && echo "$f"
            done)"
        [ -z "$back" ] || continue
        sibling_back_note "$dir" "seen after a watcher restart" || true
    done
}

# watcher_sibling_sweep_pass
#
# issue #756: tell this swarm's coordinator about a SIBLING project whose
# watcher is dead while it still has recent workers (civicstrata, 2026-11:
# no watcher for days, an unread decision-needed file, a green PR stuck in
# draft). The dead swarm cannot run its own check, so a live one reports.
# issue #1143: when a reported sibling's watcher is running again, send a matching
# watcher_back note so corpusminder's desk drops the banner.
watcher_sibling_sweep_pass() {
    [ -x "$WATCHER_CHECK" ] || return 0
    local dir secs last body
    local -A now_dead=()
    if [ "${SIBLING_BACK_SCANNED:-0}" != "1" ]; then
        SIBLING_BACK_SCANNED=1
        sibling_back_restart_scan || true
    fi
    while IFS=$'\t' read -r dir secs last; do
        [ -n "$dir" ] || continue
        now_dead["$dir"]=1
        [ -n "${SIBLING_DEAD_LOGGED[$dir]:-}" ] && continue
        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would write coord-inbox watcher_dead entry for $dir"
            continue
        fi
        body="$(printf 'The coordinator-watch.sh watcher for sibling project %s is not running, and that project started a worker at %s. While it is down nothing there delivers outcomes, outbox messages or ready sweeps, and its coordinator may not know (issue #756; a dead watcher is otherwise silent).\n\nIf it was stopped on purpose, silence this with `%s --pause %s`. Otherwise restart it: `cd %s && NON_INTERACTIVE=1 %s/llm-start.sh`. Tell the operator rather than restarting another swarm yourself.\n%s' \
            "$dir" "$last" "$WATCHER_CHECK" "$dir" "$dir" "$LLM_SWARM_DIR" "$(sibling_fields_line "$dir")")"
        if coord_inbox_write watcher_dead "$body"; then
            log_event watch.sibling_watcher_dead "dir=$dir last_worker_start=$last"
            log_event coord.inbox.write "trigger=watcher_dead dir=$dir"
            # coord_inbox_write drops a self-marker, so nothing rings for this note. Queue a ring for
            # watcher_dead_ring_pass (capacity-loop process; ringing here could block the timer loop).
            mkdir -p "$WATCHER_DEAD_RING_DIR" 2>/dev/null && : > "$WATCHER_DEAD_RING_DIR/$(basename "$dir")" 2>/dev/null || true
            SIBLING_DEAD_LOGGED[$dir]=1
        else
            echo "[$(date +%T)] WARN: failed to write coord-inbox watcher_dead entry for $dir" >&2
        fi
    done < <("$WATCHER_CHECK" --siblings "$PROJECT_DIR" 2>/dev/null || true)
    for dir in "${!SIBLING_DEAD_LOGGED[@]}"; do
        [ -n "${now_dead[$dir]:-}" ] && continue
        # Only a watcher that is actually running again counts as back; a silenced
        # (paused/stopped on purpose) or quiet sibling just drops out of the dedup.
        if sibling_watcher_running "$dir"; then
            sibling_back_note "$dir" "reported dead earlier by this watcher" || continue
        fi
        unset "SIBLING_DEAD_LOGGED[$dir]"
    done
}

# cminder_events_pass (issue #862): fire-and-forget. The sweep runs detached so a
# slow or down corpusminder never delays this timer loop; it takes its own lock,
# spools failed posts under .swarm/cminder-events-spool/ and retries them next time.
# issue #1087: right after the sweep, the same detached job polls the wake gate's
# decisions (a no-op unless CMINDER_WAKE_GATE=1).
cminder_events_pass() {
    if [ -x "$CMINDER_EVENTS_SCRIPT" ]; then
        {
            "$CMINDER_EVENTS_SCRIPT" sweep --project "$PROJECT_DIR"
            [ -x "$CMINDER_WAKE_GATE_SCRIPT" ] && "$CMINDER_WAKE_GATE_SCRIPT" poll --project "$PROJECT_DIR"
        } >/dev/null 2>&1 &
        disown 2>/dev/null || true
    fi
    # issue #1078: the same tick pulls forum answers into the inbox (replaces cminder-bridge.sh).
    if [ -x "$CMINDER_ANSWERS_SCRIPT" ]; then
        "$CMINDER_ANSWERS_SCRIPT" poll --project "$PROJECT_DIR" >/dev/null 2>&1 &
        disown 2>/dev/null || true
    fi
}

# coord_wake_gate_verdict (issue #1087)
#
# Prints corpusminder's wake-gate verdict for the coord-inbox items not yet rung
# for: ring, wait (an item has no decision yet and is younger than
# CMINDER_WAKE_GATE_TIMEOUT_SECS) or record (every item decided RECORD or
# ASK_OPERATOR: no doorbell). "ring" whenever the gate is off (CMINDER_WAKE_GATE
# unset or 0, the default; no process is started then), COORD_WAKE_GATE_OFF=1 is
# set by the caller, or the script fails: the gate only ever fails open.
coord_wake_gate_verdict() {
    if [ "${CMINDER_WAKE_GATE:-0}" != "1" ] || [ "${COORD_WAKE_GATE_OFF:-0}" = "1" ] || [ ! -x "$CMINDER_WAKE_GATE_SCRIPT" ]; then
        printf 'ring\n'; return 0
    fi
    # Only the live claude/agy REPL path in llm-start.sh calls "ring" and "commit"; a
    # codex, gemini or headless coordinator never would, so its
    # items would stay pending forever. The gate stays off (always ring) for those.
    # COORD_MODE=split has its own path (coord_split_gate, issue #1112).
    case "${COORDINATOR_CMD:-claude}" in claude|agy) ;; *) printf 'ring\n'; return 0 ;; esac
    [ "${COORDINATOR_HEADLESS:-0}" != "1" ] || { printf 'ring\n'; return 0; }
    [ "$(coord_mode "$PROJECT_DIR" 2>/dev/null)" != "split" ] || { printf 'ring\n'; return 0; }
    local v
    v="$(EVENTS_LOG="$EVENTS_LOG" COORD_INBOX_DIR="$COORD_INBOX_DIR" "$CMINDER_WAKE_GATE_SCRIPT" check --project "$PROJECT_DIR" 2>/dev/null)" || v=ring
    case "$v" in wait|record) printf '%s\n' "$v" ;; *) printf 'ring\n' ;; esac
}

# runner_health_sweep_pass
#
# issue #899: a self-hosted runner that stays offline while jobs queue is
# otherwise silent (fand-etl, 2026-11-06: one runner down ~25h after a
# reboot, jobs queued up to ~27h). Runs ci-runner-health.sh and turns each
# error finding into ONE urgent coord-inbox note; warn findings are only
# logged. See WATCH_RUNNER_HEALTH_SECS's header comment.
runner_health_sweep_pass() {
    [ -x "$CI_RUNNER_HEALTH" ] || return 0
    local repos="${CI_HEALTH_REPOS:-}" url out ec line key sev chk repo runner msg
    if [ -z "$repos" ]; then
        url="$(git -C "$PROJECT_DIR" remote get-url origin 2>/dev/null || true)"
        repos="$(printf '%s' "$url" | sed -E 's#^(https?://[^/]+/|git@[^:]+:|ssh://[^/]+/)##; s#\.git$##')"
    fi
    [[ "$repos" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+( [A-Za-z0-9._-]+/[A-Za-z0-9._-]+)*$ ]] || return 0
    local -A now_seen=()
    # shellcheck disable=SC2086
    out="$("$CI_RUNNER_HEALTH" $repos 2>&1)" && ec=0 || ec=$?
    if [ "$ec" = "2" ]; then
        if [ -z "${RUNNER_HEALTH_LOGGED[error]:-}" ]; then
            log_event watch.runner_health_error "repos=\"$repos\" msg=\"$(sed -n 1p <<< "$out")\""
            RUNNER_HEALTH_LOGGED[error]=1
        fi
        return 0   # no verdict: keep the other dedup entries as they were
    fi
    unset 'RUNNER_HEALTH_LOGGED[error]'
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        chk="$(jq -r '.check // empty' <<< "$line" 2>/dev/null)" || continue
        [ -n "$chk" ] || continue
        sev="$(jq -r '.severity' <<< "$line")"; repo="$(jq -r '.repo' <<< "$line")"
        runner="$(jq -r '.runner' <<< "$line")"; msg="$(jq -r '.message' <<< "$line")"
        key="$chk:$repo:$runner"
        now_seen["$key"]=1
        [ -n "${RUNNER_HEALTH_LOGGED[$key]:-}" ] && continue
        if [ "$sev" = "error" ]; then
            if [ "$DRY_RUN" = "1" ]; then
                echo "[DRY] would write coord-inbox runner_offline entry for $repo $runner"
                continue
            fi
            if coord_inbox_write runner_offline "$(printf 'CI runner %s for %s is offline while a job is queued (issue #899; an offline runner is otherwise silent).\n\n%s\n\nThe restart needs sudo, so tell the operator with the exact command; do not run it yourself. One note per outage: it repeats only after the runner has been healthy again.\n' "$runner" "$repo" "$msg")"; then
                log_event watch.runner_offline "repo=$repo runner=$runner msg=\"$msg\""
                log_event coord.inbox.write "trigger=runner_offline repo=$repo runner=$runner"
                mkdir -p "$RUNNER_OFFLINE_RING_DIR" 2>/dev/null && : > "$RUNNER_OFFLINE_RING_DIR/${repo//\//-}.$runner" 2>/dev/null || true
                RUNNER_HEALTH_LOGGED[$key]=1
            else
                echo "[$(date +%T)] WARN: failed to write coord-inbox runner_offline entry for $repo $runner" >&2
            fi
        else
            log_event watch.runner_health "check=$chk repo=$repo runner=$runner msg=\"$msg\""
            RUNNER_HEALTH_LOGGED[$key]=1
        fi
    done <<< "$out"
    for key in "${!RUNNER_HEALTH_LOGGED[@]}"; do
        [ "$key" = "error" ] || [ -n "${now_seen[$key]:-}" ] || unset "RUNNER_HEALTH_LOGGED[$key]"
    done
}

# stranded_brief_sweep_pass
#
# issue #448: generalizes llm-start.sh's warn_stranded_worktree_briefs
# (issue #376) — a ONE-SHOT session-start check — into a periodic,
# mid-session sweep. See WATCH_STRANDED_BRIEF_SWEEP_SECS's header comment
# for the fand-app wt-issue-1112 incident this closes: a parked/window-only
# reap deliberately kept the worktree (so no salvage fired) while a claimed
# brief sat in processing/ with no window left to drain it, invisible from
# the moment of the reap until the swarm's next restart.
#
# For every own worktree (own_worktree_dirs_for_scan, the #357-safe
# enumeration every other sweep in this file uses): a live iss-N window
# clears any prior dedup entry (re-provisioned) and moves on; an empty
# queue does the same (archived) and moves on; a non-empty queue with no
# live window writes ONE coord-inbox entry per issue (STRANDED_BRIEF_LOGGED
# dedup, mirroring ORPHAN_PR_LOGGED's pattern in pr_poll_pass) and leaves it
# logged until one of those two resolutions clears it. DRY_RUN never marks
# the dedup map — mirrors pending_brief_marker_sweep_pass's DRY_RUN
# handling above, so a dry run keeps reporting a still-stranded worktree
# every tick instead of going silent after the first one.
stranded_brief_sweep_pass() {
    local wt issue lines
    local -a dirs=()
    while IFS= read -r wt; do
        [ -n "$wt" ] && dirs+=("$wt")
    done < <(own_worktree_dirs_for_scan "$PROJECT_DIR")

    local -A current_issues=()
    for wt in "${dirs[@]}"; do
        [ -d "$wt" ] || continue
        issue="$(basename "$wt" | sed -nE 's/^wt-issue-([0-9]+)$/\1/p')"
        [ -n "$issue" ] || continue
        current_issues["$issue"]=1

        if has_live_window_draining_brief "$issue"; then
            unset "STRANDED_BRIEF_LOGGED[$issue]" 2>/dev/null || true
            continue
        fi

        # issue #622: a sidelined worktree's queued brief is
        # sideline_wake_pass's to act on, not a strand to report.
        if [ -e "$wt/.swarm/sidelined" ] && [ "$WATCH_SIDELINE_SWEEP_SECS" -gt 0 ]; then
            unset "STRANDED_BRIEF_LOGGED[$issue]" 2>/dev/null || true
            continue
        fi

        lines="$(stranded_brief_queue_lines "$wt")"
        if [ -z "$lines" ]; then
            unset "STRANDED_BRIEF_LOGGED[$issue]" 2>/dev/null || true
            continue
        fi

        [ -n "${STRANDED_BRIEF_LOGGED[$issue]:-}" ] && continue

        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would write coord-inbox stranded-brief entry for issue #$issue"
            continue
        fi

        if coord_inbox_write stranded_brief "$(stranded_brief_body "$issue" "$wt" "$lines")" "$(coord_meta issue="$issue")"; then
            log_event watch.stranded_brief_sweep "issue=$issue dir=$wt reason=detected"
            log_event coord.inbox.write "trigger=stranded_brief issue=$issue"
            STRANDED_BRIEF_LOGGED[$issue]=1
        else
            echo "[$(date +%T)] WARN: failed to write coord-inbox stranded-brief entry for issue #$issue" >&2
        fi
    done

    # A worktree no longer in this tick's own-worktree inventory at all
    # (fully reaped with --with-worktree, or never provisioned here) can
    # never resolve via the live-window/empty-queue checks above — drop its
    # dedup entry so a future worktree reusing the same issue number starts
    # fresh, same reasoning as pr_poll_pass's ORPHAN_PR_LOGGED cleanup.
    for issue in "${!STRANDED_BRIEF_LOGGED[@]}"; do
        [ -n "${current_issues[$issue]:-}" ] || unset "STRANDED_BRIEF_LOGGED[$issue]"
    done
}

# ── Sidelining idle workers (issue #622) ────────────────────────────────────
# See WATCH_SIDELINE_SECS / WATCH_SIDELINE_SWEEP_SECS in the header. A
# sidelined worker gives back its slot (window + container) and keeps its
# worktree, branch and PR; the next brief queued into its inbox wakes it.

# worker_inbox_brief <worktree-dir>: oldest real (non-tmp) inbox brief.
worker_inbox_brief() {
    find "$1/.swarm/tasks/inbox" -maxdepth 1 -type f -name '*.md' -not -name '.tmp.*' 2>/dev/null | sort | sed -n 1p
}

# sideline_reason <worktree-dir>: finished | stalled | waiting
# (sideline_idle_pass adds trust_dialog, issue #950, from the pane itself)
sideline_reason() {
    local wt_dir="$1" f
    compgen -G "$wt_dir/.swarm/tasks/processing/*.md" >/dev/null || { echo finished; return; }
    for f in "$wt_dir/.swarm/tasks/outbox"/*.md; do
        [ -f "$f" ] || continue
        if head -20 "$f" 2>/dev/null | grep -E '^kind:[[:space:]]*decision-needed[[:space:]]*$' >/dev/null; then
            echo waiting; return
        fi
    done
    echo stalled
}

sidelined_worker_body() {
    local issue="$1" reason="$2" wt_dir="$3" idle_min="$4" what
    case "$reason" in
        waiting) what="it was waiting on a decision (unprocessed decision-needed message in its outbox/)" ;;
        trust_dialog) what="its Claude session was parked on the \"trust this folder\" dialog (\"Quick safety check: Is this a project you created or one you trust?\"), which nothing answers, so the brief never started (issue #950). sandbox.sh pre-accepts trust for the worktree path and its symlink-resolved path on every launch, so a repeat means the per-container config lacks it: check ~/.claude-sandbox-configs/swarm-*-iss-$issue.claude.json for a projects entry with hasTrustDialogAccepted" ;;
        *)       what="it stopped mid-task with no output (its claimed brief is now in .swarm/tasks/sidelined/)" ;;
    esac
    printf 'Worker for issue #%s was sidelined after %s idle minutes: %s. Its window and container are stopped to free the slot; worktree, branch and PR are kept (%s).\n\nNothing brings it back except a new brief. To resume, answer or redirect it with `requeue.sh %s <brief-file>` from the project dir; the watcher wakes it when a slot is free (provision-worker.sh --wake). If the work is moot, archive the files under %s/.swarm/tasks/sidelined/ and say why.\n' \
        "$issue" "$idle_min" "$what" "$wt_dir" "$issue" "$wt_dir"
}

# sideline_idle_pass
#
# For every own worktree with a live iss-N window: sideline it once the
# window has printed nothing for WATCH_SIDELINE_SECS, the pane is not
# mid-turn, and nothing is queued. tmux's window_activity is the same idle
# clock kill-finished-workers.sh's window_idle_min uses — an idle claude
# REPL and the listener's poll loop both print nothing.
sideline_idle_pass() {
    [ "${WATCH_SIDELINE_SECS:-0}" -gt 0 ] 2>/dev/null || return 0
    local wt_dir issue win activity now idle reason rc
    now=$(date +%s)
    while IFS= read -r wt_dir; do
        [ -n "$wt_dir" ] || continue
        case "$(basename "$wt_dir")" in
            wt-issue-*) issue="$(basename "$wt_dir")"; issue="${issue#wt-issue-}" ;;
            *) continue ;;
        esac
        [[ "$issue" =~ ^[0-9]+$ ]] || continue
        win="iss-$issue"
        has_live_window_draining_brief "$issue" || continue
        [ -z "$(worker_inbox_brief "$wt_dir")" ] || continue
        activity="$(tmux display-message -p -t "$SESSION_NAME:$win" '#{window_activity}' 2>/dev/null)" || continue
        [[ "$activity" =~ ^[0-9]+$ ]] || continue
        idle=$(( now - activity ))
        [ "$idle" -ge "$WATCH_SIDELINE_SECS" ] || continue
        worker_pane_busy "$win" && continue

        # issue #950: a pane parked on the trust dialog is not a stalled
        # worker; name it so the coordinator doesn't just requeue into it.
        if worker_pane_trust_dialog "$win"; then
            reason=trust_dialog
        else
            reason="$(sideline_reason "$wt_dir")"
        fi
        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would sideline issue #$issue (reason=$reason idle=${idle}s)"
            continue
        fi
        rc=0
        "$SIDELINE_WORKER" "$issue" "$PROJECT_DIR" --reason "$reason" >/dev/null 2>&1 || rc=$?
        if [ "$rc" -ne 0 ]; then
            log_event watch.sideline.error "issue=$issue reason=$reason rc=$rc"
            continue
        fi
        log_event watch.sideline "issue=$issue reason=$reason idle_secs=$idle"
        echo "[$(date +%T)] sidelined issue #$issue ($reason, idle $((idle / 60))m) — slot freed"
        if [ "$reason" != "finished" ]; then
            coord_inbox_write sidelined_worker "$(sidelined_worker_body "$issue" "$reason" "$wt_dir" "$((idle / 60))")" \
                "$(coord_meta issue="$issue")" \
                && log_event coord.inbox.write "trigger=sidelined_worker issue=$issue"
        fi
    done < <(own_worktree_dirs_for_scan "$PROJECT_DIR")
}

# sideline_wake_pass
#
# A sidelined worktree (marker present) with a brief in inbox/ and no live
# window gets `provision-worker.sh --wake`. Exit 3 (a cap or host-admission
# refusal) backs off (#664, below) — provision-worker.sh logs cap.refused itself.
# Any other failure writes one coord-inbox note per issue (deduped until
# the wake succeeds or the marker goes away).
#
# issue #664: a capped wake used to retry every tick (fand-app logged ~1,760
# cap.refused lines for one issue in two days). After an exit-3 refusal the
# issue is skipped until the set of iss-* windows changes (a slot may have
# freed) or WATCH_WAKE_BACKOFF_SECS (default 300) passes — the timeout covers
# refusals no local window change signals (host cap, dispatch pause). Short
# waits (spawn_stagger, host_load; issue #758) are not backed off at all. SIDELINE_WAKE_REFUSED[issue]="<epoch> <window signature>".
declare -A SIDELINE_WAKE_FAIL_LOGGED=()
declare -A SIDELINE_WAKE_REFUSED=()
# issue #1304: provision-worker.sh --wake exit 6 = slow start (pane alive,
# container not up yet; busy host). Not a failure: SIDELINE_WAKE_SLOW[issue]=
# "<epoch>\t<worktree>\t<brief path>" (tab-separated, paths may hold spaces)
# defers the verdict to sideline_wake_slow_check; the wake's output is kept in
# SIDELINE_WAKE_SLOW_OUT[issue] for the note.
declare -A SIDELINE_WAKE_SLOW=()
declare -A SIDELINE_WAKE_SLOW_OUT=()
sideline_wake_write_failed() {
    local issue="$1" wt_dir="$2" why="$3" out="$4" where="${5:-inbox}" tail_block="" body
    SIDELINE_WAKE_FAIL_LOGGED[$issue]=1
    [ -z "$out" ] || tail_block="$(printf ' Last output:\n\n```\n%s\n```\n' "$(printf '%s\n' "$out" | tail -15)")"
    if [ "$where" = processing ]; then
        # #1304: the brief was claimed, then the pane died; --wake only reads inbox/.
        body="$(printf 'Sidelined issue #%s: its worker claimed the brief, then the pane died (%s). The brief is in %s/.swarm/tasks/processing/, not inbox/, so `provision-worker.sh --wake` will not pick it up; requeue it by hand.%s\n' \
            "$issue" "$why" "$wt_dir" "$tail_block")"
    else
        body="$(printf 'Waking sidelined issue #%s failed (%s). Its queued brief is still in %s/.swarm/tasks/inbox/.%s\nRetry by hand: `provision-worker.sh --wake %s`.\n' \
            "$issue" "$why" "$wt_dir" "$tail_block" "$issue")"
    fi
    coord_inbox_write sidelined_wake_failed "$body" \
        && log_event coord.inbox.write "trigger=sidelined_wake_failed issue=$issue"
}
# sideline_wake_slow_check: settle each deferred slow start. The brief that
# triggered the wake having left inbox/ = claimed (another queued brief does
# not matter). Claimed + live window = the worker is up: drop the sidelined
# marker that provision-worker.sh's early exit 6 never removed and clear the
# failure dedup (a note may predate the claim). Claimed + dead window: the
# brief in processing/ is stranded, one note; in done/ the worker finished.
# Pane dead, or the brief unclaimed after WATCH_WAKE_SLOW_GRACE_SECS (default
# 600) = one note per failure streak (SIDELINE_WAKE_FAIL_LOGGED guards it);
# the marker stays so the wake retries. After grace expiry the entry stays
# tracked so a late claim still clears the marker.
sideline_wake_slow_check() {
    local issue entry started rest wt_dir brief out
    for issue in "${!SIDELINE_WAKE_SLOW[@]}"; do
        entry="${SIDELINE_WAKE_SLOW[$issue]}"
        started="${entry%%$'\t'*}"; rest="${entry#*$'\t'}"
        wt_dir="${rest%%$'\t'*}"; brief="${rest#*$'\t'}"
        out="${SIDELINE_WAKE_SLOW_OUT[$issue]:-}"
        if [ ! -e "$brief" ]; then
            unset "SIDELINE_WAKE_SLOW[$issue]" "SIDELINE_WAKE_SLOW_OUT[$issue]"
            if has_live_window_draining_brief "$issue"; then
                rm -f "$wt_dir/.swarm/sidelined"
                unset "SIDELINE_WAKE_FAIL_LOGGED[$issue]"
                log_event watch.wake.slow_ok "issue=$issue secs=$(( $(date +%s) - started ))"
            elif [ -e "$wt_dir/.swarm/tasks/processing/$(basename "$brief")" ]; then
                log_event watch.wake.error "issue=$issue rc=6 reason=pane_dead_after_claim"
                [ -n "${SIDELINE_WAKE_FAIL_LOGGED[$issue]:-}" ] \
                    || sideline_wake_write_failed "$issue" "$wt_dir" "provision-worker.sh --wake exit 6, then the worker claimed the brief and the pane died" "$out" processing
            else
                log_event watch.wake.slow_ok "issue=$issue secs=$(( $(date +%s) - started )) finished=1"
            fi
        elif ! has_live_window_draining_brief "$issue"; then
            unset "SIDELINE_WAKE_SLOW[$issue]" "SIDELINE_WAKE_SLOW_OUT[$issue]"
            log_event watch.wake.error "issue=$issue rc=6 reason=pane_dead"
            [ -n "${SIDELINE_WAKE_FAIL_LOGGED[$issue]:-}" ] \
                || sideline_wake_write_failed "$issue" "$wt_dir" "provision-worker.sh --wake exit 6, then the worker pane died before claiming the brief" "$out"
        elif [ -z "${SIDELINE_WAKE_FAIL_LOGGED[$issue]:-}" ] \
             && [ $(( $(date +%s) - started )) -ge "${WATCH_WAKE_SLOW_GRACE_SECS:-600}" ]; then
            log_event watch.wake.error "issue=$issue rc=6 reason=grace_expired"
            sideline_wake_write_failed "$issue" "$wt_dir" "provision-worker.sh --wake exit 6, brief still unclaimed after ${WATCH_WAKE_SLOW_GRACE_SECS:-600}s" "$out"
        fi
    done
}
sideline_wake_windows_sig() {
    tmux list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null \
        | grep '^iss-' | sort | tr '\n' ',' || true
}
sideline_wake_pass() {
    local wt_dir issue out rc refused_at sig
    local -A seen=()
    sig="$(sideline_wake_windows_sig)"
    sideline_wake_slow_check
    while IFS= read -r wt_dir; do
        [ -n "$wt_dir" ] || continue
        [ -e "$wt_dir/.swarm/sidelined" ] || continue
        case "$(basename "$wt_dir")" in
            wt-issue-*) issue="$(basename "$wt_dir")"; issue="${issue#wt-issue-}" ;;
            *) continue ;;
        esac
        [[ "$issue" =~ ^[0-9]+$ ]] || continue
        seen[$issue]=1
        [ -n "$(worker_inbox_brief "$wt_dir")" ] || continue
        has_live_window_draining_brief "$issue" && continue
        if [ -n "${SIDELINE_WAKE_REFUSED[$issue]:-}" ]; then
            refused_at="${SIDELINE_WAKE_REFUSED[$issue]%% *}"
            if [ "${SIDELINE_WAKE_REFUSED[$issue]#* }" = "$sig" ] \
               && [ $(( $(date +%s) - refused_at )) -lt "${WATCH_WAKE_BACKOFF_SECS:-300}" ]; then
                continue
            fi
        fi

        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would wake sidelined issue #$issue"
            continue
        fi
        rc=0
        out="$("$PROVISION_WORKER" --wake "$issue" "$PROJECT_DIR" 2>&1)" || rc=$?
        case "$rc" in
            0)
                unset "SIDELINE_WAKE_FAIL_LOGGED[$issue]" 2>/dev/null || true
                unset "SIDELINE_WAKE_REFUSED[$issue]" 2>/dev/null || true
                log_event watch.wake "issue=$issue result=ok"
                echo "[$(date +%T)] woke sidelined issue #$issue"
                ;;
            3)
                # #758: spawn_stagger (default 60s gap) and host_load retry
                # on the next tick (sustained load can log every tick; see PR #763); slot/pause/memory refusals back off.
                case "$out" in
                    *"cap.refused reason=spawn_stagger"*|*"cap.refused reason=host_load"*)
                        unset "SIDELINE_WAKE_REFUSED[$issue]" 2>/dev/null || true ;;
                    *) SIDELINE_WAKE_REFUSED[$issue]="$(date +%s) $sig" ;;
                esac ;;
            6)
                # #1304: slow start, not a failure; settled by sideline_wake_slow_check.
                # Track even after a note (no second note: the dedup guards it) so a later claim clears the marker.
                SIDELINE_WAKE_SLOW[$issue]="$(date +%s)"$'\t'"$wt_dir"$'\t'"$(worker_inbox_brief "$wt_dir")"
                SIDELINE_WAKE_SLOW_OUT[$issue]="$out"
                log_event watch.wake.slow "issue=$issue rc=6" ;;
            *)
                [ -n "${SIDELINE_WAKE_FAIL_LOGGED[$issue]:-}" ] && continue
                log_event watch.wake.error "issue=$issue rc=$rc"
                sideline_wake_write_failed "$issue" "$wt_dir" "provision-worker.sh --wake exit $rc" "$out"
                ;;
        esac
    done < <(own_worktree_dirs_for_scan "$PROJECT_DIR")
    for issue in "${!SIDELINE_WAKE_FAIL_LOGGED[@]}"; do
        [ -n "${seen[$issue]:-}" ] || unset "SIDELINE_WAKE_FAIL_LOGGED[$issue]"
    done
    for issue in "${!SIDELINE_WAKE_REFUSED[@]}"; do
        [ -n "${seen[$issue]:-}" ] || unset "SIDELINE_WAKE_REFUSED[$issue]"
    done
}

# bg_violation_sweep_pass
#
# issue #298: fallback layer for the foreground-only rule — see
# WATCH_BG_VIOLATION_SWEEP_SECS's header comment for the full rationale.
# Enumerates every iss-* window (same style as worker_compact_pass below)
# PLUS the coordinator's own window (issue #385 — the incident #298 exists
# to catch, a ~20h leaked poll loop, happened in a coordinator pane, and the
# original sweep only ever looked at workers), greps its cleaned
# (ANSI-stripped, same technique as worker_pane_busy) pane text for
# WATCH_BG_VIOLATION_PATTERN, and on a NEW match (per the BG_VIOLATION_LOGGED
# dedup map) delivers it. Delivery differs by role: a worker window gets a
# `kind: fyi` message dropped into its own outbox — mktemp-without-.md-suffix
# then mv, the exact atomic convention prompts/worker.md documents for
# worker-authored messages — so the existing WATCH_OUTBOX watcher backend
# (run_inotify/run_poll, already watching every wt-issue-*/.swarm/tasks/
# outbox/*.md) picks it up and wakes the coordinator via the normal
# on_message path; the coordinator window has no outbox of its own to drop a
# message into (nor should the watcher send-keys into it — prompts/
# coordinator.md's "Never tmux send-keys into another agent's pane" applies
# to the watcher's own restraint here too), so it gets only the log_event
# call below (category watch.bg_violation, window=coordinator) and relies on
# prompts/coordinator.md's per-wake self-check to surface it in the next wake
# digest. Local capture-pane only (no gh/network calls), so this lives in
# run_watch_timer_loop like orphan_sweep_pass, not its own dedicated
# background process.
#
# issue #550: every coordinator/worker-pane probe and injection in this
# file now targets pane index 0 explicitly (`$win.0` / `coordinator.0`)
# instead of a bare window — a bare window target captures/sends to
# whichever pane is currently ACTIVE, which a split pane (demo-driver.sh's
# Beat 6 `tail -F .swarm/events.log`, a Ctrl-Z scratch pane, or — the
# motivating case — a check-on-done pane now living inside `iss-N`) can
# steal. Pane 0 is the Claude pane for the life of the window; only
# split-window-added panes (always index >= 1, never -b'd before it) share
# the window with it.
bg_violation_sweep_pass() {
    tmux has-session -t "$SESSION_NAME" 2>/dev/null || return 0

    local windows
    windows="$(tmux list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null | grep '^iss-' || true)"
    if tmux list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null | grep -x 'coordinator' >/dev/null; then
        windows="$(printf '%s\n%s\n' "$windows" 'coordinator' | sed '/^$/d')"
    fi
    [ -n "$windows" ] || return 0

    local win
    while IFS= read -r win; do
        [ -n "$win" ] || continue
        local issue wt_dir is_coordinator content clean matched_lines ml cand_lineno cand lineno matched
        if [ "$win" = "coordinator" ]; then
            is_coordinator=1
            issue="coordinator"
            wt_dir=""
        else
            is_coordinator=0
            issue="${win#iss-}"
            [[ "$issue" =~ ^[0-9]+$ ]] || continue
            wt_dir="$(own_wt_dir_for_issue "$issue")" || continue
        fi

        content="$(tmux capture-pane -t "$SESSION_NAME:$win.0" -p -S -200 2>/dev/null)" || continue
        clean="$(printf '%s\n' "$content" | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b\][^\x07]*\x07//g; s/\x1b[()][AB012]//g; s/\r/\n/g')"
        # `-n` (line-numbered) + `-o` (match-only) gives "N:matched-text"
        # per hit, one per line — every candidate is needed (not just the
        # latest) because the self-match guard below can disqualify the
        # most recent one and a real earlier marker would otherwise be
        # hidden behind it (a self-review finding on the tail-1 version of
        # this line). `|| true`: under this file's `set -euo pipefail`,
        # the common no-match case makes grep exit 1 — pipefail then makes
        # the whole pipeline (and thus this bare assignment) exit
        # non-zero, which would abort the script under `set -e` on every
        # ordinary tick. Only this function's sole call site
        # (`bg_violation_sweep_pass || true`) currently masks that; fix it
        # here too so a future direct call doesn't silently kill the
        # watcher on its most common path.
        matched_lines="$(printf '%s\n' "$clean" | LC_ALL=C grep -noE "$WATCH_BG_VIOLATION_PATTERN" 2>/dev/null)" || true

        if [ -z "$matched_lines" ]; then
            unset "BG_VIOLATION_LOGGED[$win]" 2>/dev/null || true
            continue
        fi
        # Self-match guard (#298): the marker text this sweep looks for is
        # quoted verbatim in this project's own docs/comments/PR text
        # (docs/advanced-usage.md, prompts/worker.md, this file's header,
        # the issue itself) — a worker that cats/greps those files, or
        # views this feature's PR, renders the literal marker in its pane
        # with no real backgrounded shell behind it. Rather than tighten
        # WATCH_BG_VIOLATION_PATTERN (risking a missed real marker), treat
        # a self-reference token found NEAR a candidate's line (prose
        # quotes the marker and the token in the same sentence/paragraph)
        # as documentation, not a violation for THAT candidate — scoped to
        # a small window instead of the whole 200-line capture, since an
        # earlier self-review found scanning the whole capture lets an
        # unrelated, distant appearance of these tokens (e.g. worker.md's
        # own description of this feature sitting in scrollback) mask a
        # real, current violation elsewhere in the pane. Walks candidates
        # most-recent-first (`tac`) and takes the first one NOT guarded,
        # so a guarded/quoted latest hit no longer hides a real earlier one.
        matched=""
        lineno=""
        while IFS= read -r ml; do
            [ -n "$ml" ] || continue
            cand_lineno="${ml%%:*}"
            cand="${ml#*:}"
            if printf '%s\n' "$clean" | sed -n "$((cand_lineno > 3 ? cand_lineno - 3 : 1)),$((cand_lineno + 3))p" \
                | LC_ALL=C grep -qE 'WATCH_BG_VIOLATION|SANDBOX_ALLOW_BACKGROUND_TASKS|CLAUDE_CODE_DISABLE_BACKGROUND_TASKS'; then
                continue
            fi
            matched="$cand"
            lineno="$cand_lineno"
            break
        done < <(printf '%s\n' "$matched_lines" | tac)

        if [ -z "$matched" ]; then
            unset "BG_VIOLATION_LOGGED[$win]" 2>/dev/null || true
            continue
        fi
        [ -n "${BG_VIOLATION_LOGGED[$win]:-}" ] && continue
        BG_VIOLATION_LOGGED[$win]=1

        # DRY_RUN=1 (log-only, like every other side-effecting pass in this
        # file — autoclose, orphan_sweep_pass above): don't actually drop a
        # real outbox message into a worker's worktree, just log that this
        # pass would have.
        #
        # The "(WATCH_BG_VIOLATION_PATTERN)" tag right next to marker=$matched
        # (issue #385): demo-driver.sh's Beat 6 tails this project's own
        # events.log into a pane split off the coordinator window (window 0
        # is named "coordinator" — see llm-start.sh's `new-session -n
        # coordinator`), so any WORKER's violation line can end up rendered
        # inside the very coordinator window bg_violation_sweep_pass now
        # scans. Without a guard token embedded in the logged line itself,
        # that tailed line has nothing to stop it from being reattributed as
        # a fresh window=coordinator sighting on the next sweep tick — the
        # self-match guard only helps once the candidate match's surrounding
        # ±3 lines actually carry one of its tokens, and a bare events.log
        # line otherwise doesn't.
        if [ "$DRY_RUN" = "1" ]; then
            log_event watch.bg_violation "issue=$issue window=$win marker=$matched (WATCH_BG_VIOLATION_PATTERN) dry_run=1"
            continue
        fi
        log_event watch.bg_violation "issue=$issue window=$win marker=$matched (WATCH_BG_VIOLATION_PATTERN)"

        # The coordinator window has no worktree/outbox of its own to drop
        # a message into, and send-keys'ing a live coordinator pane is
        # exactly what prompts/coordinator.md forbids doing to any agent's
        # pane (see this function's header comment) — the log_event call
        # above is this role's entire delivery. prompts/coordinator.md's
        # per-wake self-check greps events.log for its own violations.
        [ "$is_coordinator" = "1" ] && continue

        [ "$WATCH_OUTBOX" = "1" ] || continue
        local outbox tmp
        outbox="$wt_dir/.swarm/tasks/outbox"
        mkdir -p "$outbox" 2>/dev/null || continue
        tmp="$(mktemp -p "$outbox" .tmp.XXXXXX 2>/dev/null)" || continue
        # Mentions WATCH_BG_VIOLATION_SWEEP_SECS deliberately: besides
        # pointing the reader at the config knob, it's one of this
        # function's own self-match guard tokens (see above) — so if this
        # message ever gets rendered back into an iss-* pane (a worker
        # cats its own outbox, or the coordinator relays it), the sweep
        # recognizes its own output instead of re-triggering on it.
        cat > "$tmp" <<EOF
---
kind: fyi
task_id: watcher-bg-violation
ts: $(date -u +%Y-%m-%dT%H:%M:%SZ)
---
Automated foreground-only check (issue #298, WATCH_BG_VIOLATION_SWEEP_SECS) detected a background-shell UI marker in iss-$issue's tmux pane: "$matched". This usually means a Bash call ran with run_in_background=true (or a shell-level &/nohup/disown), against prompts/worker.md's "Run long commands in the foreground" rule. Flag it in your next report as a worker-policy violation per prompts/coordinator.md "Talking to workers" — the pane may be mid-task, so don't try to autoremediate, just surface it.
EOF
        mv "$tmp" "$outbox/$(date -u +%Y%m%dT%H%M%SZ)-bg-violation-iss-$issue.md" 2>/dev/null \
            || rm -f "$tmp" 2>/dev/null
    done <<< "$windows"
}

# timeout_retry_sweep_pass
#
# issue #467: mechanical backstop for prompts/worker.md's "Stop after two
# timeouts on the same command" rule — see WATCH_TIMEOUT_RETRY_SWEEP_SECS's
# header comment for the full rationale (same shape as
# bg_violation_sweep_pass's relationship to its own prompt rule).
#
# Scans every iss-* window's last -S -200 lines of rendered pane for
# WATCH_TIMEOUT_RETRY_PATTERN — the WATCH_TIMEOUT_HIT marker a worker echoes
# per the prompt rule above on every command that exits 124 — and counts
# hits. A count at or above WATCH_TIMEOUT_RETRY_MIN_COUNT is a NEW sighting
# (edge-triggered via the TIMEOUT_RETRY_LOGGED dedup map so a worker still
# stuck in the loop doesn't get a fresh message every sweep tick forever).
# Deliberately simpler than bg_violation_sweep_pass in one way: no
# coordinator-window scan (the issue's own acceptance criteria scope this to
# worker panes — a coordinator retrying a stuck command is the existing
# bg-violation/self-check territory, not this one). But it needs the same
# self-match guard bg_violation_sweep_pass has, for the same reason: a worker
# that obeys the rule (two real timeouts, then it stops) can still narrate
# the marker afterward — a decision-needed message's own wording, e.g.
# "that's a second WATCH_TIMEOUT_HIT, filing a decision-needed message" —
# and that line lands in the pane right next to the two legitimate echoed
# markers. 2 real + 1 narrated = 3, tripping the sweep on a worker that did
# everything right (self-review finding). Line-anchoring the pattern
# (`^WATCH_TIMEOUT_HIT`) was tried and reverted: Claude Code renders a Bash
# tool's stdout indented under a `⎿` glyph, never at column 0, so the real
# echo would never match an anchored pattern either (a second self-review
# finding). Guards instead on nearby context, same as bg_violation_sweep_pass:
# a candidate within 3 lines of WATCH_TIMEOUT_RETRY_SWEEP_SECS/_PATTERN/
# _MIN_COUNT, "decision-needed", or "worker.md" is prose about the feature,
# not the feature firing, and doesn't count. None of those tokens appear in
# the worker rule's own echoed output or the command line before it, so a
# real hit is never guarded away by this.
#
# Known gap (self-review finding, accepted as-is): the count is per PANE,
# not per command, so 3 different one-off timeouts on 3 unrelated commands
# (a test run, a build, a deploy) within the same 200-line window add up
# to the same count as one command stuck retrying — the rule is
# per-command, this sweep's counter isn't. Parsing each marker's cmd=
# field to group by command would fix it precisely but makes the sweep
# depend on a field worker.md shows as an example, not a mandated schema.
# Cheaper and lower-risk: the outbox message below says the count may
# span different commands and tells the reader to check the cmd= fields
# themselves before concluding a violation — same "detection only, inspect
# before acting" posture this sweep already has everywhere else.
timeout_retry_sweep_pass() {
    tmux has-session -t "$SESSION_NAME" 2>/dev/null || return 0

    local windows
    windows="$(tmux list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null | grep '^iss-' || true)"
    [ -n "$windows" ] || return 0

    local win
    while IFS= read -r win; do
        [ -n "$win" ] || continue
        local issue wt_dir content clean matched_lines ml cand_lineno count
        issue="${win#iss-}"
        [[ "$issue" =~ ^[0-9]+$ ]] || continue
        wt_dir="$(own_wt_dir_for_issue "$issue")" || continue

        content="$(tmux capture-pane -t "$SESSION_NAME:$win.0" -p -S -200 2>/dev/null)" || continue
        clean="$(printf '%s\n' "$content" | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b\][^\x07]*\x07//g; s/\x1b[()][AB012]//g; s/\r/\n/g')"
        # `-n` (line-numbered) + `-o` (match-only), like
        # bg_violation_sweep_pass, so each candidate's own line number is
        # available to check its surrounding context below. `|| true`:
        # under this file's `set -euo pipefail`, grep's no-match case
        # exits 1, which pipefail would otherwise turn into an abort of
        # the whole script on this line every ordinary tick.
        matched_lines="$(printf '%s\n' "$clean" | LC_ALL=C grep -noE "$WATCH_TIMEOUT_RETRY_PATTERN" 2>/dev/null)" || true

        count=0
        if [ -n "$matched_lines" ]; then
            while IFS= read -r ml; do
                [ -n "$ml" ] || continue
                cand_lineno="${ml%%:*}"
                # Self-match guard (see header comment above): a candidate
                # near one of these tokens is a worker's own prose about
                # the feature, not the feature firing — don't count it.
                printf '%s\n' "$clean" \
                    | sed -n "$((cand_lineno > 3 ? cand_lineno - 3 : 1)),$((cand_lineno + 3))p" \
                    | LC_ALL=C grep -qE 'WATCH_TIMEOUT_RETRY_SWEEP_SECS|WATCH_TIMEOUT_RETRY_PATTERN|WATCH_TIMEOUT_RETRY_MIN_COUNT|decision-needed|worker\.md' \
                    && continue
                count=$((count + 1))
            done <<< "$matched_lines"
        fi

        if [ "$count" -lt "$WATCH_TIMEOUT_RETRY_MIN_COUNT" ]; then
            unset "TIMEOUT_RETRY_LOGGED[$win]" 2>/dev/null || true
            continue
        fi
        [ -n "${TIMEOUT_RETRY_LOGGED[$win]:-}" ] && continue
        TIMEOUT_RETRY_LOGGED[$win]=1

        # DRY_RUN=1 (log-only, same convention as every other side-effecting
        # pass in this file): don't drop a real outbox message, just log
        # that this pass would have.
        if [ "$DRY_RUN" = "1" ]; then
            log_event watch.timeout_retry "issue=$issue window=$win count=$count (WATCH_TIMEOUT_RETRY_PATTERN) dry_run=1"
            continue
        fi
        log_event watch.timeout_retry "issue=$issue window=$win count=$count (WATCH_TIMEOUT_RETRY_PATTERN)"

        [ "$WATCH_OUTBOX" = "1" ] || continue
        local outbox tmp
        outbox="$wt_dir/.swarm/tasks/outbox"
        mkdir -p "$outbox" 2>/dev/null || continue
        tmp="$(mktemp -p "$outbox" .tmp.XXXXXX 2>/dev/null)" || continue
        cat > "$tmp" <<EOF
---
kind: fyi
task_id: watcher-timeout-retry
ts: $(date -u +%Y-%m-%dT%H:%M:%SZ)
---
Automated timeout-retry check (issue #467, WATCH_TIMEOUT_RETRY_SWEEP_SECS) saw $count WATCH_TIMEOUT_HIT marker(s) in iss-$issue's recent pane output. This sweep counts markers across the whole pane, not per command, so $count could be one command stuck in a retry loop or several unrelated one-off timeouts (e.g. a test run, then a build, then a deploy, each timing out once) — check each marker's cmd= field before concluding anything. If they're the SAME command repeating: per prompts/worker.md's "Stop after two timeouts on the same command" rule, two consecutive 124 exits on it should already have stopped the worker and parked it with a decision-needed outbox message; flag a worker-policy violation only if that hasn't happened. Inspect the pane before treating this step as ordinary progress either way — don't try to autoremediate, the pane may be mid-task.
EOF
        mv "$tmp" "$outbox/$(date -u +%Y%m%dT%H%M%SZ)-timeout-retry-iss-$issue.md" 2>/dev/null \
            || rm -f "$tmp" 2>/dev/null
    done <<< "$windows"
}

# status_poll_pass
#
# Behavior B fast path (issue #119): scan every worktree's
# .swarm/tasks/status/ dir (worker->coordinator "done" declaration, see
# issue #129) for a state of "ready-for-review" and fire the acceptance
# check. Cheap (local filesystem only), so this runs every 2s from the
# timer loop regardless of WATCH_PR_POLL_SECS.
status_poll_pass() {
    [ "$HAVE_JQ" = "1" ] || return 0
    shopt -s nullglob
    local f wt_dir issue state task_id
    for f in "$WORKSPACE"/wt-issue-*/.swarm/tasks/status/*.json; do
        case "$f" in *.check.json) continue ;; esac
        wt_dir="${f%/.swarm/tasks/status/*}"
        # issue #357: $WORKSPACE can be shared with sibling projects under
        # flat grouping, so verify this glob hit is actually registered
        # against THIS project's git before acting on it (see
        # is_own_worktree_dir) — a same-numbered foreign worktree's status
        # file would otherwise trigger maybe_run_check inside SOMEONE
        # ELSE's worktree.
        is_own_worktree_dir "$wt_dir" || continue
        issue="$(basename "$wt_dir")"; issue="${issue#wt-issue-}"
        # task_id = filename sans .json, per the #129 status-file path
        # convention (<task_id>.json) — not the JSON body's task_id field,
        # so this stays correct even without jq.
        task_id="$(basename "$f" .json)"
        state=$(jq -r '.state // empty' "$f" 2>/dev/null) || continue
        if [ "$state" = "ready-for-review" ]; then
            maybe_run_check "$wt_dir" "$issue" "$task_id"
        fi
    done
    shopt -u nullglob
}

# pr_state_for_worktree <worktree-dir> <issue>
#
# Best-effort PR state lookup for whatever branch is actually checked out
# in the worktree (falls back to fix/issue-N if that can't be resolved —
# e.g. a fixture dir in tests, or a worktree mid-provision). One `gh pr
# view` round-trip; only called right after a check-claim is won (see
# maybe_run_check), so it's not on any hot polling path. Echoes the state
# string (OPEN/MERGED/CLOSED/...) or nothing on any failure — callers must
# treat empty as "unknown, don't skip."
pr_state_for_worktree() {
    local wt_dir="$1" issue="$2" branch
    branch="$(git -C "$wt_dir" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
    [ -n "$branch" ] || branch="fix/issue-$issue"
    (cd "$wt_dir" 2>/dev/null && gh pr view "$branch" --json state -q .state 2>/dev/null) || true
}

# check_json_state <check-json-path>
#
# Extracts .state from a *.check.json without requiring jq (this runs from
# both the jq-gated status_poll_pass and the always-on pr_poll_pass).
check_json_state() {
    sed -n 's/.*"state":"\([a-zA-Z_]*\)".*/\1/p' "$1" 2>/dev/null | sed -n 1p
}

# reconcile_missing_outcome <worktree-dir> <issue> <task_id> <reason>
#
# (issue #451, α of #450 finding 1 — supersedes #314's synth_outcome)
# Called from maybe_run_check right after the check-claim is won, i.e. the
# same one-per-done-task moment synth_outcome used to fire. Where that
# function FABRICATED a done/<id>.ok.json so the coordinator's
# worker-finished wake (on_outcome -> coord.wake, which only triggers on a
# new done/<id>.{ok,err}.json) had something to trigger on, this function
# never writes one — the worker is now the sole writer, via
# scripts/task-done.sh (prompts/worker.md § "Task completion"), so a
# genuine completion record lands in the SAME watched path on its own and
# the existing inotify/poll -> worker.finish -> coord.wake pipeline fires
# unmodified with no coordinator help needed.
#
# A done signal (ready-for-review status, or a PR appearing) with no
# outcome record yet is not itself a problem — it usually just means the
# worker hasn't reached its task-done.sh step yet, or (pre-#451 worktree)
# never will on its own; see task-done.sh's header for that migration
# story. Log it (watch.reconcile) for visibility and no-op otherwise:
# duplicate suppression (this — or a second call — seeing an existing
# record does nothing) plus this function deliberately taking NO other
# action.
#
# An earlier version of this also dropped a one-time reminder brief into
# the worktree's inbox/. Removed (self-review finding on this PR): that
# file is indistinguishable from a real task brief to claim_next_task()
# AND to WORKER_AUTO_DELIVER's worker_pending_brief() — a parked worker
# whose current task is already status=ready-for-review gets /quit'd to
# "claim" it, burning a full extra agent dispatch on what was meant to be
# a one-line reminder, and (when maybe_run_check's PR-open backstop had
# fallen back to a synthesized task_id like "pr-issue-N", which isn't
# purely digits) the resulting done/nudge-pr-issue-N.ok.json defeats
# on_outcome's `-<issue>` filename parser. Logging alone fully solves the
# duplicate-record problem this issue exists for; a safer proactive nudge
# (a channel claim_next_task never treats as claimable work) is future
# scope, not this α slice.
reconcile_missing_outcome() {
    local wt_dir="$1" issue="$2" task_id="$3" reason="${4:-check_claim_won}"
    local done_dir="$wt_dir/.swarm/tasks/done"

    local f
    for f in "$done_dir/${task_id}.ok.json" "$done_dir/${task_id}.err.json"; do
        [ -e "$f" ] && return 0   # already recorded — nothing to reconcile
    done

    log_event watch.reconcile "issue=$issue task_id=$task_id reason=$reason"
}

# maybe_run_check <worktree-dir> <issue> [task_id] [pr_created_at]
#
# Resolve + claim + run the acceptance check for a worker that has
# signaled done (either status_poll_pass or pr_poll_pass called us). Both
# callers converge here so a task that fires both signals in the same
# window only runs its check once — the claim is an atomic `mkdir`
# (kernel-level single-writer).
#
# task_id: status_poll_pass always knows it (the file it just read).
# pr_poll_pass (PR-open backstop) doesn't — it only knows the issue. In
# that case we look for the first status file that hasn't already been
# claimed/checked and use ITS task_id, rather than guessing (a prior
# version picked the lexicographically-latest status file, which could
# grab the WRONG task in a worktree that's processed more than one, and
# permanently consume the claim so the real ready-for-review task never
# gets checked). We only fall back to a synthetic per-issue key when the
# worktree has no status file at all — the literal "worker never wrote
# the #129 convention" case the backstop exists for.
#
# pr_created_at: only ever passed by pr_poll_pass (already has it from its
# one `gh pr list` call, so no extra round-trip; empty in GITHUB_SOURCE=cminder
# mode when the mirror lacks it, and then read with gh from <pr_number>, arg 5, passed in mirror mode only). issue #475: right before
# we'd synthesize that per-issue key, check whether the CURRENT processing/
# brief was claimed after this PR already existed — a coordinator-queued
# follow-up brief against an already-open PR (fix a merge conflict, etc.),
# still mid-flight. Without this, "any branch with a PR at all counts as
# done" (this function's whole reason for existing) fires a check-on-done
# run against a tree the worker hasn't finished touching, and permanently
# consumes the synthesized key before the worker's real completion could
# ever use it. See followup_brief_postdates_pr's own header.
#
# issue #181: the claim dir is released (rmdir) as soon as its run reaches
# a terminal outcome (pass/fail/skipped) — see execute_check below — so
# kill-worktree.sh's reap-side guard only sees it as "in flight" for the
# actual duration of the check, not forever. That means claim-dir
# ABSENCE can no longer be used as an "already handled" signal (a
# completed task's claim is gone too) — the "unclaimed" scan below and
# the fast-path re-entry check just above it both key off the *.check.json
# terminal state instead, which IS permanent.
declare -gA PR_CREATED_AT_CACHE=()   # issue #1210: pr -> real creation time read via gh
maybe_run_check() {
    local wt_dir="$1" issue="$2" task_id="${3:-}" pr_created_at="${4:-}" pr_number="${5:-}"
    local status_dir="$wt_dir/.swarm/tasks/status"
    mkdir -p "$status_dir" 2>/dev/null || return 0

    # Reason for reconcile_missing_outcome below, fixed BEFORE task_id gets
    # resolved/defaulted a few lines down: status_poll_pass always passes
    # an explicit task_id (it just read the status file); pr_poll_pass
    # never does (PR-open backstop, issue-only).
    local reconcile_reason="pr_open_no_outcome"
    [ -n "$task_id" ] && reconcile_reason="status_ready_no_outcome"

    if [ -z "$task_id" ]; then
        # Distinguish "no status file exists at all" (synthesize a key —
        # this is the literal backstop case) from "a status file exists
        # but is already claimed or resolved" (some other pass already
        # owns/finished it — return, don't synthesize a SECOND key for the
        # same issue, which would double-run the check under a different
        # task_id).
        local f candidate any_status=0 unclaimed=""
        shopt -s nullglob
        for f in "$status_dir"/*.json; do
            case "$f" in *.check.json) continue ;; esac
            any_status=1
            candidate="$(basename "$f" .json)"
            if [ -d "$status_dir/${candidate}.check-claim" ]; then
                continue   # in flight — some other pass owns it
            fi
            if [ -f "$status_dir/${candidate}.check.json" ]; then
                case "$(check_json_state "$status_dir/${candidate}.check.json")" in
                    pass|fail|skipped) continue ;;   # already resolved
                esac
            fi
            unclaimed="$candidate"
            break
        done
        shopt -u nullglob
        # issue #1210: the mirror has no PR creation time, and the follow-up guard
        # below must not run on a stand-in (a late updatedAtGh would make a
        # follow-up brief look older than the PR and fire a check on unfinished
        # work). Read the real time with gh, only here where the decision is made
        # (cached: it never changes); unreadable -> skip the check this pass.
        if [ -z "$unclaimed" ] && [ "$any_status" = "0" ] && [ -z "$pr_created_at" ] && [ -n "$pr_number" ]; then
            pr_created_at="${PR_CREATED_AT_CACHE[$pr_number]:-}"
            if [ -z "$pr_created_at" ]; then
                pr_created_at="$(cd "$PROJECT_DIR" && gh pr view "$pr_number" --json createdAt --jq '.createdAt // ""' 2>/dev/null </dev/null)" || pr_created_at=""
                [ -z "$pr_created_at" ] || PR_CREATED_AT_CACHE[$pr_number]="$pr_created_at"
            fi
            [ -n "$pr_created_at" ] || return 0
        fi
        if [ -n "$unclaimed" ]; then
            task_id="$unclaimed"
        elif [ "$any_status" = "1" ]; then
            return 0
        elif [ -n "$pr_created_at" ] && followup_brief_postdates_pr "$pr_created_at" "$wt_dir"; then
            # issue #475: no status file at all, but the brief now in
            # processing/ was claimed after this PR already existed — a
            # follow-up brief on an already-open PR, not a worker that
            # skipped writing its status file. Don't synthesize a
            # per-issue key for it; the worker's own eventual
            # ready-for-review status file (or PR-merge) will drive the
            # real check-on-done run through the normal paths above.
            #
            # Self-review finding: without FOLLOWUP_SKIP_LOGGED (same dedup
            # shape as ORPHAN_PR_LOGGED above), this would log once per
            # WATCH_PR_POLL_SECS tick for the brief's entire in-flight
            # lifetime — hours, for a long follow-up task.
            if [ -z "${FOLLOWUP_SKIP_LOGGED[$issue]:-}" ]; then
                log_event watch.pr_poll "reason=followup_brief_postdates_pr issue=$issue pr_created_at=$pr_created_at"
                FOLLOWUP_SKIP_LOGGED[$issue]=1
            fi
            return 0
        else
            # The guard no longer applies (brief archived, or timestamps
            # unresolvable) — clear any stale dedup entry so a LATER
            # follow-up brief on this same issue logs fresh instead of
            # staying silently suppressed forever.
            unset "FOLLOWUP_SKIP_LOGGED[$issue]" 2>/dev/null || true
        fi
    fi
    [ -n "$task_id" ] || task_id="pr-issue-$issue"

    # issue #579: recorded alongside every check.json state below so
    # worker-listener.sh's try_reuse_check_on_done() (worktree-local,
    # doesn't cross the sandbox boundary into this main checkout) can tell
    # "this result is for the exact commit I'm at right now" from "a new
    # commit landed since" without needing anything outside the worktree.
    local head_sha
    head_sha="$(git -C "$wt_dir" rev-parse HEAD 2>/dev/null || true)"

    local check_json="$status_dir/${task_id}.check.json"
    if [ -f "$check_json" ]; then
        case "$(check_json_state "$check_json")" in
            pass|fail|skipped) return 0 ;;   # already resolved — don't re-run
        esac
    fi

    local claim_dir="$status_dir/${task_id}.check-claim"
    mkdir "$claim_dir" 2>/dev/null || return 0   # already claimed (in flight) — nothing to do

    # issue #451 (was #314's synth_outcome call): winning the claim is the
    # one moment each done task passes through exactly once — reconcile
    # here, before any of the skip/return branches below, so EVERY done
    # detection that still lacks an outcome record gets logged, including
    # pr_terminal skips: a merged-while-coordinator-slept PR with no
    # outcome yet is precisely a gap worth flagging. Never writes
    # done/*.json itself.
    reconcile_missing_outcome "$wt_dir" "$issue" "$task_id" "$reconcile_reason"

    # issue #181: the PR may already be MERGED/CLOSED by the time we win
    # the claim — the merge already validated the work, so spawning a
    # check now is redundant and would only hold the reap-blocking claim
    # for no benefit. Skip and let reap proceed.
    local pr_state
    pr_state="$(pr_state_for_worktree "$wt_dir" "$issue")"
    if [ "$pr_state" = "MERGED" ] || [ "$pr_state" = "CLOSED" ]; then
        printf '{"task_id":"%s","state":"skipped","check_exit":null,"head_sha":"%s","ts":"%s"}\n' \
            "$task_id" "$head_sha" "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" > "$check_json" 2>/dev/null || true
        log_event watch.check_on_done "issue=$issue task_id=$task_id result=skipped reason=pr_terminal_$pr_state"
        rmdir "$claim_dir" 2>/dev/null || true
        return 0
    fi

    printf '{"task_id":"%s","state":"checking","check_exit":null,"head_sha":"%s","ts":"%s"}\n' \
        "$task_id" "$head_sha" "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" > "$check_json" 2>/dev/null || true

    # Resolve the check command the same order worker-listener.sh does:
    #   1. brief marker in the task file (processing/ if still parked,
    #      done/ if the listener already archived it)
    #   2. standing per-issue check in the worktree
    #   3. listener-wide env default
    local check_cmd="" brief
    brief=$(find "$wt_dir/.swarm/tasks/processing" "$wt_dir/.swarm/tasks/done" \
                -maxdepth 1 -name "${task_id}*.md" 2>/dev/null | sed -n 1p)
    if [ -n "$brief" ]; then
        check_cmd=$(sed -n 's/.*<!-- SWARM_CHECK: \(.*\) -->.*/\1/p' "$brief" 2>/dev/null | sed -n 1p) || check_cmd=""
    fi
    if [ -z "$check_cmd" ] && [ -r "$wt_dir/.swarm/check.sh" ]; then
        check_cmd="bash .swarm/check.sh"
    fi
    [ -z "$check_cmd" ] && check_cmd="${WORKER_CHECK_CMD:-}"

    if [ -z "$check_cmd" ]; then
        printf '{"task_id":"%s","state":"skipped","check_exit":null,"head_sha":"%s","ts":"%s"}\n' \
            "$task_id" "$head_sha" "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" > "$check_json" 2>/dev/null || true
        log_event watch.check_on_done "issue=$issue task_id=$task_id result=skipped reason=no_check_resolved"
        rmdir "$claim_dir" 2>/dev/null || true
        return 0
    fi

    log_event watch.check_on_done "issue=$issue task_id=$task_id result=running"

    if [ "$DRY_RUN" = "1" ]; then
        echo "[$(date +%T)] [DRY] check-on-done issue #$issue (task $task_id): $check_cmd"
        printf '{"task_id":"%s","state":"skipped","check_exit":null,"head_sha":"%s","ts":"%s"}\n' \
            "$task_id" "$head_sha" "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" > "$check_json" 2>/dev/null || true
        rmdir "$claim_dir" 2>/dev/null || true
        return 0
    fi

    execute_check "$wt_dir" "$issue" "$task_id" "$check_cmd" "$check_json" "$claim_dir" "$head_sha"
}

# check_is_duplicate <wt_dir> <issue> <task_id> <check_json> <claim_dir> <head_file> <head_sha>
#
# issue #561: one completion reaches maybe_run_check under several task_ids
# (pr-issue-N from the PR backstop, the worker's own status file, each rework
# round's timestamped id), and each id wins its own claim. Keyed on the
# worktree's HEAD instead: if the last check started for this issue was for
# the same commit and is still running or already resolved pass/fail, this
# one is a duplicate — record it as skipped and release the claim. A
# superseded run records "skipped" too, so it never blocks a re-check.
# Returns 0 if it was a duplicate (and fully handled), 1 otherwise.
check_is_duplicate() {
    local issue="$2" task_id="$3" check_json="$4" claim_dir="$5" head_file="$6" head_sha="$7"
    [ -n "$head_sha" ] && [ -r "$head_file" ] || return 1
    local prev_sha prev_task prev_json
    read -r prev_sha prev_task prev_json < "$head_file" || return 1
    [ "$prev_sha" = "$head_sha" ] && [ "$prev_task" != "$task_id" ] || return 1
    case "$(check_json_state "$prev_json")" in
        pass|fail) ;;
        checking)
            # Only a live run counts — a crashed one must not block forever.
            [ -n "$CHECK_RUNNER" ] || [ -n "$(check_pane_for_issue "$issue")" ] || return 1 ;;
        *) return 1 ;;
    esac
    printf '{"task_id":"%s","state":"skipped","check_exit":null,"head_sha":"%s","ts":"%s"}\n' \
        "$task_id" "$head_sha" "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" > "$check_json" 2>/dev/null || true
    log_event watch.check_on_done "issue=$issue task_id=$task_id result=skipped reason=duplicate_of_$prev_task"
    rmdir "$claim_dir" 2>/dev/null || true
    return 0
}

# check_pane_for_issue <issue>
#
# issue #561: echoes the pane id of this issue's check pane (tagged with the
# @swarm_chk_issue pane option when created), or nothing.
check_pane_for_issue() {
    tmux list-panes -s -t "$SESSION_NAME" -F '#{pane_id} #{@swarm_chk_issue}' 2>/dev/null \
        | awk -v i="$1" '!d && $2 == i { print $1; d=1 }'
}

# record_check_result <task_id> <issue> <check_json> <exit-code> <head_sha>
#
# Single place that writes the watcher-owned <task_id>.check.json + the
# events.log line, so both the synchronous CHECK_RUNNER (test) path and
# the real tmux path record results identically.
record_check_result() {
    local task_id="$1" issue="$2" check_json="$3" rc="$4" head_sha="$5"
    local state="pass"
    [ "$rc" -eq 0 ] || state="fail"
    printf '{"task_id":"%s","state":"%s","check_exit":%d,"head_sha":"%s","ts":"%s"}\n' \
        "$task_id" "$state" "$rc" "$head_sha" "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" > "$check_json" 2>/dev/null || true
    log_event watch.check_on_done "issue=$issue task_id=$task_id result=$state check_exit=$rc"
}

# execute_check <worktree-dir> <issue> <task_id> <check-cmd> <check-json> <claim-dir> <head-sha>
#
# Runs the resolved check (claim already taken by the caller) and records
# the result. Two backends:
#   - CHECK_RUNNER set (tests): synchronous — run "$CHECK_RUNNER <worktree>
#     <check_cmd>", record the result immediately via record_check_result.
#     No tmux dependency.
#   - default: run in a visible tmux pane. check_cmd is free-form text (from
#     a SWARM_CHECK marker, .swarm/check.sh, or WORKER_CHECK_CMD) — rather
#     than interpolate it into a `tmux ... bash -c "..."` string (a stray
#     single quote would break, or worse, the nested shell), we write a small
#     standalone script and hand tmux its path. Each dynamic value is written
#     as its own `NAME=%q` assignment (printf %q shell-quotes it correctly
#     regardless of content); the rest of the script is a literal heredoc
#     ('SCRIPT' — unexpanded by this shell) that just references those
#     variables normally.
#
# issue #561: one check pane per issue, never a pile of chk-N windows.
#   - Duplicate done-signals for the same HEAD are skipped (check_is_duplicate).
#   - The pane is split into the worker's iss-N window (chk-N window only if
#     that's gone), tagged @swarm_chk_issue, and reused: a newer check for
#     the same issue respawns it, killing the older run (which records itself
#     as skipped/superseded). Concurrent same-worktree Gradle runs used to
#     corrupt each other's build/ and hang.
#   - Pass closes the pane after a short pause; fail/timeout/Ctrl-C keeps it.
#     Full output is tee'd to .swarm/checks/ in the main checkout, so it
#     outlives both the pane and the worktree.
#   - timeout -k: the Gradle client ignored SIGTERM and hung for 13h.
#     Ctrl-C is forwarded to timeout's process group by hand, since timeout
#     moves the check out of the tty's foreground group.
#
# issue #579: the output is ALSO tee'd to a second copy at
# <worktree>/.swarm/tasks/done/<task_id>.check.log — the exact path
# worker-listener.sh's own run_check() would have written if it had run
# this check itself. worker-listener.sh runs sandboxed with only its own
# worktree mounted (never this main checkout, where the first copy above
# lives — see that script's header on why it can't reach .swarm/checks/
# here at all), so this second copy is what lets it reuse this result's
# output (CHECK_TAIL on a reused pass/fail) without crossing that boundary.
# The main-checkout copy stays the durable, post-reap artifact; this one is
# disposable, worktree-local, and only ever read by this same worktree's
# own listener.
#
# issue #181: claim_dir is released (rmdir) as soon as this reaches a
# terminal outcome — synchronously here for the CHECK_RUNNER/no-tmux/spawn-
# failure paths, or inside the runner_script itself for the real tmux path
# (that one completes asynchronously, long after this function returns).
# kill-worktree.sh's reap-side guard treats claim_dir existence as "check
# in flight, defer" — releasing it promptly is what lets reap proceed
# right after the check finishes instead of waiting out the stale-claim TTL.
execute_check() {
    local wt_dir="$1" issue="$2" task_id="$3" check_cmd="$4" check_json="$5" claim_dir="$6" head_sha="$7"
    local checks_dir head_file
    checks_dir="$(dirname "$EVENTS_LOG")/checks"
    mkdir -p "$checks_dir" 2>/dev/null || true
    head_file="$checks_dir/issue-${issue}.head"

    check_is_duplicate "$wt_dir" "$issue" "$task_id" "$check_json" "$claim_dir" "$head_file" "$head_sha" && return 0
    [ -n "$head_sha" ] && printf '%s %s %s\n' "$head_sha" "$task_id" "$check_json" > "$head_file" 2>/dev/null

    # issue #579: worker-listener.sh's reuse read (same worktree, local
    # path — see this function's own header) always lands at this exact
    # path, whichever backend below actually produces it.
    local wt_log_file="$wt_dir/.swarm/tasks/done/${task_id}.check.log"
    mkdir -p "$(dirname "$wt_log_file")" 2>/dev/null || true

    if [ -n "$CHECK_RUNNER" ]; then
        local rc=0
        "$CHECK_RUNNER" "$wt_dir" "$check_cmd" > "$wt_log_file" 2>&1 || rc=$?
        record_check_result "$task_id" "$issue" "$check_json" "$rc" "$head_sha"
        rmdir "$claim_dir" 2>/dev/null || true
        return 0
    fi

    if ! command -v tmux >/dev/null 2>&1 || ! tmux has-session -t "$SESSION_NAME" 2>/dev/null; then
        log_event watch.check_on_done "issue=$issue task_id=$task_id result=skipped reason=no_tmux_session"
        printf '{"task_id":"%s","state":"skipped","check_exit":null,"head_sha":"%s","ts":"%s"}\n' \
            "$task_id" "$head_sha" "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" > "$check_json" 2>/dev/null || true
        rmdir "$claim_dir" 2>/dev/null || true
        return 0
    fi

    local timeout_secs="${WORKER_CHECK_TIMEOUT:-600}"
    local runner_script="$wt_dir/.swarm/tasks/status/${task_id}.check-run.sh"
    local log_file="$checks_dir/issue-${issue}-${task_id}.log"
    {
        printf '#!/usr/bin/env bash\n'
        printf 'ISSUE=%q\n'        "$issue"
        printf 'TASK_ID=%q\n'      "$task_id"
        printf 'CHECK_CMD=%q\n'    "$check_cmd"
        printf 'CHECK_JSON=%q\n'   "$check_json"
        printf 'CLAIM_DIR=%q\n'    "$claim_dir"
        printf 'EVENTS_LOG=%q\n'   "$EVENTS_LOG"
        printf 'TIMEOUT_SECS=%q\n' "$timeout_secs"
        printf 'LOG_FILE=%q\n'     "$log_file"
        printf 'WT_LOG_FILE=%q\n' "$wt_log_file"
        printf 'HEAD_SHA=%q\n'    "$head_sha"
        printf 'PASS_CLOSE_SECS=%q\n' "${CHECK_PASS_CLOSE_SECS:-10}"
        printf 'SLOT_LIB=%q\n'    "$SCRIPT_DIR/check-slot.sh"
        printf 'SLOT_DIR=%q\n'    "${CHECK_SLOT_DIR:-$HOST_STATE_DIR/check-slots}"
        printf 'SLOT_COUNT=%q\n'  "${WORKER_CHECK_MAX_CONCURRENT:-1}"
        # issue #1161: marker the worker-listener reads to tell "queued for a slot"
        # (waits, not counted against its timeout) from "check running".
        printf 'QUEUED_MARK=%q\n' "${claim_dir%.check-claim}.check-queued"
        # Mirrors record_check_result's output shape exactly — see that
        # function if this drifts. Kept as inline shell (not a call back
        # into this script) because this runs as a separate tmux process.
        cat <<'SCRIPT'
record() {  # <state> <check_exit|null> [reason]
    local ts; ts=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
    printf '{"task_id":"%s","state":"%s","check_exit":%s,"head_sha":"%s","ts":"%s"}\n' "$TASK_ID" "$1" "$2" "$HEAD_SHA" "$ts" > "$CHECK_JSON"
    rm -f "$QUEUED_MARK"
    rmdir "$CLAIM_DIR" 2>/dev/null || true
    printf '%s  %-15s %s\n' "$ts" 'watch.check_on_done' \
        "issue=$ISSUE task_id=$TASK_ID result=$1 check_exit=$2${3:+ reason=$3} log=$LOG_FILE" >> "$EVENTS_LOG"
}
tpid=""
superseded() {  # pane respawned for a newer check, or killed with its window
    [ -n "$tpid" ] && kill -KILL -- "-$tpid" 2>/dev/null
    record skipped null superseded
    exit 0
}
trap superseded HUP TERM
interrupted=0
trap 'interrupted=1; check_slot_abort=1; [ -n "$tpid" ] && kill -INT -- "-$tpid" 2>/dev/null' INT

{ echo "--- check-on-done: issue #$ISSUE (task $TASK_ID) ---"; echo "check: $CHECK_CMD"; } | tee "$LOG_FILE" "$WT_LOG_FILE"
# issue #1160: wait for a host-wide check slot BEFORE the timeout clock starts.
# 0 = unlimited (no cap). The slot rides on this shell's fd 9; the check runs with 9>&-.
if [ "$SLOT_COUNT" != 0 ] && [ -r "$SLOT_LIB" ]; then
    . "$SLOT_LIB"
    : > "$QUEUED_MARK" 2>/dev/null || true
    # Called directly (not in a pipe): a subshell would drop the fd-9 lock.
    check_slot_acquire "$SLOT_DIR" "$SLOT_COUNT" 0 5 "$CLAIM_DIR" || [ "$interrupted" = 1 ] || true
    rm -f "$QUEUED_MARK"
    if [ "${CHECK_SLOT_WAITED:-0}" -gt 0 ]; then
        echo "--- check queued ${CHECK_SLOT_WAITED}s for a check slot; timeout clock starts now ---" | tee -a "$LOG_FILE" "$WT_LOG_FILE"
        printf '%s  %-15s %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" 'watch.check_slot' \
            "issue=$ISSUE task_id=$TASK_ID result=acquired queued_secs=$CHECK_SLOT_WAITED" >> "$EVENTS_LOG"
    fi
fi
if [ "$interrupted" = 1 ]; then   # Ctrl-C while queued: never start the check
    rc=130
else
timeout -k 30 "$TIMEOUT_SECS" bash -c "$CHECK_CMD" 9>&- > >(tee -ia "$LOG_FILE" "$WT_LOG_FILE") 2>&1 &
tpid=$!
rc=0; wait "$tpid" || rc=$?
while kill -0 "$tpid" 2>/dev/null; do rc=0; wait "$tpid" || rc=$?; done
tpid=""
fi
exec 9>&-   # release the check slot now: a failed check's pane stays open for review

reason=""
[ "$interrupted" = 1 ] && reason=interrupted
case "$rc" in 124|137) [ -z "$reason" ] && reason=timeout_${TIMEOUT_SECS}s ;; esac
if [ "$rc" -eq 0 ] && [ -z "$reason" ]; then
    trap - HUP TERM
    record pass 0
    echo "--- check pass — this pane closes in ${PASS_CLOSE_SECS}s. Log: $LOG_FILE ---"
    sleep "$PASS_CLOSE_SECS"
    exit 0
fi
[ "$rc" -eq 0 ] && rc=130
record fail "$rc" "$reason"
case "$reason" in
    timeout_*) echo "--- check TIMED OUT (exit $rc, $reason) — not a test failure; the run was killed mid-build. Pane kept for review; Ctrl-D closes it. Log: $LOG_FILE ---" ;;
    *) echo "--- check FAILED (exit $rc${reason:+, $reason}) — pane kept for review; Ctrl-D closes it. Log: $LOG_FILE ---" ;;
esac
trap - HUP TERM INT
exec bash
SCRIPT
    } > "$runner_script" 2>/dev/null
    chmod +x "$runner_script" 2>/dev/null

    local pane how
    pane="$(check_pane_for_issue "$issue")"
    if [ -n "$pane" ]; then
        how="reused"
        tmux respawn-pane -k -t "$pane" -c "$wt_dir" bash "$runner_script" 2>/dev/null || pane=""
    elif tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null | grep -x "iss-$issue" >/dev/null; then
        how="split"
        pane="$(tmux split-window -d -v -l 35% -t "$SESSION_NAME:iss-$issue" -c "$wt_dir" \
                    -P -F '#{pane_id}' bash "$runner_script" 2>/dev/null)" || pane=""
    else
        how="window"
        pane="$(tmux new-window -d -t "$SESSION_NAME" -n "chk-$issue" -c "$wt_dir" \
                    -P -F '#{pane_id}' bash "$runner_script" 2>/dev/null)" || pane=""
    fi
    if [ -z "$pane" ]; then
        log_event watch.check_on_done.error "issue=$issue task_id=$task_id reason=tmux_${how}_failed"
        rmdir "$claim_dir" 2>/dev/null || true
        return 0
    fi
    tmux set-option -p -t "$pane" @swarm_chk_issue "$issue" 2>/dev/null || true
    tmux select-pane -t "$pane" -T "chk #$issue" 2>/dev/null || true
    log_event watch.check_on_done "issue=$issue task_id=$task_id result=started pane=$how log=$log_file"
}

# window_flags_sweep_pass (issue #594)
#
# Derives ✋ for every own worktree from its outbox — never event-driven,
# always recomputed fresh each tick, so it self-heals regardless of how
# the message arrived (a fresh on_message dispatch, a message dropped
# before this watcher process even started, or one left over from a
# crashed/restarted watcher) and clears itself the moment the file is
# archived to outbox/processed/ (per worker.md's "Never leave a handled
# message in outbox/ — unarchived means unread" — the glob below only
# ever matches the TOP of that directory, never processed/).
#
# A worktree can have more than one unprocessed message; this only needs
# to know whether at least one is kind: decision-needed, so it stops at
# the first match. `head -20` is enough to cover the outbox skeleton's
# whole `---`-delimited frontmatter block (kind/task_id/ts) without
# reading a potentially long message body.
window_flags_sweep_pass() {
    [ "$WATCH_WINDOW_FLAGS" = "1" ] || return 0

    local wt_dir issue f has_decision
    while IFS= read -r wt_dir; do
        [ -n "$wt_dir" ] || continue
        case "$(basename "$wt_dir")" in
            wt-issue-*) issue="$(basename "$wt_dir")"; issue="${issue#wt-issue-}" ;;
            *) continue ;;
        esac
        [[ "$issue" =~ ^[0-9]+$ ]] || continue

        has_decision=0
        shopt -s nullglob
        for f in "$wt_dir/.swarm/tasks/outbox"/*.md; do
            [ -f "$f" ] || continue
            if head -20 "$f" 2>/dev/null | grep -E '^kind:[[:space:]]*decision-needed[[:space:]]*$' >/dev/null; then
                has_decision=1
                break
            fi
        done
        shopt -u nullglob

        if [ "$has_decision" = "1" ]; then
            set_window_flag "iss-$issue" "✋" "outbox_decision_needed"
        else
            clear_window_flag "iss-$issue" "✋" "outbox_drained_or_processed"
        fi

        # issue #618: 💤 — a brief still claimed in processing/ while the
        # pane has sat idle WATCH_STALL_FLAG_SECS. Idle-since lives in
        # STALL_IDLE_SINCE (this timer loop's own long-lived process), so
        # a watcher restart just restarts the clock — fails toward no flag.
        stall_flag_update "$issue" "$wt_dir"
    done < <(own_worktree_dirs_for_scan "$PROJECT_DIR")
}

declare -gA STALL_IDLE_SINCE=()
stall_flag_update() {
    local issue="$1" wt_dir="$2" f claimed=0 now
    if [ "$WATCH_STALL_FLAG_SECS" -le 0 ]; then
        clear_window_flag "iss-$issue" "💤" "stall_flag_disabled"
        return 0
    fi
    for f in "$wt_dir/.swarm/tasks/processing"/*.md; do
        [ -f "$f" ] && { claimed=1; break; }
    done
    if [ "$claimed" = "0" ] || worker_pane_busy "iss-$issue"; then
        unset "STALL_IDLE_SINCE[$issue]" 2>/dev/null || true
        clear_window_flag "iss-$issue" "💤" "$([ "$claimed" = "0" ] && echo no_brief_claimed || echo worker_busy)"
        return 0
    fi
    now=$(date +%s)
    [ -n "${STALL_IDLE_SINCE[$issue]:-}" ] || STALL_IDLE_SINCE[$issue]=$now
    if [ $((now - STALL_IDLE_SINCE[$issue])) -ge "$WATCH_STALL_FLAG_SECS" ]; then
        set_window_flag "iss-$issue" "💤" "brief_claimed_idle_secs=$((now - STALL_IDLE_SINCE[$issue]))"
    fi
}

# coord_last_assistant_turn
#
# Sets COORD_LAST_ASSISTANT_EPOCH (0 when none found) and
# COORD_LAST_ASSISTANT_TEXT from the newest assistant-role line across this
# project's coordinator transcripts. Shared by coord_approval_flag_pass and
# coord_pending_approval_age. Globals rather than stdout because the text is
# multi-line. Returns 1 on missing jq or no transcript dir.
COORD_LAST_ASSISTANT_EPOCH=0
COORD_LAST_ASSISTANT_TEXT=""
coord_last_assistant_turn() {
    COORD_LAST_ASSISTANT_EPOCH=0
    COORD_LAST_ASSISTANT_TEXT=""
    [ "$HAVE_JQ" = "1" ] || return 1

    local dir
    dir="$(transcript_dir_for "$PROJECT_DIR")"
    [ -d "$dir" ] || return 1

    # Last assistant-role line of each candidate file (transcripts are
    # append-only, so a file's OWN last assistant line is always its
    # newest) — `tail -n 200` bounds the read cost regardless of how large
    # a long-running session's transcript has grown, since the turn we
    # want is always near the end of the file.
    local f line best_epoch=0 best_text="" ts epoch text
    for f in "$dir"/*.jsonl; do
        [ -r "$f" ] || continue
        line="$(tail -n 200 "$f" 2>/dev/null | LC_ALL=C grep -E '"role"[[:space:]]*:[[:space:]]*"assistant"' | tail -n 1)"
        [ -n "$line" ] || continue
        ts="$(printf '%s' "$line" | jq -r '.timestamp // empty' 2>/dev/null)" || continue
        [ -n "$ts" ] || continue
        epoch=$(date -u -d "$ts" +%s 2>/dev/null) || continue
        [ "$epoch" -gt "$best_epoch" ] || continue
        text="$(printf '%s' "$line" | jq -r '
            .message.content as $c |
            if ($c | type) == "string" then $c
            elif ($c | type) == "array" then ([$c[] | select(.type == "text") | .text] | join("\n"))
            else "" end' 2>/dev/null)" || text=""
        best_epoch="$epoch"
        best_text="$text"
    done
    COORD_LAST_ASSISTANT_EPOCH="$best_epoch"
    COORD_LAST_ASSISTANT_TEXT="$best_text"
}

# coord_approval_flag_pass (issue #594)
#
# 🔔 on the "coordinator" window: set when the COORDINATOR's own last
# transcript turn was an assistant message containing the literal text
# "Pending your approval:" (the exact phrase this project's own CLAUDE.md
# tells the coordinator to end a status/design reply with when it's
# waiting on an operator decision — see that file's "Reader" section),
# AND no human-typed turn has landed since. Cleared the moment a
# human-typed turn lands after that assistant message — reusing
# human_typed_since (this file's own #497 machinery) so an automated
# wake's own injected nudge, which also becomes a "user"-role transcript
# line, is correctly NOT mistaken for the operator's reply; only a turn
# human_typed_since itself would recognize as typed counts.
#
# Recomputed fresh every tick (same self-healing shape as
# window_flags_sweep_pass above): no watcher-restart-proof state to
# maintain, no missed transition to worry about — the newest assistant
# turn's text and timestamp are read straight off disk every time.
#
# Fails quiet (no flag change) on missing jq or an unreadable/absent
# transcript dir, same posture as every other transcript reader in this
# file.
coord_approval_flag_pass() {
    [ "$WATCH_WINDOW_FLAGS" = "1" ] || return 0
    coord_last_assistant_turn || return 0

    local dir best_epoch="$COORD_LAST_ASSISTANT_EPOCH"
    dir="$(transcript_dir_for "$PROJECT_DIR")"
    if [ "$best_epoch" -gt 0 ] && printf '%s' "$COORD_LAST_ASSISTANT_TEXT" | grep -F "Pending your approval:" >/dev/null; then
        if human_typed_since "$dir" "$((best_epoch + 1))" "$(coord_paste_epochs)" "$COORD_HUMAN_PASTE_GRACE_SECS"; then
            clear_window_flag coordinator "🔔" "approval_answered"
        else
            set_window_flag coordinator "🔔" "pending_approval"
        fi
    else
        clear_window_flag coordinator "🔔" "no_pending_approval"
    fi
}

# coord_pending_approval_age
#
# Echoes how many seconds the coordinator's newest turn has been an open
# "Pending your approval:" question (no human reply since), and returns 0.
# Returns 1 when no such question is open, or it can't be read (no jq, no
# transcript) — fail-open, same reading coord_approval_flag_pass uses.
coord_pending_approval_age() {
    coord_last_assistant_turn || return 1
    [ "$COORD_LAST_ASSISTANT_EPOCH" -gt 0 ] || return 1
    printf '%s' "$COORD_LAST_ASSISTANT_TEXT" | grep -F "Pending your approval:" >/dev/null || return 1
    human_typed_since "$(transcript_dir_for "$PROJECT_DIR")" "$((COORD_LAST_ASSISTANT_EPOCH + 1))" \
        "$(coord_paste_epochs)" "$COORD_HUMAN_PASTE_GRACE_SECS" && return 1
    printf '%s\n' $(( $(date +%s) - COORD_LAST_ASSISTANT_EPOCH ))
}

# run_watch_timer_loop
#
# Single background process driving Behavior A (WATCH_PR_POLL_SECS) and
# Behavior B fast-path (2s status-file poll). One process (not two) to keep
# trap-based cleanup simple — see the trap wired up near the bottom of the
# script.
#
# issue #226's worker auto-compact sweep deliberately does NOT live in this
# loop, even though it's gated by its own interval the same way pr_poll_pass
# is — a single maybe_worker_compact call can block for minutes (up to
# WORKER_COMPACT_START_TIMEOUT_SECS + WORKER_COMPACT_FINISH_TIMEOUT_SECS +
# WORKER_COMPACT_VERIFY_TIMEOUT_SECS ≈ 345s by default) waiting out a real
# compaction, and worker_compact_pass sweeps EVERY over-threshold iss-*
# window serially. Sharing this loop would stall status_poll_pass's 2s
# done-detection and the WATCH_PR_POLL_SECS reap backstop for every OTHER
# worker for the full duration of that wait — a real regression to
# already-shipped responsiveness, not an acceptable tradeoff for keeping
# process/trap bookkeeping simple. See run_worker_compact_loop below,
# started as its own background process.
#
# issue #210's coordinator poll-tick auto-compact trigger doesn't live here
# either, for the identical blocking-duration reason (a single
# maybe_auto_compact call, not a sweep, but the same ~345s worst case) — see
# run_auto_compact_poll_loop, started as its own background process right
# after this function.
run_watch_timer_loop() {
    local last_pr_poll=0 last_orphan_sweep=0 last_ready_sweep=0 last_bg_violation_sweep=0 last_timeout_retry_sweep=0 last_activity_poll=0 last_oob_merge_sweep=0 last_coord_wake_retry=0 last_coord_wake_busy_retry=0 last_worktree_sweep=0 last_pending_brief_sweep=0 last_pr_status_sweep=0 last_stranded_brief_sweep=0 last_sibling_sweep=0 last_sibling_mirror_sweep=0 last_runner_health_sweep=0 last_cminder_events=0 last_window_flags_sweep=0 last_sideline_sweep=0 last_stale_checkout=0 now
    # issue #756: first sibling scan one interval after start, not on tick one, so
    # it never delays the first deferred-wake retry or the startup passes.
    last_sibling_sweep=$(date +%s)
    last_runner_health_sweep=$(date +%s)
    # (issue #973) Startup: a marker left by a previous watcher with no pending wake.
    coord_composer_blocked_sweep
    # Tick order matters: tests/test-shape-window-flags.sh treats ready_sweep_pass as the
    # end-of-tick marker, so keep window sweeps and pr_poll_pass BEFORE ready_sweep_pass.
    while true; do
        sleep "$WATCH_TIMER_TICK_SECS"
        pr_open_snapshot_invalidate   # issue #1209: one open-PR fetch per tick
        # issue #457: a full pause stops every sweep here (reaps, PR polls, hold
        # retries); the main poll loop still records outcomes into coord-inbox/.
        watch_pause_full "$PROJECT_DIR/.swarm" && continue
        # (issue #973/#975) Orphaned or split-mode blocked marker: close the alert.
        coord_composer_blocked_sweep
        [ "$WATCH_CHECK_ON_DONE" = "1" ] && { status_poll_pass || true; }
        if [ "$WATCH_WINDOW_FLAGS" = "1" ] && [ "$WATCH_WINDOW_FLAGS_SWEEP_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_window_flags_sweep)) -ge "$WATCH_WINDOW_FLAGS_SWEEP_SECS" ]; then
                window_flags_sweep_pass || true
                coord_approval_flag_pass || true
                last_window_flags_sweep=$now
            fi
        fi
        if [ "$COORD_WAKE_RETRY_SECS" -gt 0 ] && ! coord_split_active; then
            now=$(date +%s)
            if [ $((now - last_coord_wake_retry)) -ge "$(coord_wake_retry_interval)" ]; then
                coord_wake_retry_pass || true
                last_coord_wake_retry=$now
            fi
        fi
        # issue #430: independent cadence/state from the dirty-draft retry
        # above — see COORD_WAKE_BUSY_RETRY_SECS's header comment for why
        # these are two separate gates rather than one shared retry.
        if [ "$COORD_WAKE_HOLD_RETRY_SECS" -gt 0 ] && ! coord_split_active; then
            now=$(date +%s)
            if [ $((now - last_coord_wake_busy_retry)) -ge "$COORD_WAKE_HOLD_RETRY_SECS" ]; then
                coord_wake_hold_retry_pass || true
                last_coord_wake_busy_retry=$now
            fi
        fi
        if [ "$WATCH_PR_POLL_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_pr_poll)) -ge "$WATCH_PR_POLL_SECS" ]; then
                pr_poll_pass || true
                last_pr_poll=$now
            fi
        fi
        if [ "$WATCH_ORPHAN_SWEEP_SECS" -gt 0 ] && [ "$WATCHER_AUTOCLOSE" = "1" ]; then
            now=$(date +%s)
            if [ $((now - last_orphan_sweep)) -ge "$WATCH_ORPHAN_SWEEP_SECS" ]; then
                orphan_sweep_pass || true
                last_orphan_sweep=$now
            fi
        fi
        if [ -n "${SIBLING_REPOS:-}" ]; then
            # issue #1168: keep read-only sibling mirrors fresh between provisions.
            # sibling-mirrors.sh is itself rate-limited (SIBLING_REFRESH_SECS) and locked.
            now=$(date +%s)
            if [ $((now - last_sibling_mirror_sweep)) -ge "${SIBLING_REFRESH_SECS:-900}" ]; then
                "$LLM_SWARM_DIR/scripts/sibling-mirrors.sh" ensure >/dev/null 2>&1 || true
                last_sibling_mirror_sweep=$now
            fi
        fi
        if [ "$WATCH_READY_SWEEP_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_ready_sweep)) -ge "$WATCH_READY_SWEEP_SECS" ]; then
                ready_sweep_pass || true
                last_ready_sweep=$now
            fi
        fi
        if [ "$WATCH_STALE_CHECKOUT_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_stale_checkout)) -ge "$WATCH_STALE_CHECKOUT_SECS" ]; then
                stale_checkout_pass || true
                last_stale_checkout=$now
            fi
        fi
        if [ "$WATCH_BG_VIOLATION_SWEEP_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_bg_violation_sweep)) -ge "$WATCH_BG_VIOLATION_SWEEP_SECS" ]; then
                bg_violation_sweep_pass || true
                last_bg_violation_sweep=$now
            fi
        fi
        if [ "$WATCH_TIMEOUT_RETRY_SWEEP_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_timeout_retry_sweep)) -ge "$WATCH_TIMEOUT_RETRY_SWEEP_SECS" ]; then
                timeout_retry_sweep_pass || true
                last_timeout_retry_sweep=$now
            fi
        fi
        if [ "$WATCH_ACTIVITY_POLL_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_activity_poll)) -ge "$WATCH_ACTIVITY_POLL_SECS" ]; then
                activity_poll_pass || true
                last_activity_poll=$now
            fi
        fi
        if [ "$WATCH_OOB_MERGE_ALERT" = "1" ] && [ "$WATCH_OOB_MERGE_SWEEP_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_oob_merge_sweep)) -ge "$WATCH_OOB_MERGE_SWEEP_SECS" ]; then
                oob_merge_alert_pass || true
                last_oob_merge_sweep=$now
            fi
        fi
        if [ "$WATCH_WORKTREE_SWEEP_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_worktree_sweep)) -ge "$WATCH_WORKTREE_SWEEP_SECS" ]; then
                worktree_vanish_sweep_pass || true
                last_worktree_sweep=$now
            fi
        fi
        if [ "$WATCH_PENDING_BRIEF_SWEEP_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_pending_brief_sweep)) -ge "$WATCH_PENDING_BRIEF_SWEEP_SECS" ]; then
                pending_brief_marker_sweep_pass || true
                last_pending_brief_sweep=$now
            fi
        fi
        if [ "$WATCH_PR_STATUS_SWEEP_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_pr_status_sweep)) -ge "$WATCH_PR_STATUS_SWEEP_SECS" ]; then
                pr_status_sweep_pass || true
                last_pr_status_sweep=$now
            fi
        fi
        if [ "$WATCH_STRANDED_BRIEF_SWEEP_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_stranded_brief_sweep)) -ge "$WATCH_STRANDED_BRIEF_SWEEP_SECS" ]; then
                stranded_brief_sweep_pass || true
                last_stranded_brief_sweep=$now
            fi
        fi
        if [ "$WATCH_SIBLING_SWEEP_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_sibling_sweep)) -ge "$WATCH_SIBLING_SWEEP_SECS" ]; then
                watcher_sibling_sweep_pass || true
                last_sibling_sweep=$now
            fi
        fi
        if [ "$WATCH_RUNNER_HEALTH_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_runner_health_sweep)) -ge "$WATCH_RUNNER_HEALTH_SECS" ]; then
                runner_health_sweep_pass || true
                last_runner_health_sweep=$now
            fi
        fi
        if [ "$WATCH_CMINDER_EVENTS_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_cminder_events)) -ge "$WATCH_CMINDER_EVENTS_SECS" ]; then
                cminder_events_pass || true
                last_cminder_events=$now
            fi
        fi
        if [ "$WATCH_SIDELINE_SWEEP_SECS" -gt 0 ]; then
            now=$(date +%s)
            if [ $((now - last_sideline_sweep)) -ge "$WATCH_SIDELINE_SWEEP_SECS" ]; then
                sideline_wake_pass || true
                sideline_idle_pass || true
                last_sideline_sweep=$now
            fi
        fi
    done
}

# run_auto_compact_poll_loop
#
# issue #210: own background process for the coordinator poll-tick
# auto-compact trigger, on its own AUTO_COMPACT_TICK_SECS interval — NOT
# folded into run_watch_timer_loop, for the same reason WORKER_AUTO_COMPACT's
# sweep (run_worker_compact_loop, just below) isn't either: a single
# maybe_auto_compact call can block for minutes (up to
# AUTO_COMPACT_START_TIMEOUT_SECS + AUTO_COMPACT_FINISH_TIMEOUT_SECS +
# AUTO_COMPACT_VERIFY_TIMEOUT_SECS ≈ 345s by default) waiting out a real
# compaction. Sharing run_watch_timer_loop would stall status_poll_pass's 2s
# done-detection and the WATCH_PR_POLL_SECS reap backstop for that entire
# duration on every tick a compaction actually fires — the exact regression
# run_worker_compact_loop's header comment already documents avoiding for
# the per-worker case.
run_auto_compact_poll_loop() {
    while true; do
        sleep "$AUTO_COMPACT_TICK_SECS"
        watch_pause_full "$PROJECT_DIR/.swarm" && continue   # issue #457
        auto_compact_poll_pass || true
    done
}

# run_stall_wake_loop
#
# issue #366 Part A: own background process, own STALL_WAKE_SECS interval —
# same blocking-duration reasoning as run_auto_compact_poll_loop's header
# comment above (a single stall_wake_pass call can go all the way through
# llm-start.sh's flock'd injection path, which run_watch_timer_loop's other
# passes can't afford to wait behind). Only started when STALL_WAKE_SECS>0
# — see the loop-startup section near the bottom of this script.
run_stall_wake_loop() {
    while true; do
        sleep "$STALL_WAKE_SECS"
        stall_wake_pass || true
    done
}

# run_worker_compact_loop
#
# Own background process for the worker auto-compact sweep (issue #226),
# separate from run_watch_timer_loop for the blocking-duration reason
# documented on that function above. A plain fixed-interval loop (not the
# "gate inside a tighter loop" shape run_watch_timer_loop uses for
# WATCH_PR_POLL_SECS) since this loop has exactly one job — there's no
# faster-cadence sibling pass it needs to interleave with.
run_worker_compact_loop() {
    while true; do
        sleep "$WORKER_COMPACT_SCAN_SECS"
        watch_pause_full "$PROJECT_DIR/.swarm" && continue   # issue #457
        worker_compact_pass || true
    done
}

# --- Auto-compact (before wake) ---------------------------------------------
#
# mtime_epoch is defined above, near pr_predates_worktree (issue #185) —
# probe_ctx_used below reuses it for the auto-compact probe's staleness
# check.

# coordinator_pane_state
#
# Echoes "absent" (no session, or no coordinator window), "shell" (pane's
# foreground process is a bare shell — claude already exited, nothing to
# compact), or "cli" (a CLI process, e.g. claude, is the foreground
# command — compaction may be possible, subject to coordinator_pane_busy).
# Mirrors llm-start.sh's coordinator_idle detection (pane_current_command).
coordinator_pane_state() {
    tmux has-session -t "$SESSION_NAME" 2>/dev/null || { echo absent; return; }
    tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null | grep -x 'coordinator' >/dev/null || { echo absent; return; }
    local pane_cmd
    # Explicit pane .0 = the Claude session (#785); a viewer that has been
    # renumbered to 0 (session pane closed by hand) is not a session.
    coord_pane_is_viewer "$SESSION_NAME:coordinator.0" && { echo absent; return; }
    pane_cmd="$(tmux display-message -p -t "$SESSION_NAME:coordinator.0" -F '#{pane_current_command}' 2>/dev/null)" || pane_cmd=""
    case "$pane_cmd" in
        bash|zsh|sh|fish|"") echo shell ;;
        *)                   echo cli ;;
    esac
}

# coordinator_pane_busy
#
# True (rc 0) if the coordinator pane's currently rendered content matches
# AUTO_COMPACT_BUSY_PATTERN — i.e. claude is mid-turn (or sitting at an
# exit-confirmation prompt) rather than idle at its input box.
# pane_current_command can't tell these apart (claude is the foreground
# command in both states), so this greps the actual screen content
# instead — same technique check-stuck-workers.sh's detect_state() uses to
# classify worker panes, applied here to the coordinator's own pane.
# ANSI-stripped and LC_ALL=C for the same reason documented there: raw
# escape sequences and the Unicode spinner glyphs (✻/✶) can otherwise trip
# bash's here-string handling under a UTF-8 locale.
coordinator_pane_busy() {
    coord_pane_is_viewer "$SESSION_NAME:coordinator.0" && return 1   # viewer is never "busy" (#785)
    # Visible rows plus, in a short pane, recent scrollback (#785 review).
    coord_pane_busy_match "$SESSION_NAME:coordinator.0" "$AUTO_COMPACT_BUSY_PATTERN"
}

# coordinator_pane_busy_visible
#
# Like coordinator_pane_busy but visible rows only, never scrollback. For the
# "did the compaction START" wait: a stale marker in scrollback must not read
# as a started compaction (#785 review).
coordinator_pane_busy_visible() {
    coord_pane_is_viewer "$SESSION_NAME:coordinator.0" && return 1
    coord_pane_busy_visible "$SESSION_NAME:coordinator.0" "$AUTO_COMPACT_BUSY_PATTERN"
}

# probe_ctx_used
#
# Echoes the coordinator's last-reported used-token count and returns 0,
# or returns 1 with no output, when the probe file (written by
# scripts/statusline-with-context.sh, when installed as the coordinator's
# statusLine) is missing, stale (mtime older than
# AUTO_COMPACT_PROBE_MAX_AGE_SECS — the coordinator may not actually be
# rendering right now, e.g. pane not visible), or doesn't parse to a plain
# integer. Fails closed throughout: no probe file (feature not set up) is
# indistinguishable here from "can't tell," and both correctly skip
# auto-compact rather than guess. jq paths mirror the statusline script's
# own ctx_used extraction — the probe file IS that script's raw stdin
# payload, so the same field-path fallbacks apply.
probe_ctx_used() {
    [ "$HAVE_JQ" = "1" ] || return 1
    [ -r "$AUTO_COMPACT_PROBE" ] || return 1
    local mtime now
    mtime=$(mtime_epoch "$AUTO_COMPACT_PROBE") || return 1
    [ -n "$mtime" ] || return 1
    now=$(date +%s)
    [ $((now - mtime)) -le "$AUTO_COMPACT_PROBE_MAX_AGE_SECS" ] || return 1

    local used
    used=$(jq -r '
        .context_window.total_input_tokens //
        .context_window.used_tokens //
        .context.input_tokens //
        .context.used //
        .usage.input_tokens //
        empty
    ' "$AUTO_COMPACT_PROBE" 2>/dev/null) || true
    [[ "$used" =~ ^[0-9]+$ ]] || return 1
    echo "$used"
}

# probe_ctx_window
#
# Sibling of probe_ctx_used() above, reading the SAME probe file for the
# DENOMINATOR instead of the numerator — the coordinator model's own
# context-window size, used by coordinator_compact_effective_threshold() to
# scale the compact trigger (issue #273, mirroring worker_pane_ctx_window()
# from issue #259). Echoes the parsed window size and returns 0, or returns
# 1 with no output, on the same failure modes as probe_ctx_used() (missing/
# stale/unreadable probe, or nothing parseable at any of the jq paths below
# — the "?" JSON-schema-mismatch fallback). jq paths mirror
# statusline-with-context.sh's own ctx_total extraction, since the probe
# file IS that script's raw stdin payload.
probe_ctx_window() {
    [ "$HAVE_JQ" = "1" ] || return 1
    [ -r "$AUTO_COMPACT_PROBE" ] || return 1
    local mtime now
    mtime=$(mtime_epoch "$AUTO_COMPACT_PROBE") || return 1
    [ -n "$mtime" ] || return 1
    now=$(date +%s)
    [ $((now - mtime)) -le "$AUTO_COMPACT_PROBE_MAX_AGE_SECS" ] || return 1

    local window
    window=$(jq -r '
        .context_window.context_window_size //
        .context_window.total //
        .context.window_size //
        .context.total //
        .model_context_window //
        empty
    ' "$AUTO_COMPACT_PROBE" 2>/dev/null) || true
    [[ "$window" =~ ^[0-9]+$ ]] || return 1
    echo "$window"
}

# coordinator_compact_effective_threshold
#
# Echoes the coordinator's effective compact threshold (always succeeds —
# pure arithmetic over AUTO_COMPACT_* env vars plus whatever
# probe_ctx_window() could parse, never a probe/jq failure mode of its own).
# = min(AUTO_COMPACT_PCT% of the parsed context window,
# AUTO_COMPACT_THRESHOLD_CAP_TOKENS); falls back to the flat
# AUTO_COMPACT_THRESHOLD_TOKENS when the window denominator isn't parseable
# (no fresh probe, or a schema mismatch none of probe_ctx_window()'s jq
# paths match) — same fail-open contract as every other probe-parsing
# helper in this file. Mirrors worker_compact_effective_threshold() (issue
# #259) minus the wrap-up gap, which has no coordinator-side equivalent —
# see issue #273.
coordinator_compact_effective_threshold() {
    local window base
    if window="$(probe_ctx_window)" && [ -n "$window" ]; then
        base=$(( window * AUTO_COMPACT_PCT / 100 ))
        [ "$base" -gt "$AUTO_COMPACT_THRESHOLD_CAP_TOKENS" ] && base="$AUTO_COMPACT_THRESHOLD_CAP_TOKENS"
    else
        base="$AUTO_COMPACT_THRESHOLD_TOKENS"
    fi
    echo "$base"
}

# compact_composer_marker_line <tmux-target>
#
# (issue #874) Echoes the text of the composer's prompt-marker line (one that
# starts with ❯ or >) of <target>'s pane, ANSI-stripped, dim text dropped,
# trimmed. Unlike compact_last_pane_line this survives an open slash-command
# autocomplete menu.
#
# Which marker line is "the composer" is decided by position, NOT by what the
# text looks like. Live capture (Claude Code, 2026-11-11, `/comp` typed): the
# menu's HIGHLIGHTED row is itself drawn `❯ /compact  <description>`, with the
# description in plain grey (ESC[38;5;..m, not ESC[2m), so neither "has a ❯"
# nor "dim text stripped" tells it from the input line. The input line is the
# one inside the box: directly below a horizontal-rule line (─────, or ╭──╮ in
# the boxed layout) with a closing rule somewhere after it. A menu row below
# the box follows the bottom rule but never has a closing rule after it, and a
# menu row above the box is not directly under a rule. When several boxes are
# visible the last one wins; with no complete box on screen (unbordered
# layouts, or the test fixtures) it falls back to the last marker line.
compact_composer_marker_line() {
    local target="$1" content
    content="$(tmux capture-pane -e -t "$target" -p 2>/dev/null)" || { echo ""; return 1; }
    printf '%s\n' "$content" \
        | LC_ALL=C sed 's/\x1b\[2m[^\x1b]*//g' \
        | LC_ALL=C sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b\][^\x07]*\x07//g; s/\x1b[()][AB012]//g; s/\r/\n/g; s/\xc2\xa0/ /g' \
        | LC_ALL=C awk '
            /^[ \t]*(╭|╰)?──────/ { if (pend != "") { boxed = pend; pend = "" } prevrule = 1; next }
            /^[ \t]*(│)?[ \t]*(❯|>)/ {
                last = $0
                if (prevrule && pend == "") pend = $0
                prevrule = 0
                next
            }
            /^[ \t]*$/ { next }
            { prevrule = 0 }
            END { if (boxed != "") print boxed; else if (last != "") print last }' \
        | sed -e 's/^[[:space:]]*\(│\)\{0,1\}[[:space:]]*\(❯\|>\)[[:space:]]*//' -e 's/[[:space:]]*│[[:space:]]*$//' -e 's/[[:space:]]*$//' | tail -1 || true
}


# compact_confirm_submitted <tmux-target> <busy-pattern> <pasted-text>
#
# (issue #290) Best-effort check that an injected <pasted-text> + Enter
# actually submitted, rather than being consumed by the CLI's slash-command
# autocomplete menu (see maybe_auto_compact/maybe_worker_compact's
# injection comment for the race this guards). True (rc 0, "confirmed
# submitted") if the pane already matches <busy-pattern> (a turn/compaction
# started) OR the composer's last rendered line no longer starts with
# <pasted-text>. False (rc 1) only when that exact text is still sitting
# there un-submitted — the caller resends Enter once in that case.
compact_confirm_submitted() {
    local target="$1" busy_pattern="$2" pasted="$3" last
    tmux capture-pane -t "$target" -p >/dev/null 2>&1 || return 1
    coord_pane_busy_visible "$target" "$busy_pattern" && return 0
    last="$(compact_last_pane_line "$target")" || true
    case "$last" in
        "$pasted"*) return 1 ;;
        *) return 0 ;;
    esac
}

# compact_replay_detected <tmux-target>
#
# (issue #292) True (rc 0) if <target>'s pane's LAST rendered line (via
# compact_last_pane_line, not a whole-pane grep) matches COMPACT_REPLAY_
# PATTERN — the CLI's post-compact continuation replaying the prompt that
# triggered the compaction, when that prompt was itself "/compact" (see this
# file's COMPACT_REPLAY_PATTERN header comment for the transcript-verified
# forensics). Deliberately scoped to the last line rather than the whole
# visible pane (self-review finding on this function's first version): a
# whole-pane grep would still match long after the replay text scrolled to
# a non-terminal line — including, on THIS repo specifically, a worker pane
# that's simply viewing/editing this file or its tests, both of which
# contain the literal string "Not enough messages to compact." as plain
# source text, nowhere near an actual compaction. Scoping to the last line
# matches the real incident's actual shape (it WAS the last thing printed)
# while self-healing the moment anything else renders below it (a new turn,
# a statusline refresh, an idle prompt redraw) — the same trade-off
# compact_composer_clear already makes for the same reason.
compact_replay_detected() {
    local target="$1" last
    last="$(compact_last_pane_line "$target")" || true
    printf '%s\n' "$last" | LC_ALL=C grep -qE "$COMPACT_REPLAY_PATTERN"
}

# compact_retract_queued <tmux-target> <event-prefix> <extra-log-fields> [busy-pattern]
#
# (issue #265) Best-effort retraction of an injected "/compact" that a
# phase=start timeout suggests never actually started — most likely because
# it landed queued behind an already-in-flight turn that AUTO_COMPACT_BUSY_
# PATTERN/WORKER_COMPACT_BUSY_PATTERN failed to recognize as busy (a
# detection blind spot; issue #266 was one such regression, issue #290's
# autocomplete-menu race was another — see COMPACT_SUBMIT_SETTLE_SECS — and
# this is the safety net for any future one). Left alone, that queued
# "/compact" fires whenever the real in-flight turn eventually ends — often
# minutes later, well after the reasoning that justified compacting has
# gone stale, and sometimes stacking with a second stale injection from the
# very next sweep (the originally reported symptom).
#
# issue #290/#274: if <busy-pattern> is given and STILL matches the pane at
# retraction time, this is a no-op — logs "<event-prefix>.retract_skip" and
# returns without sending a single keystroke. A phase=start timeout can be
# a FALSE positive (e.g. a compaction that's genuinely running but whose
# busy anchor some future regression misses, the same shape as #274's
# incident this file's AUTO_COMPACT_BUSY_PATTERN header comment describes),
# and Escape/Backspace must never fire into a pane that's actually busy.
#
# Otherwise sends a single Escape — per issue #265, BELIEVED (not
# independently verified against a live pane) to clear a QUEUED follow-up
# message without touching an in-flight turn. Take that belief with a grain
# of salt: this same file's AUTO_COMPACT_BUSY_PATTERN/WORKER_COMPACT_BUSY_
# PATTERN header comments document a persistent "(esc to interrupt)" hint
# shown for the ENTIRE duration of any in-flight turn — i.e. Escape is
# ALSO documented, elsewhere in this very file, as the interrupt key for a
# turn with nothing queued behind it. Whether a genuinely queued follow-up
# changes that (cancel-the-queue-first, common in chat TUIs) or Escape just
# interrupts regardless is exactly the "re-verify against a live pane"
# uncertainty a self-review flagged on this function's first version. This
# is why this function must NEVER send Ctrl-C or anything else definitely
# more destructive than Escape, and why the retraction's actual effect is
# never assumed either way — only re-capture-and-log decides the verdict.
# COMPACT_RETRACT_BACKSPACES keystrokes follow as cleanup for any stray
# composer text Escape didn't reach — issue #290 settled EMPIRICALLY (via
# the observed "/compa" ghost, a 6-char leftover after only 3 backspaces
# against a 9-char "/compact " composer) that Escape does NOT clear the
# composer on its own; see that var's header comment for why the default
# moved from 3 to 12.
#
# Then re-captures the pane and requires BOTH: COMPACT_QUEUED_MARKER_PATTERN
# gone, AND compact_composer_clear true (issue #290 — the marker-only check
# used by #265/#272 could never have caught a partial-clear ghost, which is
# how "coord.compact.retracted" got logged four times on 2026-08-16 against
# panes that still visibly held "/compa"). Logs "<event-prefix>.retracted"
# (both hold) or "<event-prefix>.retract_failed" (either doesn't)
# accordingly. Fails open like everything else in this file: a tmux error
# along the way just leaves the re-capture to decide the verdict.
compact_retract_queued() {
    local target="$1" prefix="$2" extra="$3" busy_pattern="${4:-}"

    if [ -n "$busy_pattern" ]; then
        if coord_pane_busy_match "$target" "$busy_pattern"; then
            # issue #790: with the viewer on, the busy read includes scrollback,
            # and our own pasted "/compact" changes the pane text, so a
            # swallowed Enter reads busy here and used to leave the text in the
            # composer (later read as an operator draft, deferring every wake).
            # If the composer's last line is exactly our "/compact", clear it
            # with Backspace ONLY -- never Escape, which could interrupt a real
            # turn. Known limit: an operator draft that is literally "/compact"
            # typed during a turn would be cleared too.
            # issue #874: an open slash-command menu makes a menu row the last
            # line, so also look the composer up by its prompt marker.
            local last mlast
            last="$(compact_last_pane_line "$target")" || true
            mlast="$(compact_composer_marker_line "$target")" || true
            if printf '%s\n%s\n' "$last" "$mlast" | LC_ALL=C grep -qE '^/compact[[:space:]]*$'; then
                local j
                for ((j = 0; j < COMPACT_RETRACT_BACKSPACES; j++)); do
                    tmux send-keys -t "$target" BSpace 2>/dev/null || true
                done
                sleep 1
                # Same two-part success test as the normal path below: the
                # queued-input marker must be gone too, not just the composer.
                local bclean
                bclean="$(tmux capture-pane -t "$target" -p 2>/dev/null | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b\][^\x07]*\x07//g; s/\x1b[()][AB012]//g; s/\r/\n/g')" || bclean=""
                if ! LC_ALL=C grep -qE "$COMPACT_QUEUED_MARKER_PATTERN" <<<"$bclean" \
                    && compact_composer_clear "$target"; then
                    log_event "${prefix}.retracted" "mode=backspace_only $extra"
                    return 0
                fi
                log_event "${prefix}.retract_failed" "mode=backspace_only $extra"
                return 1
            fi
            log_event "${prefix}.retract_skip" "reason=busy $extra"
            return 0
        fi
    fi

    tmux send-keys -t "$target" Escape 2>/dev/null || true
    sleep 1
    local i
    for ((i = 0; i < COMPACT_RETRACT_BACKSPACES; i++)); do
        tmux send-keys -t "$target" BSpace 2>/dev/null || true
    done
    sleep 1

    local content clean
    content="$(tmux capture-pane -t "$target" -p 2>/dev/null)" || content=""
    clean="$(printf '%s\n' "$content" | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b\][^\x07]*\x07//g; s/\x1b[()][AB012]//g; s/\r/\n/g')"
    if printf '%s\n' "$clean" | LC_ALL=C grep -qE "$COMPACT_QUEUED_MARKER_PATTERN"; then
        log_event "${prefix}.retract_failed" "$extra"
        return 1
    fi
    if ! compact_composer_clear "$target"; then
        log_event "${prefix}.retract_failed" "$extra"
        return 1
    fi
    log_event "${prefix}.retracted" "$extra"
    return 0
}

# maybe_auto_compact [trigger]
#
# Called from two places (issue #210): on_outcome, right before waking the
# coordinator (after the debounce check has already passed — i.e. we're
# committed to waking) — trigger=wake (the default, so pre-#210 call sites
# and the test fixture's bare `maybe_auto_compact` are unchanged); and
# auto_compact_poll_pass, on its own AUTO_COMPACT_TICK_SECS timer — trigger=
# poll. `trigger` is recorded on every coord.compact* event this logs (see
# EVENTS LOG in the header) but otherwise doesn't change this function's
# logic at all — the wake path's behavior is identical to before #210.
# If AUTO_COMPACT is enabled, the coordinator pane holds a live and
# currently-idle CLI session, and its last-probed context usage is at/above
# the effective threshold (coordinator_compact_effective_threshold(), issue
# #273 — scaled to the coordinator's own context window, falling back to
# the flat AUTO_COMPACT_THRESHOLD_TOKENS when that can't be parsed),
# injects a real `/compact` via
# the same load-buffer + paste-buffer + send-keys-Enter mechanism
# llm-start.sh's live-REPL reprompt path uses (Enter actually submits it —
# this is not just populating the input box), then blocks in a poll loop
# until the busy indicator confirms compaction started and later cleared.
#
# Fails open at every step: a missing precondition, a stale/absent probe,
# or either timeout just returns 0 and falls through to the normal wake —
# this is strictly an optimization on top of that wake, never a gate on
# it. ONE deliberate exception (issue #296, AUTO_COMPACT_REQUIRE_WINDOW):
# when `used` parses but the window denominator doesn't — a real, reachable
# probe shape, since probe_ctx_used()/probe_ctx_window() try different jq
# field paths against the same payload — this now fails CLOSED instead
# (coord.compact.skip reason=no_window_for_floor), and will keep doing so
# on every subsequent attempt for as long as that probe shape persists:
# auto-compact effectively goes dark for the session rather than silently
# trusting the flat AUTO_COMPACT_THRESHOLD_TOKENS fallback against an
# unknown true window size (see that knob's header comment for the
# incident this trades off against). The wake itself is NEVER gated by
# this — only the compaction attempt is skipped, same as any other
# coord.compact.skip reason. Set AUTO_COMPACT_REQUIRE_WINDOW=0 to restore
# the old fail-open behavior for a probe shape that's known to trigger
# this in your environment.
#
# Blocking here (a real compaction run is commonly a minute or more)
# is consistent with the rest of on_outcome, which is already a
# synchronous, one-outcome-at-a-time call chain. The poll-tick caller
# blocks the SAME way — it runs from its own dedicated background process
# (see run_auto_compact_poll_loop), separate from both the wake path and
# run_watch_timer_loop, so blocking there for a minute+ never delays a
# coordinator wake or the status/PR-poll timer loop's own ticks.
maybe_auto_compact() {
    local trigger="${1:-wake}"
    [ "$AUTO_COMPACT" = "1" ] || return 0
    # COORD_MODE=split (#765, #767): nothing types into the coordinator pane
    # but the operator, so the watcher never injects /compact into it.
    if coord_split_active; then
        log_skip coord.compact.skip "$trigger" "reason=split_mode trigger=$trigger"
        return 0
    fi

    # issue #210: this function is now reachable from two separate
    # processes — the wake path (on_outcome, in the main watcher process)
    # and the poll-tick path (auto_compact_poll_pass, in
    # run_auto_compact_poll_loop's own dedicated process) — that can fire
    # within milliseconds of each other. Without serialization, both could
    # pass the coordinator_pane_busy check while the pane is still idle,
    # then both hit the SAME tmux buffer (llm-coord-autocompact) below,
    # corrupting what actually lands in the live user-facing session. flock
    # the whole busy-check-through-injection critical section in a subshell
    # so only one caller is ever "in flight" at a time; the subshell scopes
    # the lock release to fd 9 closing on any exit path, without threading
    # cleanup through every early return below. On contention — a narrow
    # window, only when a wake and a poll tick land back to back — skip and
    # let the loser's own next trigger (wake or poll) retry, same as every
    # other precondition here (pane_busy, no_fresh_probe, ...).
    (
        flock -n 9 || { log_event coord.compact.skip "reason=locked trigger=$trigger"; exit 0; }

        local state
        state="$(coordinator_pane_state)" || state="absent"
        [ "$state" = "cli" ] || exit 0   # no live session to compact

        if coordinator_pane_busy; then
            log_skip coord.compact.skip "$trigger" "reason=pane_busy trigger=$trigger"
            exit 0   # don't race a live turn — see docs/tmux-as-channel.md on send-keys races
        fi

        local used
        used="$(probe_ctx_used)" || {
            log_skip coord.compact.skip "$trigger" "reason=no_fresh_probe trigger=$trigger"
            exit 0
        }

        # issue #273: scale the trigger to the coordinator's own context
        # window instead of the flat AUTO_COMPACT_THRESHOLD_TOKENS — see
        # coordinator_compact_effective_threshold().
        local threshold
        threshold="$(coordinator_compact_effective_threshold)"

        [ "$used" -ge "$threshold" ] || exit 0   # under threshold — the common case

        # issue #296: refuse to inject via the flat-fallback threshold when
        # the coordinator's window size can't be confirmed at all —
        # probe_ctx_window() here is the SAME helper
        # coordinator_compact_effective_threshold() already called above, so
        # this only ever fires when that threshold computation ALSO had to
        # fall back to the flat AUTO_COMPACT_THRESHOLD_TOKENS default rather
        # than a properly scaled/capped one (e.g. a probe schema mismatch,
        # or a daemon running code predating issue #273's window scaling) —
        # see AUTO_COMPACT_REQUIRE_WINDOW's header comment for the incident
        # this closes, and for why this deliberately does NOT re-check the
        # computed threshold's percentage-of-window when the window WAS
        # parsed (an earlier version of this guard did exactly that, and
        # code review caught that it fights AUTO_COMPACT_PCT/
        # _CAP_TOKENS's own intentional scaling for large windows).
        # AUTO_COMPACT_REQUIRE_WINDOW=0 disables this check — same "0
        # disables" convention as AUTO_COMPACT_TICK_SECS/WATCH_PR_POLL_SECS
        # elsewhere in this file — restoring the pre-#296 behavior of
        # trusting the flat fallback verbatim.
        if [ "$AUTO_COMPACT_REQUIRE_WINDOW" = "1" ] && ! probe_ctx_window >/dev/null 2>&1; then
            log_skip coord.compact.skip "$trigger" "reason=no_window_for_floor trigger=$trigger"
            exit 0
        fi

        echo "[$(date +%T)] coordinator context at ${used} tokens (>= ${threshold}) — compacting before wake..."
        log_event coord.compact "used=$used threshold=$threshold trigger=$trigger"

        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would inject /compact into $SESSION_NAME:coordinator and wait for it to finish"
            exit 0
        fi

        # Reference point for the post-compaction verification below: captured
        # BEFORE injection so we can later tell "the probe genuinely re-rendered
        # with fresh data" from "the statusline just hasn't refreshed yet" —
        # only the former is meaningful evidence either way.
        local probe_mtime_before
        probe_mtime_before=$(mtime_epoch "$AUTO_COMPACT_PROBE" 2>/dev/null) || probe_mtime_before=0
        [ -n "$probe_mtime_before" ] || probe_mtime_before=0

        # Every step below is best-effort — a transient tmux failure here must
        # degrade to "compaction never visibly started" (caught by the start-
        # timeout below) rather than take the whole daemon down via set -e.
        #
        # Deliberately NO trailing newline in the pasted buffer (unlike
        # llm-start.sh's own reprompt path, which pastes an arbitrary multi-line
        # prompt where a trailing newline is harmless either way): "/compact" is
        # a single slash command, and pasting it with an embedded newline plus a
        # separate trailing Enter leaves it ambiguous whether the CLI's input
        # buffer sees "/compact" (trimmed) or "/compact\n" at submit time.
        # Pasting the bare text with no newline at all, then a genuinely
        # separate Enter keystroke, removes that ambiguity outright.
        local tmp_compact
        tmp_compact=$(mktemp) || { log_event coord.compact.skip "reason=mktemp_failed trigger=$trigger"; exit 0; }
        printf '/compact' > "$tmp_compact" 2>/dev/null || true
        tmux load-buffer -b llm-coord-autocompact "$tmp_compact" 2>/dev/null || true
        tmux paste-buffer -b llm-coord-autocompact -t "$SESSION_NAME:coordinator.0" -d 2>/dev/null || true
        rm -f "$tmp_compact" 2>/dev/null || true

        # issue #290: pasting text that starts with "/" opens the CLI's
        # slash-command autocomplete menu. Sending Enter immediately (as
        # this code used to do, with no delay at all) is reliably consumed
        # by that menu — accepting the completion, which leaves
        # "/compact " with a trailing space sitting in the composer —
        # instead of submitting. Runtime-log evidence: nearly every
        # injection across every project logged a phase=start timeout, and
        # only 2 ever reached coord.compact.done. Give the menu
        # COMPACT_SUBMIT_SETTLE_SECS to settle (it auto-resolves once the
        # typed text is an exact, unambiguous command match) before
        # pressing Enter, then re-capture and CONFIRM the Enter actually
        # submitted — never just assume it did — retrying it once if not,
        # before falling through to the start-wait loop below (which still
        # owns the authoritative timeout either way).
        sleep "$COMPACT_SUBMIT_SETTLE_SECS"
        tmux send-keys -t "$SESSION_NAME:coordinator.0" Enter 2>/dev/null || true
        sleep "$COMPACT_SUBMIT_SETTLE_SECS"
        if ! compact_confirm_submitted "$SESSION_NAME:coordinator.0" "$AUTO_COMPACT_BUSY_PATTERN" "/compact"; then
            log_event coord.compact.resubmit "trigger=$trigger"
            tmux send-keys -t "$SESSION_NAME:coordinator.0" Enter 2>/dev/null || true
        fi

        # Wait for compaction to actually start (busy indicator appears) —
        # confirms the CLI picked up the input. If it never appears within
        # the timeout, something's off (race, rejected input, wrong pane
        # state); log it and fall through rather than block further.
        local waited=0
        while ! coordinator_pane_busy_visible; do
            sleep "$AUTO_COMPACT_POLL_SECS"
            waited=$((waited + AUTO_COMPACT_POLL_SECS))
            if [ "$waited" -ge "$AUTO_COMPACT_START_TIMEOUT_SECS" ]; then
                log_event coord.compact.timeout "phase=start waited=${waited}s trigger=$trigger"
                # issue #292: an already-empty composer at this checkpoint means
                # there is nothing queued left to retract — a genuine non-submit
                # always leaves ghost/un-cleared composer text here (see
                # COMPACT_RETRACT_BACKSPACES's header comment). The likelier
                # explanation, transcript-verified, is that the injected
                # /compact was delivered to the model as a plain chat message
                # rather than executed as a slash command — see this file's
                # COMPACT_REPLAY_PATTERN header comment for the full forensics.
                if compact_composer_clear "$SESSION_NAME:coordinator.0"; then
                    log_event coord.compact.delivered_as_text "trigger=$trigger"
                else
                    compact_retract_queued "$SESSION_NAME:coordinator.0" coord.compact "trigger=$trigger" "$AUTO_COMPACT_BUSY_PATTERN" || true
                fi
                exit 0
            fi
        done

        # Now wait for it to finish (busy indicator clears).
        waited=0
        while coordinator_pane_busy; do
            sleep "$AUTO_COMPACT_POLL_SECS"
            waited=$((waited + AUTO_COMPACT_POLL_SECS))
            if [ "$waited" -ge "$AUTO_COMPACT_FINISH_TIMEOUT_SECS" ]; then
                log_event coord.compact.timeout "phase=finish waited=${waited}s trigger=$trigger"
                exit 0
            fi
        done

        echo "[$(date +%T)] compaction done (${waited}s) — proceeding with wake"
        log_event coord.compact.done "waited=${waited}s trigger=$trigger"

        # Whether a pasted "/compact" is actually recognized as the slash
        # command (vs. submitted as a plain chat message) isn't something this
        # script can verify short of a live session — the busy indicator
        # appears and clears identically either way, since both cases are just
        # "claude processing a turn". If it silently landed as a chat message,
        # context grows instead of shrinking, and since it'd still be over
        # threshold, this would otherwise repeat on every subsequent wake with
        # no visible symptom.
        #
        # Poll for the probe's mtime to actually advance past
        # probe_mtime_before, rather than trusting a fixed sleep — the
        # statusline's render cadence isn't guaranteed to land within any fixed
        # window, and checking a probe that hasn't been rewritten yet would
        # just re-read the pre-compaction value and misreport a working
        # compaction as ineffective. If it never refreshes within
        # AUTO_COMPACT_VERIFY_TIMEOUT_SECS, this is inconclusive (not a
        # failure) — logged as verify_skip, not ineffective.
        #
        # issue #292: also watch for the CLI's own post-compact continuation
        # replaying this same /compact prompt (transcript-verified — see
        # COMPACT_REPLAY_PATTERN's header comment) — a harmless, immediate
        # "Not enough messages to compact." rejection that has nothing to do
        # with whether THIS compaction worked. If seen, skip the ineffective
        # check entirely rather than risk a misread while that text is still
        # on screen. issue #292 self-review: a detected replay is only
        # trusted when the finish-phase "waited" above cleared COMPACT_
        # REPLAY_MIN_REAL_SECS — otherwise the injected /compact may simply
        # have been rejected OUTRIGHT (identical pane text, identical brief
        # busy-then-idle shape) and never compacted anything at all; see
        # COMPACT_REPLAY_MIN_REAL_SECS's header comment.
        local verify_waited=0 probe_mtime_after used_after="" replayed=0
        while [ "$verify_waited" -lt "$AUTO_COMPACT_VERIFY_TIMEOUT_SECS" ]; do
            sleep "$AUTO_COMPACT_POLL_SECS"
            verify_waited=$((verify_waited + AUTO_COMPACT_POLL_SECS))
            if compact_replay_detected "$SESSION_NAME:coordinator.0"; then
                replayed=1
            fi
            probe_mtime_after=$(mtime_epoch "$AUTO_COMPACT_PROBE" 2>/dev/null) || probe_mtime_after=0
            [ -n "$probe_mtime_after" ] || probe_mtime_after=0
            if [ "$probe_mtime_after" -gt "$probe_mtime_before" ]; then
                used_after="$(probe_ctx_used)" || used_after=""
                break
            fi
        done

        if [ "$replayed" = "1" ] && [ "$waited" -ge "$COMPACT_REPLAY_MIN_REAL_SECS" ]; then
            log_event coord.compact.replayed "before=$used trigger=$trigger"
        elif [ -z "$used_after" ]; then
            log_event coord.compact.verify_skip "reason=probe_not_refreshed waited=${verify_waited}s trigger=$trigger"
        elif [ "$used_after" -ge "$used" ]; then
            echo "[$(date +%T)] WARNING: context did not drop after /compact (before=$used after=$used_after) — the injected command may not have been recognized as a slash command; investigate before this repeats every wake"
            log_event coord.compact.ineffective "before=$used after=$used_after trigger=$trigger"
        fi
    ) 9>"$AUTO_COMPACT_LOCK"
}

# LAST_AUTO_COMPACT_POLL_TRIGGER (issue #210)
#
# Cooldown timestamp for auto_compact_poll_pass below, in epoch seconds; 0
# means "no compact attempted yet this run." Deliberately a plain global,
# not a file: it's only ever read/written from run_auto_compact_poll_loop's
# own background process (the only caller of auto_compact_poll_pass), so a
# same-process global is sufficient — no cross-process sharing needed the
# way, say, ORPHAN_PR_LOGGED's declare -A doesn't need to be (also
# process-local for the same reason). Resets to 0 on watcher restart, same
# as every other timer-loop cooldown/dedup state in this file.
LAST_AUTO_COMPACT_POLL_TRIGGER=0

# auto_compact_poll_pass
#
# issue #210: periodic poll-tick trigger for maybe_auto_compact, called from
# run_auto_compact_poll_loop's own dedicated background process on its own
# AUTO_COMPACT_TICK_SECS cadence. Exists because the wake-path trigger
# (on_outcome -> maybe_auto_compact, above)
# only ever runs right before a coord.wake — during a long purely
# interactive stretch (the human driving the coordinator directly, no
# worker ever finishing), on_outcome never fires, so a coordinator can grow
# unbounded past AUTO_COMPACT_THRESHOLD_TOKENS with nothing to catch it.
# This tick is that catch.
#
# Cooldown-gated (AUTO_COMPACT_COOLDOWN_SECS) so a probe that hasn't
# refreshed yet right after a compact doesn't read as still-over-threshold
# on the very next tick and re-inject /compact into a pane that's simply
# waiting for its statusline to catch up — see LAST_AUTO_COMPACT_POLL_
# TRIGGER above. The wake-path trigger has no equivalent cooldown, by
# design: wake events are already rate-limited by DEBOUNCE_SECS and only
# ever happen when a worker actually finishes, so adding one there would
# only add a way for it to (incorrectly) skip a legitimate wake-time
# compact — see maybe_auto_compact's header comment: "wake-path behavior
# unchanged" is a hard requirement of issue #210, not just a nice-to-have.
#
# Detects whether THIS call actually attempted a compaction (rather than
# skipping under threshold, which needs no cooldown) by checking whether it
# added a bare "coord.compact " line to events.log — log_event's category
# field is fixed-width-padded (see format_event_line's comment on the same
# distinction), so "coord.compact " (with the trailing space) matches only
# the literal injection event, never coord.compact.skip/.timeout/.done/
# .ineffective/.verify_skip (all of which have a "." immediately after
# "compact", not a space). A bare coord.compact line is written the moment
# a compaction is ATTEMPTED (threshold exceeded, pane idle) — before the
# blocking wait for it to start/finish/verify — so this correctly starts
# the cooldown whether the attempt goes on to finish cleanly or turns out
# coord.compact.ineffective; either way, re-firing immediately would be
# thrash, not progress.
#
# The grep also requires "trigger=poll" specifically, not just a bare
# coord.compact line — maybe_auto_compact's own flock (issue #210) keeps a
# concurrent wake-triggered attempt from running WHILE this call holds the
# lock, but a wake can still log its own "trigger=wake" coord.compact line
# in the tiny unlocked gap between maybe_auto_compact returning above and
# the "after" line count being read below. Scoping the grep to this call's
# own trigger avoids the cooldown being armed by someone else's compact.
auto_compact_poll_pass() {
    [ "$AUTO_COMPACT" = "1" ] || return 0

    local now
    now=$(date +%s)
    if [ "$LAST_AUTO_COMPACT_POLL_TRIGGER" -gt 0 ] \
        && [ $((now - LAST_AUTO_COMPACT_POLL_TRIGGER)) -lt "$AUTO_COMPACT_COOLDOWN_SECS" ]; then
        log_skip coord.compact.skip poll "reason=cooldown trigger=poll"
        return 0
    fi

    local before after
    before=$(wc -l < "$EVENTS_LOG" 2>/dev/null || echo 0)
    maybe_auto_compact poll
    after=$(wc -l < "$EVENTS_LOG" 2>/dev/null || echo 0)
    if [ "$after" -gt "$before" ] \
        && tail -n "$((after - before))" "$EVENTS_LOG" 2>/dev/null | grep 'coord.compact  .*trigger=poll' >/dev/null; then
        LAST_AUTO_COMPACT_POLL_TRIGGER=$now
    fi
}


# --- Coordinator session recycling (issue #717, part A2) --------------------
#
# A coordinator that lives for days pays for its whole conversation on every
# wake (corpusminder, Nov 1-4: one session, 8 compactions, wake turns ~73% of
# tokens), and its picture drifts from reality. COORD_RECYCLE=1 rebuilds that
# picture from queries: when the session is "old", the watcher types /clear
# into the idle coordinator pane, then re-runs the startup checklist through
# llm-start.sh's normal injection path (the same one every wake uses).
# Durable state survives: .swarm/needs-you.md, the inbox, GitHub.
#
# Triggers (either; checked every COORD_RECYCLE_TICK_SECS):
#   after_compact  a coord.compact.done event newer than the last recycle
#                  (the compaction summary is lossy; start clean instead)
#   age            the coordinator process is older than COORD_RECYCLE_HOURS
#                  AND no recycle happened within that many hours
# Gates (any one skips this tick, logged as coord.recycle.skip reason=...):
#   min_gap        last recycle < COORD_RECYCLE_MIN_GAP_SECS ago
#   pane_busy / not_cli / composer_dirty
#   human_present  operator typed within COORD_HUMAN_IDLE_SECS
#   pending_approval  the last coordinator turn is an unanswered
#                  "Pending your approval:" question; /clear would drop it
# Off by default; never runs in split mode (nothing types into that pane).

# coord_recycle_last_epoch: epoch of the last recycle, 0 when none.
coord_recycle_last_epoch() {
    local v=0
    read -r v _ 2>/dev/null < "$COORD_RECYCLE_STATE" || v=0
    [[ "$v" =~ ^[0-9]+$ ]] || v=0
    printf '%s\n' "$v"
}

# coord_proc_age_secs: seconds the coordinator's CLI process has been alive
# (children of the pane's shell), empty when it can't be read. /clear does not
# restart that process, so coord_recycle_pass also looks at the marker file.
coord_proc_age_secs() {
    local pane_pid age
    pane_pid="$(tmux display-message -p -t "$SESSION_NAME:coordinator.0" '#{pane_pid}' 2>/dev/null)" || return 1
    [[ "$pane_pid" =~ ^[0-9]+$ ]] || return 1
    age="$(ps -o etimes= --ppid "$pane_pid" 2>/dev/null | sed -n 1p | tr -d '[:space:]')"
    [[ "$age" =~ ^[0-9]+$ ]] || age="$(ps -o etimes= -p "$pane_pid" 2>/dev/null | tr -d '[:space:]')"
    [[ "$age" =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$age"
}

# coord_recycle_compact_since <epoch>: true when events.log holds a
# coord.compact.done line stamped after <epoch>.
coord_recycle_compact_since() {
    local since="$1" ts epoch
    while read -r ts _; do
        epoch=$(date -d "$ts" +%s 2>/dev/null) || continue
        [ "$epoch" -gt "$since" ] && return 0
    done < <(grep -E '^[^ ]+  coord\.compact\.done ' "$EVENTS_LOG" 2>/dev/null | tail -n 5)
    return 1
}

# coord_recycle_pass: one check; recycles at most once. Returns 0 always.
coord_recycle_pass() {
    [ "$COORD_RECYCLE" = "1" ] || return 0
    coord_split_active && return 0

    local now last reason="" age
    now=$(date +%s)
    last=$(coord_recycle_last_epoch)
    if [ "$last" -gt 0 ] && [ $((now - last)) -lt "$COORD_RECYCLE_MIN_GAP_SECS" ]; then
        return 0   # quiet: this is the common case, not worth a log line per tick
    fi

    # Compactions only count when they happened in THIS coordinator process
    # (or after the last recycle): with no marker file, an old
    # coord.compact.done from a previous process would recycle at once.
    local base="$last"
    age=$(coord_proc_age_secs) || age=""
    if [ -n "$age" ] && [ $((now - age)) -gt "$base" ]; then base=$((now - age)); fi
    if [ -n "$age" ] && coord_recycle_compact_since "$base"; then
        reason="after_compact"
    else
        if [ -n "$age" ] && [ "$age" -ge $((COORD_RECYCLE_HOURS * 3600)) ] \
            && { [ "$last" -eq 0 ] || [ $((now - last)) -ge $((COORD_RECYCLE_HOURS * 3600)) ]; }; then
            reason="age"
        fi
    fi
    [ -n "$reason" ] || return 0

    local state
    state="$(coordinator_pane_state)" || state="absent"
    [ "$state" = "cli" ] || { log_event coord.recycle.skip "reason=not_cli trigger=$reason"; return 0; }
    if coordinator_pane_busy; then
        log_event coord.recycle.skip "reason=pane_busy trigger=$reason"; return 0
    fi
    if coord_human_present; then
        log_event coord.recycle.skip "reason=human_present trigger=$reason"; return 0
    fi
    if ! compact_composer_clear "$SESSION_NAME:coordinator.0"; then
        log_event coord.recycle.skip "reason=composer_dirty trigger=$reason"; return 0
    fi
    if coord_pending_approval_age >/dev/null; then
        log_event coord.recycle.skip "reason=pending_approval trigger=$reason"; return 0
    fi

    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would recycle the coordinator session (trigger=$reason): /clear, then the startup checklist"
        return 0
    fi

    local target="$SESSION_NAME:coordinator.0" clear_rc=0
    (
        flock -n 9 || { log_event coord.recycle.skip "reason=locked trigger=$reason"; exit 3; }
        # Take the wake lock too (every llm-start.sh injection holds it while
        # typing into this pane), then re-check the gates under it: a wake
        # that landed since the checks above has started a turn that /clear
        # would erase.
        exec 8>"$COORD_WAKE_LOCK"
        flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 8 || { log_event coord.recycle.skip "reason=locked trigger=$reason"; exit 3; }
        if coordinator_pane_busy || ! compact_composer_clear "$target"; then
            log_event coord.recycle.skip "reason=pane_busy trigger=$reason"; exit 6
        fi
        # Same paste, settle, Enter, confirm sequence as /compact (issue #290):
        # an immediate Enter is eaten by the slash-command menu.
        local tmp
        tmp=$(mktemp) || exit 4
        printf '/clear' > "$tmp"
        tmux load-buffer -b llm-coord-recycle "$tmp" 2>/dev/null || true
        tmux paste-buffer -b llm-coord-recycle -t "$target" -d 2>/dev/null || true
        rm -f "$tmp"
        sleep "$COMPACT_SUBMIT_SETTLE_SECS"
        tmux send-keys -t "$target" Enter 2>/dev/null || true
        sleep "$COMPACT_SUBMIT_SETTLE_SECS"
        if ! compact_confirm_submitted "$target" "$AUTO_COMPACT_BUSY_PATTERN" "/clear"; then
            tmux send-keys -t "$target" Enter 2>/dev/null || true
            sleep "$COMPACT_SUBMIT_SETTLE_SECS"
        fi
        # /clear is instant; a composer still holding the text means it was
        # not taken, and the checklist must not land on the old conversation.
        compact_confirm_submitted "$target" "$AUTO_COMPACT_BUSY_PATTERN" "/clear" || exit 5
    ) 9>"$AUTO_COMPACT_LOCK" || clear_rc=$?
    if [ "$clear_rc" != "0" ]; then
        # Only rc 5 means /clear was actually typed (and then not taken):
        # that is the one case with our own text to retract. Every other rc
        # backed off before typing anything (a skip is already logged), and
        # Escape+Backspace there would erase an operator's draft.
        if [ "$clear_rc" = "5" ]; then
            log_event coord.recycle.skip "reason=clear_not_submitted trigger=$reason"
            compact_retract_queued "$target" coord.recycle "trigger=$reason" "$AUTO_COMPACT_BUSY_PATTERN" || true
        fi
        return 0
    fi

    printf '%s\n' "$now" > "$COORD_RECYCLE_STATE" 2>/dev/null || true
    log_event coord.recycle "trigger=$reason age=${age:-na}"
    echo "[$(date +%T)] coordinator session recycled ($reason) — re-running the startup checklist"
    # Issue #934: /clear already landed, so a failed injection leaves an empty
    # session. Retry a bounded number of times; if it still fails, flag it in
    # the inbox so the next wake rebuilds context instead of idling silently.
    local rc=0 try=1 tries="$COORD_RECYCLE_INJECT_TRIES"
    case "$tries" in ''|*[!0-9]*|0) tries=1 ;; esac
    while :; do
        rc=0
        ( flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 9 && cd "$PROJECT_DIR" && NON_INTERACTIVE=1 "$LLM_START" "$COORD_RECYCLE_PROMPT" ) 9>"$COORD_WAKE_LOCK" || rc=$?
        [ "$rc" = "0" ] && break
        log_event coord.recycle.checklist_failed "rc=$rc trigger=$reason try=$try/$tries"
        # llm-start.sh exit 3 = the input box already holds text (an unsent draft
        # or the checklist that did not submit). Retrying only re-collides with
        # it, so stop instead of burning the remaining attempts.
        [ "$rc" = "3" ] && break
        [ "$try" -ge "$tries" ] && break
        try=$((try + 1))
        sleep "$COORD_RECYCLE_INJECT_RETRY_SECS"
    done
    if [ "$rc" != "0" ]; then
        log_event watch.recycle_inject_failed "rc=$rc tries=$try trigger=$reason"
        local note
        if [ "$rc" = "3" ]; then
            note="The watcher recycled this coordinator session (/clear, trigger=$reason) but the startup checklist was NOT submitted: the start script reported the input box already holds text (the checklist or an unsent draft may be waiting there; it can also mean the target was a read-only pane). The session was cleared, so its context is gone. Fix: check the input box, send or clear any waiting text, then run the Initial Startup Checklist now to rebuild context."
        else
            note="The watcher recycled this coordinator session (/clear, trigger=$reason) but could not inject the startup checklist after $try attempt(s) (last rc=$rc). The session is empty. Fix: run the Initial Startup Checklist now to rebuild context."
        fi
        coord_inbox_write recycle_failed "$note" || true
    fi
    return 0
}

run_coord_recycle_loop() {
    while true; do
        sleep "$COORD_RECYCLE_TICK_SECS"
        coord_recycle_pass || true
    done
}

# --- Worker auto-compact (issue #226) ---------------------------------------
#
# Generalizes the coordinator's maybe_auto_compact above to every `iss-*`
# worker window. See the WORKER_AUTO_COMPACT header comment for the full
# design rationale (1M-window models, why the pane is parsed instead of a
# probe file, the wrap-up hysteresis). The pane-injection mechanism
# (load-buffer + paste-buffer -d + send-keys Enter, no trailing newline in
# the pasted buffer) is identical to maybe_auto_compact's — see that
# function's comments for why.

# worker_pane_state <window>
#
# Same classification as coordinator_pane_state, parameterized by window
# name instead of hardcoded "coordinator": "absent" (no session or no such
# window), "shell" (foreground process is a bare shell — nothing live to
# compact — this is the normal state for a parked worker sitting at
# run_idle_shell's bash prompt between tasks), or "cli" (a CLI process,
# e.g. claude, is in the foreground — compaction may be possible, subject
# to worker_pane_busy).
worker_pane_state() {
    local win="$1"
    tmux has-session -t "$SESSION_NAME" 2>/dev/null || { echo absent; return; }
    tmux list-windows -t "$SESSION_NAME" -F '#W' 2>/dev/null | grep -x "$win" >/dev/null || { echo absent; return; }
    local pane_cmd
    pane_cmd="$(tmux list-panes -t "$SESSION_NAME:$win" -F '#{pane_current_command}' 2>/dev/null | sed -n 1p)" || pane_cmd=""
    case "$pane_cmd" in
        bash|zsh|sh|fish|"") echo shell ;;
        *)                   echo cli ;;
    esac
}

# worker_pane_busy <window>
#
# True (rc 0) if the window's currently rendered content matches
# WORKER_COMPACT_BUSY_PATTERN — mid-turn (or at the exit-confirmation
# prompt) rather than idle. Same technique as coordinator_pane_busy /
# check-stuck-workers.sh's detect_state(), parameterized by window.
#
# (issue #871) Dim (ESC[2m) runs on the composer's own `❯` line are dropped
# before matching: that is Claude Code's suggested-next-prompt / placeholder
# text, which the operator never typed and which must not read as live
# activity (a parked worker showed `❯ check CI on <sha>` and delivery
# skipped reason=pane_busy for ~2h). Only the composer line is stripped —
# the spinner's own "(esc to interrupt)" hint renders dim too and is the
# very thing this check exists to see — so dim handling is scoped to `❯`.
worker_pane_busy() {
    local win="$1" content clean
    content="$(tmux capture-pane -e -t "$SESSION_NAME:$win.0" -p 2>/dev/null)" || return 1
    clean="$(printf '%s\n' "$content" | LC_ALL=C sed -E '/^(\x1b\[[0-9;?]*[A-Za-z])*[[:space:]]*❯/ s/\x1b\[((0|1|3|4|5|7|9|22|23|24|27|29|3[0-79]|4[0-79]|9[0-7]|10[0-7]);)*2(;[0-9;]*)?m([^\x1b]|\x1b\[[349][0-9;]*m)*//g' | LC_ALL=C sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b\][^\x07]*\x07//g; s/\x1b[()][AB012]//g; s/\r/\n/g')"
    printf '%s\n' "$clean" | LC_ALL=C grep -qE "$WORKER_COMPACT_BUSY_PATTERN"
}

# worker_pane_trust_dialog <window>
#
# (issue #950) Returns 0 when the window's pane is parked on Claude Code's
# workspace-trust dialog ("Quick safety check: Is this a project you created
# or one you trust?"). Nothing answers it, so the pane just sits there, and
# the idle sweep used to report that as a generic stall. ANSI-stripped, local
# capture-pane only.
worker_pane_trust_dialog() {
    local win="$1"
    tmux capture-pane -t "$SESSION_NAME:$win.0" -p 2>/dev/null | pane_text_is_trust_dialog
}

# pane_text_is_trust_dialog  (stdin: captured pane text)
#
# (issue #957) The dialog is a menu pinned to the BOTTOM of the pane:
# "1. Yes, I trust this folder" and "2. No, exit" as numbered option lines
# (the selected one prefixed by the marker). Matching the phrases anywhere
# sidelined idle workers that merely had them in ordinary output (working on
# #950, reading this file). So: look only at the last 12 non-blank lines and
# require BOTH option lines at line start. Quoted prose or a grep hit has a
# file prefix or surrounding text, and does not satisfy both.
pane_text_is_trust_dialog() {
    LC_ALL=C sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\xc2\xa0/ /g' \
        | LC_ALL=C grep -v '^[[:space:]]*$' | tail -n 12 \
        | LC_ALL=C awk '
            /^[[:space:]]*(│[[:space:]]*)?((>|❯)[[:space:]]*)?1\.[[:space:]]+Yes, (I trust this folder|proceed)/ { a = 1 }
            /^[[:space:]]*(│[[:space:]]*)?((>|❯)[[:space:]]*)?2\.[[:space:]]+No, exit/ { b = 1 }
            END { exit !(a && b) }'
}

# worker_pane_composer_text <window>
#
# (issue #871) Echoes the last `❯` composer line's text as rendered (dim
# suggestion text INCLUDED, ANSI-stripped, prompt marker trimmed) so a
# stall note can show the operator exactly what the composer holds. Empty
# output when there is no composer line. Never fails.
worker_pane_composer_text() {
    local win="$1"
    tmux capture-pane -t "$SESSION_NAME:$win.0" -p 2>/dev/null \
        | LC_ALL=C sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\xc2\xa0/ /g' \
        | LC_ALL=C grep '^[[:space:]]*❯' | tail -1 \
        | sed -e 's/^[[:space:]]*❯[[:space:]]*//' -e 's/[[:space:]]*$//' || true
}

# worker_pane_ctx_used <window>
#
# Echoes the worker's last-rendered used-token count and returns 0, or
# returns 1 with no output when nothing parseable is on screen. Unlike the
# coordinator's probe_ctx_used, there is no probe file to read (a worker's
# statusline runs inside its docker container and writes to a path the host
# can't see — no /tmp or $XDG_RUNTIME_DIR bind-mount; see sandbox.sh's
# MOUNTS array) — so this parses statusline-with-context.sh's OWN rendered
# output straight out of `tmux capture-pane`: "ctx: <used>/<total> (<pct>%)"
# where <used>/<total> are each an integer optionally suffixed k (×1000) or
# M (×1000000), per that script's fmt_tokens(). No staleness check is
# needed the way the probe file needs one — whatever's currently on screen
# IS current; if the statusline hasn't rendered at all (script not
# installed, or the "?" fallback because Claude Code's JSON schema didn't
# match any of its jq paths), there's simply no match and this fails
# closed, same fail-open-to-skip contract as probe_ctx_used.
worker_pane_ctx_used() {
    local win="$1" content clean line
    content="$(tmux capture-pane -t "$SESSION_NAME:$win.0" -p 2>/dev/null)" || return 1
    clean="$(printf '%s\n' "$content" | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b\][^\x07]*\x07//g; s/\x1b[()][AB012]//g; s/\r/\n/g')"
    # tail -1: if the pattern somehow appears more than once in the visible
    # screen (shouldn't normally happen — the statusline is one line — but
    # scrollback wrap or a stale duplicate render shouldn't pick the wrong
    # one), the most recently rendered occurrence is the last line matched.
    line="$(printf '%s\n' "$clean" | LC_ALL=C grep -oE 'ctx: [0-9]+[kM]?/[0-9]+[kM]?[[:space:]]*\([0-9]+%\)' | tail -1)"
    [ -n "$line" ] || return 1
    [[ "$line" =~ ctx:\ ([0-9]+)([kM]?)/ ]] || return 1
    local num="${BASH_REMATCH[1]}" suffix="${BASH_REMATCH[2]}"
    case "$suffix" in
        M) echo $((num * 1000000)) ;;
        k) echo $((num * 1000)) ;;
        *) echo "$num" ;;
    esac
}

# worker_pane_ctx_window <window>
#
# Sibling of worker_pane_ctx_used() above, parsing the SAME rendered
# "ctx: <used>/<total> (<pct>%)" statusline text for the DENOMINATOR instead
# of the numerator — the worker model's own context-window size, used by
# worker_compact_effective_threshold() to scale the compact trigger (issue
# #259). Echoes the parsed window size and returns 0, or returns 1 with no
# output on the same failure modes as worker_pane_ctx_used() (nothing
# parseable on screen, or the "?" fallback). Deliberately a separate
# capture-pane + parse rather than sharing state with worker_pane_ctx_used()
# — same one-concern-per-function, no-shared-mutable-state convention as
# worker_pane_busy()/worker_pane_ctx_used() already follow in this file.
worker_pane_ctx_window() {
    local win="$1" content clean line
    content="$(tmux capture-pane -t "$SESSION_NAME:$win.0" -p 2>/dev/null)" || return 1
    clean="$(printf '%s\n' "$content" | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b\][^\x07]*\x07//g; s/\x1b[()][AB012]//g; s/\r/\n/g')"
    line="$(printf '%s\n' "$clean" | LC_ALL=C grep -oE 'ctx: [0-9]+[kM]?/[0-9]+[kM]?[[:space:]]*\([0-9]+%\)' | tail -1)"
    [ -n "$line" ] || return 1
    [[ "$line" =~ /([0-9]+)([kM]?)[[:space:]]*\( ]] || return 1
    local num="${BASH_REMATCH[1]}" suffix="${BASH_REMATCH[2]}"
    case "$suffix" in
        M) echo $((num * 1000000)) ;;
        k) echo $((num * 1000)) ;;
        *) echo "$num" ;;
    esac
}

# worker_compact_effective_threshold <window>
#
# Echoes "<base-threshold> <wrapup-threshold>" (always succeeds — this is
# pure arithmetic over WORKER_COMPACT_* env vars plus whatever
# worker_pane_ctx_window() could parse, never a pane/tmux failure mode of its
# own). base-threshold = min(WORKER_COMPACT_PCT% of the worker's parsed
# context window, WORKER_COMPACT_THRESHOLD_CAP_TOKENS); falls back to the
# flat WORKER_COMPACT_THRESHOLD_TOKENS when the window denominator isn't
# parseable (statusline not installed/rendered, or the "?" fallback) — same
# fail-open contract as every other pane-parsing helper in this file.
# wrapup-threshold = base-threshold + the CONFIGURED gap (WORKER_COMPACT_
# WRAPUP_THRESHOLD_TOKENS - WORKER_COMPACT_THRESHOLD_TOKENS, 150000 by
# default), preserved verbatim rather than recomputed as its own percentage
# — issue #259's "keep wrap-up headroom meaningfully above the base"
# criterion, satisfied by holding the absolute gap constant as the base
# scales up with the window, and this same formula reduces to today's exact
# 150000/300000 defaults when the denominator can't be parsed (base falls
# back to WORKER_COMPACT_THRESHOLD_TOKENS, so base+gap == WORKER_COMPACT_
# WRAPUP_THRESHOLD_TOKENS unchanged).
worker_compact_effective_threshold() {
    local win="$1" window base gap
    gap=$(( WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS - WORKER_COMPACT_THRESHOLD_TOKENS ))
    if window="$(worker_pane_ctx_window "$win")" && [ -n "$window" ]; then
        base=$(( window * WORKER_COMPACT_PCT / 100 ))
        [ "$base" -gt "$WORKER_COMPACT_THRESHOLD_CAP_TOKENS" ] && base="$WORKER_COMPACT_THRESHOLD_CAP_TOKENS"
    else
        base="$WORKER_COMPACT_THRESHOLD_TOKENS"
    fi
    echo "$base $((base + gap))"
}

# worker_has_open_pr <worktree-dir>
#
# True (rc 0) if any status file in <worktree>/.swarm/tasks/status/ (the
# worker.md "queue-v2" convention — task_id.json, non-null "pr" field once
# a PR is opened; see prompts/worker.md and worker-listener.sh's
# print_completion_block, which reads the same file for its own pane
# output) records an open PR. This is the "wrap-up" signal used to raise
# the compact threshold — a worker that already has a PR up may be close to
# landing, so it takes more headroom (WORKER_COMPACT_WRAPUP_THRESHOLD_TOKENS)
# before this feature interrupts it with a compact. Deliberately reading
# the status file directly (host-visible — the worktree is bind-mounted at
# the same path in and out of the container) rather than parsing "PR #NNN"
# out of pane text: the status file is the authoritative source
# worker-listener.sh itself uses, and is already read this way elsewhere in
# this script (see status_poll_pass/maybe_run_check above).
worker_has_open_pr() {
    local wt_dir="$1"
    [ "$HAVE_JQ" = "1" ] || return 1
    local f has_pr
    shopt -s nullglob
    for f in "$wt_dir/.swarm/tasks/status"/*.json; do
        case "$f" in *.check.json) continue ;; esac
        has_pr=$(jq -r 'if (.pr // null) == null then "" else "1" end' "$f" 2>/dev/null) || continue
        if [ "$has_pr" = "1" ]; then
            shopt -u nullglob
            return 0
        fi
    done
    shopt -u nullglob
    return 1
}

# worker_task_done <window> <worktree-dir>
#
# True (rc 0) if the worker owning <window> has already finished its
# CURRENT task (issue #252's "after-the-fact compact" fix — see this file's
# WORKER_AUTO_COMPACT header comment for the full timeline this addresses).
# Checked in order of how early each signal becomes available, since the
# last one is the ONLY signal that exists during the ~1-minute window
# before the first two land:
#   (a) an outcome file already landed in the worktree's
#       `.swarm/tasks/done/` — worker-listener.sh's final write for this
#       task; the watcher's own on_outcome/WATCHER_AUTOCLOSE path will reap
#       this window shortly, so compacting it first is pure waste;
#   (b) the worker's status file (queue-v2 protocol, same file
#       worker_has_open_pr reads above) reports "ready-for-review" or
#       "done-no-pr" — terminal for the current task. Deliberately NOT
#       "blocked": a blocked worker is idle awaiting a human decision but
#       may still resume once unblocked, so it stays a normal compact
#       candidate rather than being permanently skipped;
#   (c) the pane itself shows worker-listener.sh's print_completion_block
#       output (the "TASK COMPLETE"/"TASK FAILED" banner) — the only
#       signal available before (a) or (b) land; see that function's
#       header comment for why this exact substring is load-bearing there
#       too.
#
# (a) and (b) are guarded by a `.swarm/tasks/processing/` check first: a
# worktree that's been requeued (worker.md's "Follow up here: requeue.sh")
# keeps EVERY past task's done/status files on disk forever — nothing ever
# deletes them. Without this guard, a worktree that completed task #1 weeks
# ago would read as permanently task_done for task #2, #3, ... every
# follow-up ever dispatched into it, silently disabling WORKER_AUTO_COMPACT
# for that window's entire remaining life. claim_next_task() only clears
# processing/ for an entry once write_outcome/print_completion_block have
# already run for THAT entry (worker-listener.sh's main loop), so a
# non-empty processing/ reliably means "a task is currently claimed and has
# NOT concluded yet" regardless of what's sitting in done/ or status/ from
# earlier work. (c) is deliberately NOT gated the same way — it exists
# specifically to catch the window BEFORE processing/ empties, so gating it
# on processing/ being empty would defeat its own purpose; the residual
# risk of stale completion-block text lingering into a genuinely new task's
# first few lines of screen output is bounded and self-correcting (new
# output pushes it out of the visible, unscrolled capture-pane view).
#
# Fails open like every other check in this file: an unreadable done/
# dir, missing jq, or no tmux session just falls through to "not done".
worker_task_done() {
    local win="$1" wt_dir="$2"

    if [ -z "$(find "$wt_dir/.swarm/tasks/processing" -maxdepth 1 -type f 2>/dev/null | sed -n 1p)" ]; then
        local f
        shopt -s nullglob
        for f in "$wt_dir/.swarm/tasks/done"/*.ok.json "$wt_dir/.swarm/tasks/done"/*.err.json; do
            shopt -u nullglob
            return 0
        done
        shopt -u nullglob

        if [ "$HAVE_JQ" = "1" ]; then
            local state
            shopt -s nullglob
            for f in "$wt_dir/.swarm/tasks/status"/*.json; do
                case "$f" in *.check.json) continue ;; esac
                state=$(jq -r '.state // empty' "$f" 2>/dev/null) || continue
                case "$state" in
                    ready-for-review|done-no-pr)
                        shopt -u nullglob
                        return 0
                        ;;
                esac
            done
            shopt -u nullglob
        fi
    fi

    local content clean
    content="$(tmux capture-pane -t "$SESSION_NAME:$win.0" -p 2>/dev/null)" || return 1
    clean="$(printf '%s\n' "$content" | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1b\][^\x07]*\x07//g; s/\x1b[()][AB012]//g; s/\r/\n/g')"
    # Anchored on the literal completion-block line shape from
    # worker-listener.sh's print_completion_block() — "  TASK COMPLETE    exit=0    duration=42s"
    # — not just the bare phrase. An unanchored match on "TASK (COMPLETE|FAILED)"
    # would also fire if a worker's own pane happened to display that phrase
    # via source/test-fixture content (e.g. this repo's own worker-listener.sh
    # or test-shape-stuck-workers.sh), falsely marking an in-progress worker done.
    # Accept the neutral listener marker as well as older completion banners.
    # This means the process ended, not that the task passed acceptance.
    printf '%s\n' "$clean" | LC_ALL=C grep -qE '^[[:space:]]*(TASK (COMPLETE|FAILED)[[:space:]]+exit=|\[worker-run-ended exit=[0-9]+ duration=[0-9]+s\])'
}

# ── Parked-brief delivery (issue #313) ──────────────────────────────────────
# See this file's WORKER_AUTO_DELIVER header comment for the full incident
# and design. Short version: worker-listener.sh's interactive dispatch_agent
# blocks on the live `claude` process, so a worker that finishes its task and
# parks at rest INSIDE that still-running session (rather than running
# /quit) can never notice a follow-up brief requeue.sh drops into its
# inbox/ — its own claim_next_task loop simply never runs again. Ending the
# session (the same action a human would take per worker-listener.sh's own
# printed instructions) hands control back to that already-correct loop.

# worker_pending_brief_path <worktree-dir>
#
# Prints the path of the oldest real (non-tmp) brief sitting in
# <worktree>/.swarm/tasks/inbox/, or nothing if none. Same non-tmp filter
# and oldest-first ordering claim_next_task() itself uses, so the filename
# this reports is always the one claim_next_task would actually pick up
# next — needed so issue #437's worker.deliver.ok event can name the brief
# it's reporting on, not just "something".
worker_pending_brief_path() {
    local wt_dir="$1"
    find "$wt_dir/.swarm/tasks/inbox" -maxdepth 1 -type f -not -name '.tmp.*' 2>/dev/null | sort | sed -n 1p
}

# worker_pending_brief <worktree-dir>
#
# True (rc 0) if a real (non-tmp) brief is sitting in <worktree>/.swarm/
# tasks/inbox/, waiting to be claimed.
worker_pending_brief() {
    [ -n "$(worker_pending_brief_path "$1")" ]
}

# worker_current_task_terminal <worktree-dir>
#
# True (rc 0) ONLY if the task currently claimed — normally the one entry
# in <worktree>/.swarm/tasks/processing/ (claim_next_task() moves it there
# on pickup and doesn't move it out again until dispatch_agent returns),
# OR, since issue #451, the most recently archived done/*.md when
# processing/ is already empty because scripts/task-done.sh moved it
# there while the agent process is still alive (see this function's own
# "if [ -z "$proc_file" ]" branch below for why processing/-empty can no
# longer mean "nothing in flight" the way it always used to) — has a
# status file reporting a genuinely terminal state: "ready-for-review",
# "done-no-pr", or (issue #578) "blocked".
#
# Self-review finding on this feature's first version (2026-09-03, #339):
# gating delivery on pane idleness alone is not enough. A worker parked
# `blocked` (asked a decision-needed question, awaiting the coordinator's
# answer — exactly the state prompts/coordinator.md's "unblock it with a
# requeue.sh follow-up brief" line describes) renders as idle, cli,
# composer-empty — indistinguishable from a worker that's actually
# finished. At the time, injecting /quit there could end the session before
# its current task ever truly concluded AND get recorded as a false, silent
# success: worker-listener.sh's write_outcome() read $rc/check-exit alone,
# so exit code 0 mapped straight to "ok", and the #287 minimum-interaction
# floor didn't catch it either (a blocked worker already has a status file,
# so that check's own no-status-file precondition never fired). So this was
# built as a positive (fail-CLOSED) gate — the opposite of every other check
# in this feature, which fail open — treating a `blocked` (or any other
# non-terminal) status file as NOT confirmed finished and blocking delivery
# (worker.deliver.skip reason=task_not_terminal), on the theory that a
# missed automatic delivery (falling back to the documented manual /quit)
# was cheaper than a corrupted outcome record.
#
# issue #578: that gate then NEVER self-heals for a worker that stays
# `blocked` (see the #370 comment below — task_not_terminal has no retry
# path of its own) — and separately, by Sept 26 (wip #481), write_outcome()
# gained its own explicit check (`[ "$TASK_STATE" = "blocked" ] &&
# TASK_OUTCOME="err"`, reason "worker-blocked: resolve the blocker in the
# worker status before continuing") that already closes the false-success
# gap this gate exists to prevent — independently of how the session ends.
# So ending a `blocked` session no longer risks a corrupted record: the
# outcome is correctly recorded as `err`/worker-blocked either way, and a
# requeue.sh follow-up (prompts/coordinator.md's own documented unblock
# path) can safely end it and let the listener claim that follow-up as a
# fresh task. "blocked" is therefore treated as terminal-for-delivery too,
# alongside ready-for-review/done-no-pr; a processing/ entry with no status
# file yet, or one whose state is anything else, is still treated as NOT
# confirmed finished and still blocks delivery.
#
# Deliberately NOT worker_task_done(): that function's (a)/(b) signals are
# themselves gated on `.swarm/tasks/processing/` being EMPTY (a staleness
# guard against stale done/status files from an EARLIER, already-concluded
# task — see its own header comment) — a precondition that, pre-#451,
# could never hold while this function's primary (processing/-non-empty)
# branch is the one running, since processing/ then holds exactly the
# in-flight task for as long as its agent process is alive. This reads
# the CURRENT processing/ entry's own status file directly instead, with
# no such guard needed (there's nothing stale to guard against — it's
# always THIS task's own record or nothing). The issue #451 fallback
# branch below, which DOES run with processing/ empty, still doesn't
# reuse worker_task_done() — it targets one specific archived task_id
# (the most recently moved done/*.md) rather than accepting any
# ready-for-review status file in the worktree, avoiding exactly the
# stale-record risk worker_task_done()'s own guard exists for.
#
# issue #370: the exact-name lookup above can miss even when the current
# task genuinely IS terminal — observed in the wild as status/issue-517.json
# / status/pr-issue-397.json sitting next to a
# processing/20260906-230823-517.md brief (a worker session that didn't
# echo its brief's own inbox filename back as the $TASK_ID it names its
# status write after — see prompts/worker.md's "Worker status file"
# convention; the coordinator side never writes a bare status/<id>.json
# itself, only <id>.check.json/.check-claim/.check-run.sh, so a mismatched
# NAME always traces back to the worker). Exact-name miss then wedges
# delivery FOREVER — task_not_terminal never self-heals on its own, unlike
# this function's every other caller-side skip reason. So on a miss, fall
# back to scanning status/ for another record — but naively accepting "any
# ready-for-review file in this worktree" would reintroduce exactly the
# false-completion bug this function exists to prevent: per
# worker_task_done()'s header comment, nothing ever deletes a requeued
# worktree's past status files, so a genuinely in-flight NEW task could
# misread an OLD task's leftover ready-for-review record as its own. Guard
# with a timestamp instead — but ctime of proc_file, NOT its mtime:
# requeue.sh can drop a follow-up brief into inbox/ well before it's
# claimed (worker.md's "mid-task" follow-up case), and claim_next_task()'s
# same-filesystem mv preserves that brief's mtime (content unchanged) while
# only bumping its ctime (rename(2) always updates ctime). mtime would
# therefore read as "when the brief was authored", which can predate a
# PRIOR task's own conclusion and status write — exactly the false-positive
# a self-review pass on this fix caught: an in-flight/blocked task B (brief
# authored before task A even finished) would wrongly inherit A's terminal
# status. ctime is "when this brief was actually claimed into processing/",
# which — because dispatch_agent(A) fully returns before the SAME listener
# process ever calls claim_next_task() again — is always strictly after any
# prior task's own status write.
#
# Among candidates newer than proc_file's ctime, trust the newest mtime
# second, not just the first terminal one a glob happens to visit — another
# self-review finding: if the same anomalous worker session wrote status
# under two different mismatched names at different points (e.g. an earlier
# ready-for-review under one name, then genuinely went `blocked` again and
# recorded that under another), taking the first terminal match in glob
# order could pick the STALE ready-for-review one and miss the newer,
# authoritative blocked state — the false-completion bug all over again.
# And on a TIE within that newest second (same whole-second resolution
# problem as the claim boundary above), a non-terminal record wins over a
# terminal one — see the second loop below.
#
# mtime_epoch/ctime_epoch resolve to whole seconds, so the boundary compare
# below is strict (>), not >=: a same-second collision between a PRIOR
# task's status write and the claim that follows it (both bucket into the
# same epoch second) must NOT let that prior record satisfy the fallback —
# false-completion risk again, on the more dangerous side of this fail-
# CLOSED gate. The cost of the stricter bound falls on the harmless side
# instead: a same-second write of the CURRENT task's own mismatched-name
# status just misses this sweep and gets picked up on the next
# WORKER_COMPACT_SCAN_SECS tick once its mtime reads a full second later —
# a delay, not a wrong answer, which is exactly the trade this whole
# function is built to prefer (see this function's very first comment
# block above).
worker_current_task_terminal() {
    local wt_dir="$1"
    [ "$HAVE_JQ" = "1" ] || return 1
    local proc_file task_id status_file state
    proc_file="$(find "$wt_dir/.swarm/tasks/processing" -maxdepth 1 -type f 2>/dev/null | sed -n 1p)"
    if [ -z "$proc_file" ]; then
        # issue #451 self-review finding: scripts/task-done.sh (the
        # worker's own mandatory last step) moves processing/<id>.md into
        # done/ WHILE the dispatched agent process may still be alive —
        # that's the entire point of task-done.sh (see its own header).
        # Pre-#451, "processing/ is empty" only ever meant "no task in
        # flight", so returning 1 (not confirmed terminal) here was safe.
        # Now it doesn't: a worker that correctly calls task-done.sh would
        # make this function return 1 FOREVER for that window, and per
        # this function's own #370 comment above, task_not_terminal never
        # self-heals on its own — permanently wedging WORKER_AUTO_DELIVER,
        # the exact 2.5-hour fand-etl stall it exists to prevent. Recover
        # the task_id from the most recently ARCHIVED brief in done/
        # instead (ctime, same "when was this actually claimed/moved"
        # signal the #370 fallback below already relies on — task-done.sh's
        # mv bumps it same as claim_next_task's mv does) and apply the
        # same terminal check against it. Deliberately NOT replicating
        # #370's mismatched-status-filename fallback machinery below for
        # this branch — that edge case is orthogonal and stays scoped to
        # the processing/-based path; a done/*.{ok,err}.json's mere
        # existence is checked instead, which needs no such fallback since
        # (unlike a still-in-progress processing/ entry) task-done.sh only
        # ever writes one once the worker has actually declared done.
        #
        # issue #601: task-done.sh's own --force path (a brief-less
        # declaration — a no-PR ruling/research task, issue #466, or a v1
        # legacy task) writes done/<task_id>.{ok,err}.json WITHOUT ever
        # moving a done/<task_id>.md into place (there was nothing in
        # processing/ to mv — see task-done.sh's own "Move the claimed
        # brief" comment). Scanning *.md only meant a window whose most
        # recently archived task was brief-less had NOTHING for this loop
        # to find: proc_file stayed empty, and this branch fell straight
        # through to "return 1" FOREVER — task_not_terminal never
        # self-healing, exactly the corpusminder-spring iss-1175 stall
        # (#601) where worker_task_done() had already called the same
        # window done via its own first loop below, which checks done/
        # *.ok.json/*.err.json EXISTENCE directly with no task_id
        # correlation at all. Scanning the ok/err records alongside *.md
        # for the newest ctime closes that gap: task-done.sh always writes
        # one of the two regardless of whether a brief existed to move, so
        # the task_id it ran under is always discoverable here too.
        local done_dir="$wt_dir/.swarm/tasks/done" f fctime best_ctime=-1
        shopt -s nullglob
        for f in "$done_dir"/*.md "$done_dir"/*.ok.json "$done_dir"/*.err.json; do
            fctime="$(ctime_epoch "$f")"
            [ -n "$fctime" ] || continue
            if [ "$fctime" -gt "$best_ctime" ]; then
                best_ctime="$fctime"
                proc_file="$f"
            fi
        done
        shopt -u nullglob
        [ -n "$proc_file" ] || return 1
        case "$proc_file" in
            *.ok.json)  task_id="$(basename "$proc_file" .ok.json)" ;;
            *.err.json) task_id="$(basename "$proc_file" .err.json)" ;;
            *)          task_id="$(basename "$proc_file" .md)" ;;
        esac
        status_file="$wt_dir/.swarm/tasks/status/${task_id}.json"
        if [ -r "$status_file" ]; then
            state="$(jq -r '.state // empty' "$status_file" 2>/dev/null)" || return 1
            case "$state" in
                ready-for-review|done-no-pr|blocked) return 0 ;;
                *)                                   return 1 ;;
            esac
        fi
        if [ -f "$done_dir/${task_id}.ok.json" ] || [ -f "$done_dir/${task_id}.err.json" ]; then
            return 0
        fi
        return 1
    fi
    task_id="$(basename "$proc_file" .md)"
    status_file="$wt_dir/.swarm/tasks/status/${task_id}.json"
    if [ -r "$status_file" ]; then
        state="$(jq -r '.state // empty' "$status_file" 2>/dev/null)" || return 1
        case "$state" in
            ready-for-review|done-no-pr|blocked) return 0 ;;
            *)                                   return 1 ;;
        esac
    fi

    local proc_ctime f mtime best_mtime=-1
    proc_ctime="$(ctime_epoch "$proc_file")"
    [ -n "$proc_ctime" ] || return 1
    shopt -s nullglob
    for f in "$wt_dir/.swarm/tasks/status"/*.json; do
        case "$f" in *.check.json) continue ;; esac
        mtime="$(mtime_epoch "$f")"
        [ -n "$mtime" ] && [ "$mtime" -gt "$proc_ctime" ] || continue
        [ "$mtime" -gt "$best_mtime" ] && best_mtime="$mtime"
    done
    if [ "$best_mtime" -eq -1 ]; then
        shopt -u nullglob
        return 1
    fi

    # Second pass, over candidates tied at the newest mtime second only:
    # whole-second resolution can't order same-second writes, so on a tie a
    # NON-terminal record wins — the same fail-closed direction as the
    # strict-> boundary above, applied to the tie-break too (a self-review
    # finding: picking whichever tied file a glob happens to visit first
    # could let a stale ready-for-review beat an equally-timestamped, more
    # current record in some genuinely open state — e.g. still in-flight,
    # or a status file mid-write). issue #578 made "blocked" terminal
    # alongside ready-for-review/done-no-pr (see this function's header
    # comment), so a tie between a stale ready-for-review and a newer
    # blocked record no longer needs this tie-break to pick a side — both
    # are terminal either way; the tie-break still matters for a tie
    # against any OTHER (truly non-terminal) state. saw_terminal tracks
    # whether this pass actually CONFIRMED a terminal record rather than
    # just failing to find a non-terminal one — another self-review
    # finding: a tied file that's unreadable or mid-write (jq parse fails,
    # `continue`s) must not read as an implicit "no objection, must be
    # terminal" default; with nothing confirmed, this falls through to the
    # same fail-closed return 1 as every other uncertain case in this
    # function.
    local saw_terminal=0
    for f in "$wt_dir/.swarm/tasks/status"/*.json; do
        case "$f" in *.check.json) continue ;; esac
        mtime="$(mtime_epoch "$f")"
        [ "$mtime" = "$best_mtime" ] || continue
        state="$(jq -r '.state // empty' "$f" 2>/dev/null)" || continue
        case "$state" in
            ready-for-review|done-no-pr|blocked) saw_terminal=1 ;;
            *)
                shopt -u nullglob
                return 1
                ;;
        esac
    done
    shopt -u nullglob
    [ "$saw_terminal" = "1" ] && return 0
    return 1
}

# WORKER_DELIVER_LAST_FAIL / WORKER_DELIVER_FAIL_COUNT / WORKER_DELIVER_GAVE_UP
#
# Same shape and same rationale as WORKER_COMPACT_LAST_FAIL/FAIL_COUNT/
# GAVE_UP just below — per-window backoff bookkeeping, in-memory only, reset
# on a watcher restart. Also reset by a late delivery success observed via
# worker_deliver_detect_claim, not just an immediate one (issue #600):
# GAVE_UP is set by the 3rd consecutive timeout, and that same timed-out
# /quit landing LATE is a real success, not a 4th failure — see worker_
# deliver_record_success's and worker_deliver_detect_claim's header
# comments.
declare -A WORKER_DELIVER_LAST_FAIL=()
declare -A WORKER_DELIVER_FAIL_COUNT=()
declare -A WORKER_DELIVER_GAVE_UP=()

# worker_deliver_record_failure <issue>
#
# Mirrors worker_compact_record_failure — called after an injected /quit
# fails to end the session (timeout) or ends up as a harmless plain-text
# message (delivered_as_text, still a failure: no session was ended).
worker_deliver_record_failure() {
    local issue="$1" now count
    now=$(date +%s)
    WORKER_DELIVER_LAST_FAIL[$issue]=$now
    count=$(( ${WORKER_DELIVER_FAIL_COUNT[$issue]:-0} + 1 ))
    WORKER_DELIVER_FAIL_COUNT[$issue]=$count
    if [ "$count" -ge "$WORKER_DELIVER_MAX_FAILURES" ]; then
        WORKER_DELIVER_GAVE_UP[$issue]=1
        echo "[$(date +%T)] WARNING: worker iss-$issue failed to end its parked session via /quit $count times in a row — giving up on automatic delivery for this window; the queued brief needs a human to attach and /quit manually"
        log_event worker.deliver.giving_up "issue=$issue failures=$count"
    fi
}

# worker_deliver_record_success <issue>
worker_deliver_record_success() {
    local issue="$1"
    unset "WORKER_DELIVER_LAST_FAIL[$issue]" "WORKER_DELIVER_FAIL_COUNT[$issue]" "WORKER_DELIVER_GAVE_UP[$issue]" "WORKER_DELIVER_TIMED_OUT_BRIEF[$issue]"
    worker_deliver_composer_stall_clear "$issue"
    worker_deliver_terminal_stall_clear "$issue"
    worker_deliver_busy_stall_clear "$issue"
    worker_deliver_gave_up_stall_clear "$issue"
}

# WORKER_DELIVER_COMPOSER_STALL_BRIEF / _COUNT / _ESCALATED (issue #436)
#
# Cross-sweep bookkeeping keyed by issue: how many times in a row
# reason=composer_not_clear has fired for the SAME pending brief — NOT
# strictly "consecutive sweeps": a sweep that skips for a DIFFERENT reason
# in between (pane_busy, backoff, task_not_terminal) leaves this count
# untouched rather than resetting it, since none of those mean the
# composer-clear problem went away. Only a different BRIEF resets it (see
# worker_deliver_record_composer_stall below). This is deliberately
# separate from WORKER_DELIVER_LAST_FAIL/FAIL_COUNT/GAVE_UP above — that
# trio only ever gets touched by worker_deliver_record_failure, which is
# called after a real /quit injection times out or lands as text;
# composer_not_clear returns BEFORE maybe_worker_deliver_brief ever
# attempts an injection, so it's structurally invisible to that machinery.
# Without this, a stuck composer-clear read can skip forever with nothing
# escalating it — exactly the corpusminder-spring 2026-09-18/19 incident
# (1,812 consecutive skips, ~14h) this issue exists for. In-memory only,
# reset on a watcher restart, same contract as every other WORKER_DELIVER_*
# tracker.
declare -A WORKER_DELIVER_COMPOSER_STALL_BRIEF=()
declare -A WORKER_DELIVER_COMPOSER_STALL_COUNT=()
declare -A WORKER_DELIVER_COMPOSER_STALL_ESCALATED=()

# worker_deliver_composer_stall_clear <issue>
#
# Drops this issue's composer-stall bookkeeping entirely — called once a
# delivery actually succeeds (worker_deliver_record_success) or
# worker_deliver_detect_claim confirms the previously-stalled brief was
# claimed some other way (a human's manual /quit). Distinct from the
# per-brief reset inside worker_deliver_record_composer_stall itself (which
# only fires on the NEXT composer_not_clear skip, keyed by comparing against
# whatever brief is pending then) — this is the positive, success-side
# cleanup so a resolved stall doesn't leave a stale WORKER_DELIVER_COMPOSER_
# STALL_ESCALATED flag sitting around under this issue.
worker_deliver_composer_stall_clear() {
    local issue="$1"
    unset "WORKER_DELIVER_COMPOSER_STALL_BRIEF[$issue]" "WORKER_DELIVER_COMPOSER_STALL_COUNT[$issue]" "WORKER_DELIVER_COMPOSER_STALL_ESCALATED[$issue]"
}

# worker_deliver_record_composer_stall <issue> <brief>
#
# Called on every worker.deliver.skip reason=composer_not_clear, right
# alongside that log_event call. Resets the streak to 1 whenever <brief>
# differs from the last one counted against for this issue — a NEW brief
# landing means whatever was stalling before is moot, not a continuation of
# the same stall (see this section's header comment). Once the streak
# reaches WORKER_DELIVER_COMPOSER_STALL_THRESHOLD, logs ONE loud, distinct
# worker.deliver.composer_stalled event — never repeated for the same
# streak (WORKER_DELIVER_COMPOSER_STALL_ESCALATED) — and durably records it
# to the coordinator inbox (coord_inbox_write, issue #430) so it surfaces on
# the coordinator's NEXT wake even if nothing else wakes it in the
# meantime, per prompts/coordinator.md's "Inbox" triage. Deliberately does
# NOT set WORKER_DELIVER_GAVE_UP or otherwise stop maybe_worker_deliver_
# brief from retrying — unlike a failed /quit injection, composer_not_clear
# can still self-heal on its own (a human submits or clears their draft),
# so there's nothing to "give up" on, only something to escalate.
worker_deliver_record_composer_stall() {
    local issue="$1" brief="$2" count
    if [ "${WORKER_DELIVER_COMPOSER_STALL_BRIEF[$issue]:-}" != "$brief" ]; then
        WORKER_DELIVER_COMPOSER_STALL_BRIEF[$issue]="$brief"
        WORKER_DELIVER_COMPOSER_STALL_COUNT[$issue]=0
        unset "WORKER_DELIVER_COMPOSER_STALL_ESCALATED[$issue]"
    fi
    count=$(( ${WORKER_DELIVER_COMPOSER_STALL_COUNT[$issue]:-0} + 1 ))
    WORKER_DELIVER_COMPOSER_STALL_COUNT[$issue]=$count
    if [ "$count" -ge "$WORKER_DELIVER_COMPOSER_STALL_THRESHOLD" ] && [ -z "${WORKER_DELIVER_COMPOSER_STALL_ESCALATED[$issue]:-}" ]; then
        WORKER_DELIVER_COMPOSER_STALL_ESCALATED[$issue]=1
        echo "[$(date +%T)] WARNING: worker iss-$issue has skipped brief delivery $count times (reason=composer_not_clear) for the same queued brief ($brief) — its composer may be misread as dirty (see COMPACT_COMPOSER_CHROME_PATTERN's header comment), or a real draft/decision is genuinely sitting there; investigate with scripts/capture-worker.sh iss-$issue"
        log_event worker.deliver.composer_stalled "issue=$issue brief=$brief skips=$count"
        coord_inbox_write deliver_stall "$(printf 'Worker iss-%s: brief delivery has skipped %s times (reason=composer_not_clear) for the queued brief %s.\n\nComposer text: %s\n\nCheck: scripts/capture-worker.sh iss-%s\n\nThe composer-clear check may be misreading UI chrome as a draft (docs/tmux-as-channel.md §1d), or a human/decision is genuinely blocking the pane. If the pane really is stuck, attach and either clear the composer or run /quit manually so the queued brief can be claimed.\n' "$issue" "$count" "$brief" "$(worker_pane_composer_text "iss-$issue")" "$issue")" || true
    fi
}

# WORKER_DELIVER_BUSY_STALL_BRIEF / _SINCE / _ESCALATED (issue #871)
#
# Time-based tracker for reason=pane_busy against a task that is already
# terminal. Unlike composer_not_clear this is measured in seconds since the
# first busy skip for the brief: a pane that never stops reading busy (a
# misread suggestion, a wedged spinner) otherwise skips every sweep forever
# with nothing escalating — 230 skips / ~2h on PR #867's brief. In-memory
# only, reset on a watcher restart, like every other WORKER_DELIVER_* tracker.
declare -A WORKER_DELIVER_BUSY_STALL_BRIEF=()
declare -A WORKER_DELIVER_BUSY_STALL_SINCE=()
declare -A WORKER_DELIVER_BUSY_STALL_ESCALATED=()

worker_deliver_busy_stall_clear() {
    local issue="$1"
    unset "WORKER_DELIVER_BUSY_STALL_BRIEF[$issue]" "WORKER_DELIVER_BUSY_STALL_SINCE[$issue]" "WORKER_DELIVER_BUSY_STALL_ESCALATED[$issue]"
}

# worker_deliver_record_busy_stall <issue> <brief> <window>
#
# Called on every worker.deliver.skip reason=pane_busy. A different brief
# restarts the clock. Once the same brief has been held for
# WORKER_DELIVER_BUSY_STALL_SECS, logs ONE worker.deliver.busy_stalled and
# writes ONE deliver_stall coord-inbox item naming the window and the
# composer text. Never changes delivery behavior: a genuinely busy worker
# is still never interrupted, this only makes the hold visible.
worker_deliver_record_busy_stall() {
    local issue="$1" brief="$2" win="$3" now since composer
    [ "${WORKER_DELIVER_BUSY_STALL_SECS:-0}" -gt 0 ] || return 0
    now=$(date +%s)
    if [ "${WORKER_DELIVER_BUSY_STALL_BRIEF[$issue]:-}" != "$brief" ]; then
        WORKER_DELIVER_BUSY_STALL_BRIEF[$issue]="$brief"
        WORKER_DELIVER_BUSY_STALL_SINCE[$issue]=$now
        unset "WORKER_DELIVER_BUSY_STALL_ESCALATED[$issue]"
    fi
    since="${WORKER_DELIVER_BUSY_STALL_SINCE[$issue]}"
    if [ $(( now - since )) -ge "$WORKER_DELIVER_BUSY_STALL_SECS" ] && [ -z "${WORKER_DELIVER_BUSY_STALL_ESCALATED[$issue]:-}" ]; then
        WORKER_DELIVER_BUSY_STALL_ESCALATED[$issue]=1
        composer="$(worker_pane_composer_text "$win")"
        echo "[$(date +%T)] WARNING: worker iss-$issue has held brief $brief for $(( now - since ))s with its task done (reason=pane_busy) — investigate with scripts/capture-worker.sh iss-$issue"
        log_event worker.deliver.busy_stalled "issue=$issue brief=$brief held=$(( now - since ))s"
        coord_inbox_write deliver_stall "$(printf 'Worker iss-%s (window %s): the queued brief %s has been held for %ss with the task already done, because the pane reads busy (reason=pane_busy).\n\nComposer text: %s\n\nCheck: scripts/capture-worker.sh iss-%s\n\nIf the composer shows only a dim suggested prompt, the busy check is misreading it (issue #871); if it shows real typed text or a live turn, a human or the agent is genuinely using the pane. Attach and /quit manually so the queued brief can be claimed.\n' "$issue" "$win" "$brief" "$(( now - since ))" "${composer:-<none found>}" "$issue")" || true
    fi
}

# WORKER_DELIVER_SHELL_STALL_BRIEF / _COUNT / _ESCALATED (issue #559)
#
# Same shape as WORKER_DELIVER_COMPOSER_STALL_BRIEF/_COUNT/_ESCALATED above,
# for the OTHER parked state maybe_worker_deliver_brief sees: "shell"
# (worker-listener.sh's own idle bash loop, issue #43), which it otherwise
# ignores entirely on the assumption that issue #43's own self-heal will
# claim any pending brief on its own. That assumption only holds while
# something eventually redraws the pane's bash prompt (a keypress, a
# command) — a fully unattended session parked at that prompt never gets
# one, so the self-heal never fires and nothing else ever notices (the
# 2026-10-06 SAMlytics incident this issue documents: ~12h, zero
# worker.deliver.* events). In-memory only, reset on a watcher restart,
# same contract as every other WORKER_DELIVER_* tracker.
declare -A WORKER_DELIVER_SHELL_STALL_BRIEF=()
declare -A WORKER_DELIVER_SHELL_STALL_COUNT=()
declare -A WORKER_DELIVER_SHELL_STALL_ESCALATED=()

# worker_deliver_record_shell_stall <issue> <brief>
#
# Called by maybe_worker_deliver_brief on every sweep that finds a window
# parked "shell" with <brief> still sitting in inbox/. Same reset-on-new-
# brief, escalate-once-at-threshold shape as worker_deliver_record_
# composer_stall — see that function's header comment — but deliberately
# never attempts anything more than logging+escalating: unlike a stuck
# composer, there is no reliable way to confirm an idle bash prompt's
# input line is genuinely empty (compact_composer_clear's chrome-stripping
# only knows the claude TUI's own rendering, not an arbitrary shell's
# PS1), so sending a keystroke here risks submitting a human's unsent,
# unverifiable command line. Escalation (coord_inbox_write, issue #430) is
# the whole fix: a human who attaches and presses Enter (or runs any
# command) lets issue #43's own self-heal finish the job immediately.
worker_deliver_record_shell_stall() {
    local issue="$1" brief="$2" count
    if [ "${WORKER_DELIVER_SHELL_STALL_BRIEF[$issue]:-}" != "$brief" ]; then
        WORKER_DELIVER_SHELL_STALL_BRIEF[$issue]="$brief"
        WORKER_DELIVER_SHELL_STALL_COUNT[$issue]=0
        unset "WORKER_DELIVER_SHELL_STALL_ESCALATED[$issue]"
    fi
    count=$(( ${WORKER_DELIVER_SHELL_STALL_COUNT[$issue]:-0} + 1 ))
    WORKER_DELIVER_SHELL_STALL_COUNT[$issue]=$count
    if [ "$count" -ge "$WORKER_DELIVER_SHELL_STALL_THRESHOLD" ] && [ -z "${WORKER_DELIVER_SHELL_STALL_ESCALATED[$issue]:-}" ]; then
        WORKER_DELIVER_SHELL_STALL_ESCALATED[$issue]=1
        echo "[$(date +%T)] WARNING: worker iss-$issue has a brief queued ($brief) while its pane has sat at the listener's own idle bash prompt (state=shell) for $count sweeps with nothing claiming it — issue #43's self-heal only fires on the next prompt redraw, which needs a keypress; investigate with scripts/capture-worker.sh iss-$issue"
        log_event worker.deliver.shell_stall "issue=$issue brief=$brief skips=$count"
        coord_inbox_write deliver_stall "$(printf 'Worker iss-%s: a queued brief (%s) has sat for %s sweeps with the pane parked at its own idle bash prompt (state=shell).\n\nCheck: scripts/capture-worker.sh iss-%s\n\nThis state normally self-heals the moment anything redraws that bash prompt (issue #43), but nothing has — most likely no human or process has touched the pane since the brief landed. Attach and press Enter (or run any harmless command) to let the listener claim it.\n' "$issue" "$brief" "$count" "$issue")" || true
    fi
}

# WORKER_DELIVER_TERMINAL_STALL_BRIEF / _COUNT / _ESCALATED (issue #601)
#
# Same shape as WORKER_DELIVER_COMPOSER_STALL_BRIEF/_COUNT/_ESCALATED above,
# for reason=task_not_terminal: worker_current_task_terminal()'s own header
# comment documents this as a fail-CLOSED gate that can legitimately stay
# unresolved for a long time — a task genuinely still in flight, or (since
# issue #578 made `blocked` terminal too) a status-file mismatch/typo the
# #370/#601 fallbacks don't recognize — unlike composer_not_clear/shell, a
# skip for this reason never even calls worker_deliver_record_failure, so
# nothing else in this file escalates it. The corpusminder-spring iss-1175
# incident (#601)
# ran task_not_terminal skips every WORKER_COMPACT_SCAN_SECS for ~5.5h with
# no coord-inbox signal at all — this closes that the same way #436/#559
# already closed their own reasons. In-memory only, reset on a watcher
# restart, same contract as every other WORKER_DELIVER_* tracker.
declare -A WORKER_DELIVER_TERMINAL_STALL_BRIEF=()
declare -A WORKER_DELIVER_TERMINAL_STALL_COUNT=()
declare -A WORKER_DELIVER_TERMINAL_STALL_ESCALATED=()

# worker_deliver_terminal_stall_clear <issue>
#
# Same positive success-side cleanup as worker_deliver_composer_stall_clear
# above, for the task_not_terminal tracker.
worker_deliver_terminal_stall_clear() {
    local issue="$1"
    unset "WORKER_DELIVER_TERMINAL_STALL_BRIEF[$issue]" "WORKER_DELIVER_TERMINAL_STALL_COUNT[$issue]" "WORKER_DELIVER_TERMINAL_STALL_ESCALATED[$issue]"
}

# worker_deliver_record_terminal_stall <issue> <brief>
#
# Called on every worker.deliver.skip reason=task_not_terminal, right
# alongside that log_event call. Same reset-on-new-brief, escalate-once-at-
# threshold shape as worker_deliver_record_composer_stall — see that
# function's header comment. Deliberately does NOT set WORKER_DELIVER_
# GAVE_UP or otherwise stop retrying: a task still genuinely in flight can
# still self-heal the moment it finishes (or, per #370/#601, a fixed
# worker_current_task_terminal() can start recognizing a completion it
# previously missed), so there's nothing to give up on, only something to
# escalate.
worker_deliver_record_terminal_stall() {
    local issue="$1" brief="$2" count
    if [ "${WORKER_DELIVER_TERMINAL_STALL_BRIEF[$issue]:-}" != "$brief" ]; then
        WORKER_DELIVER_TERMINAL_STALL_BRIEF[$issue]="$brief"
        WORKER_DELIVER_TERMINAL_STALL_COUNT[$issue]=0
        unset "WORKER_DELIVER_TERMINAL_STALL_ESCALATED[$issue]"
    fi
    count=$(( ${WORKER_DELIVER_TERMINAL_STALL_COUNT[$issue]:-0} + 1 ))
    WORKER_DELIVER_TERMINAL_STALL_COUNT[$issue]=$count
    if [ "$count" -ge "$WORKER_DELIVER_TERMINAL_STALL_THRESHOLD" ] && [ -z "${WORKER_DELIVER_TERMINAL_STALL_ESCALATED[$issue]:-}" ]; then
        WORKER_DELIVER_TERMINAL_STALL_ESCALATED[$issue]=1
        echo "[$(date +%T)] WARNING: worker iss-$issue has skipped brief delivery $count times (reason=task_not_terminal) for the same queued brief ($brief) — its current/most-recently-archived task has never confirmed a ready-for-review/done-no-pr/blocked status, which may mean it's still genuinely in flight, or a status-file mismatch (worker_current_task_terminal's #370/#601 fallbacks); investigate with scripts/capture-worker.sh iss-$issue"
        log_event worker.deliver.terminal_stalled "issue=$issue brief=$brief skips=$count"
        coord_inbox_write deliver_stall "$(printf 'Worker iss-%s: brief delivery has skipped %s times (reason=task_not_terminal) for the queued brief %s.\n\nCheck: scripts/capture-worker.sh iss-%s\n\nThis usually means the windows current (or most recently archived) task never wrote a ready-for-review/done-no-pr/blocked status — either it is still genuinely in flight, or its status file is under a different name than worker_current_task_terminal() expects (see that functions #370/#601 header comments).\n' "$issue" "$count" "$brief" "$issue")" || true
    fi
}

# WORKER_DELIVER_GAVE_UP_STALL_BRIEF / _COUNT / _ESCALATED (issue #600)
#
# Same shape as WORKER_DELIVER_COMPOSER_STALL_BRIEF/_COUNT/_ESCALATED above,
# for the one stuck-delivery shape that otherwise logs NOTHING at all, every
# sweep, forever: once WORKER_DELIVER_GAVE_UP[$issue]=1 (3 consecutive /quit
# timeouts), maybe_worker_deliver_brief's give-up gate returns immediately,
# before logging even a worker.deliver.skip — the one-time worker.deliver.
# giving_up WARNING already fired at the moment of the 3rd timeout is the
# only record, and issue #600's own incidents show that record going
# unnoticed for hours (a 🔴 PR sat on hold a full day in one case) while the
# window sits silently stuck. Issue #600's primary fix (worker_deliver_
# detect_claim now calling worker_deliver_record_success on a late success —
# see that function's header comment) closes the common case where the very
# /quit that caused the giving_up eventually lands anyway, but a genuinely
# dead session (a non-claude agent that never recognizes /quit at all, the
# Test 7 shape in tests/test-worker-deliver-brief.sh) never gets that late
# success and stays gave-up permanently by design — "the brief stays queued
# for a human to release manually" per WORKER_DELIVER_MAX_FAILURES' header
# comment. This tracker is the escalation half of that design: it does NOT
# retry anything (nothing here ever clears GAVE_UP — only a real success
# via worker_deliver_record_success does that), it only makes the ongoing
# stall surface again, loudly, if the one-time giving_up WARNING was missed
# and the SAME brief is still sitting unclaimed this many sweeps later.
# In-memory only, reset on a watcher restart, same contract as every other
# WORKER_DELIVER_* tracker.
declare -A WORKER_DELIVER_GAVE_UP_STALL_BRIEF=()
declare -A WORKER_DELIVER_GAVE_UP_STALL_COUNT=()
declare -A WORKER_DELIVER_GAVE_UP_STALL_ESCALATED=()

# worker_deliver_gave_up_stall_clear <issue>
#
# Same positive success-side cleanup as worker_deliver_composer_stall_clear
# above, for the gave-up-stall tracker. Folded into worker_deliver_record_
# success so a late success (issue #600) drops this bookkeeping too, not
# just GAVE_UP itself.
worker_deliver_gave_up_stall_clear() {
    local issue="$1"
    unset "WORKER_DELIVER_GAVE_UP_STALL_BRIEF[$issue]" "WORKER_DELIVER_GAVE_UP_STALL_COUNT[$issue]" "WORKER_DELIVER_GAVE_UP_STALL_ESCALATED[$issue]"
}

# worker_deliver_record_gave_up_stall <issue> <brief>
#
# Called every sweep maybe_worker_deliver_brief's give-up gate returns early
# (WORKER_DELIVER_GAVE_UP[$issue]=1) with a brief still genuinely pending.
# Same reset-on-new-brief, escalate-once-at-threshold shape as worker_
# deliver_record_composer_stall — see that function's header comment.
worker_deliver_record_gave_up_stall() {
    local issue="$1" brief="$2" count
    if [ "${WORKER_DELIVER_GAVE_UP_STALL_BRIEF[$issue]:-}" != "$brief" ]; then
        WORKER_DELIVER_GAVE_UP_STALL_BRIEF[$issue]="$brief"
        WORKER_DELIVER_GAVE_UP_STALL_COUNT[$issue]=0
        unset "WORKER_DELIVER_GAVE_UP_STALL_ESCALATED[$issue]"
    fi
    count=$(( ${WORKER_DELIVER_GAVE_UP_STALL_COUNT[$issue]:-0} + 1 ))
    WORKER_DELIVER_GAVE_UP_STALL_COUNT[$issue]=$count
    if [ "$count" -ge "$WORKER_DELIVER_GAVE_UP_STALL_THRESHOLD" ] && [ -z "${WORKER_DELIVER_GAVE_UP_STALL_ESCALATED[$issue]:-}" ]; then
        WORKER_DELIVER_GAVE_UP_STALL_ESCALATED[$issue]=1
        echo "[$(date +%T)] WARNING: worker iss-$issue gave up on automatic delivery $count sweeps ago (worker.deliver.giving_up) and the queued brief ($brief) is STILL sitting unclaimed — the session needs a human to attach and /quit manually; investigate with scripts/capture-worker.sh iss-$issue"
        log_event worker.deliver.gave_up_stalled "issue=$issue brief=$brief skips=$count"
        coord_inbox_write deliver_stall "$(printf 'Worker iss-%s: automatic delivery gave up (worker.deliver.giving_up) %s sweeps ago and the queued brief %s is STILL unclaimed.\n\nCheck: scripts/capture-worker.sh iss-%s\n\nThis window needs a human to attach and run /quit manually (or confirm the session is genuinely dead and restart it) — automatic delivery will not retry on its own unless a late effect of its earlier /quit attempts is observed.\n' "$issue" "$count" "$brief" "$issue")" || true
    fi
}

# WORKER_DELIVER_HARD_RESTART_SKIP_BRIEF (issue #659)
#
# Per-issue: the brief a worker.deliver.hard_restart_skip was last logged for,
# so a dirty worktree logs the skip once per brief, not every sweep.
declare -A WORKER_DELIVER_HARD_RESTART_SKIP_BRIEF=()

# worker_deliver_listener_busy <win> <wt_dir> (issue #1145)
#
# True (rc 0) when a /quit that did not free the brief within
# WORKER_DELIVER_END_TIMEOUT_SECS is nonetheless NOT ignored: claude already
# exited and the worker's listener is doing its post-agent work (the
# acceptance check, outcome write) before its claim_next_task. That work takes
# minutes, so the 15 s wait read it as "ignored /quit" and hard-restarted a
# live listener (losing the worker's context). Evidence of "listener busy":
# the pane's foreground is no longer an agent ("shell"), or a fresh
# <task_id>.check-claim dir exists under status/ (the check's own process can
# make the pane read "cli"). A claim older than WORKER_DELIVER_LISTENER_WAIT_SECS
# is stale (crashed check) and does not count.
worker_deliver_listener_busy() {
    local win="$1" wt_dir="$2" claims_only="${3:-}" claim mtime
    [ -n "$claims_only" ] || [ "$(worker_pane_state "$win")" != "shell" ] || return 0
    for claim in "$wt_dir"/.swarm/tasks/status/*.check-claim; do
        [ -d "$claim" ] || continue
        mtime="$(mtime_epoch "$claim")" || continue
        [ $(( $(date +%s) - mtime )) -lt "$WORKER_DELIVER_LISTENER_WAIT_SECS" ] && return 0
    done
    return 1
}

# worker_deliver_check_retry_active <wt_dir> <since_epoch> (issue #1301)
#
# True (rc 0) when the listener relaunched the agent for its check-failure
# retry after <since_epoch> (this delivery attempt's /quit). Right before
# dispatch_agent re-runs claude the listener (worker-listener.sh, "Check failed
# — retrying once") touches done/<task_id>.check.retry-started and moves
# done/<task_id>.check.log to .check.attempt1.log; by then the check-claim dir
# is gone and the pane reads "cli", so worker_deliver_listener_busy sees
# nothing. The marker covers a check with no log to move; for the log, ctime
# (not mtime) is the signal, because mv keeps a reused watcher log's old mtime
# but always bumps ctime. Anything older than the /quit, or than
# WORKER_DELIVER_LISTENER_WAIT_SECS, does not count.
worker_deliver_check_retry_active() {
    local wt_dir="$1" since="$2" f t now
    now="$(date +%s)"
    for f in "$wt_dir"/.swarm/tasks/done/*.check.retry-started "$wt_dir"/.swarm/tasks/done/*.check.attempt1.log; do
        [ -f "$f" ] || continue
        for t in "$(mtime_epoch "$f")" "$(ctime_epoch "$f")"; do
            [ -n "$t" ] || continue
            [ "$t" -ge "$since" ] && [ $(( now - t )) -lt "$WORKER_DELIVER_LISTENER_WAIT_SECS" ] && return 0
        done
    done
    return 1
}

# worker_deliver_hard_restart <issue> <wt_dir> <brief>
#
# Issue #659: a done worker whose session ignores /quit (an active /loop
# wakeup, or background agents still attached — fand-etl iss-1674/iss-1692)
# never claims its queued brief, and the old give-up gate only escalated.
# When the worktree is clean the session holds nothing worth keeping, so do
# what the coordinator did by hand: kill the window and container, then
# provision-worker.sh --wake the queued brief.
#
# Clean = no uncommitted files (git status --porcelain; .swarm/ is ignored)
# AND no commits missing from every remote (rev-list HEAD --not --remotes —
# works with no upstream configured). A dirty tree, unpushed commits or a git
# failure return 1 so the caller escalates exactly as before.
#
# The .swarm/sidelined marker (same file sideline-worker.sh writes) is written
# BEFORE the kill (an unwritable marker declines the restart, rc 1): if --wake is refused (caps, host load) or fails, the
# window is gone and no /quit sweep sees this issue anymore, so
# sideline_wake_pass retries it with its normal backoff; --wake removes the
# marker once the worker is up.
#
# Returns 0 when handled (restart attempted — result=ok or retry), 1 when
# the caller should fall through to the escalation.
worker_deliver_hard_restart() {
    local issue="$1" wt_dir="$2" brief="$3" reason="" porcelain unpushed
    # Off: silent, so the gate behaves byte-for-byte as before #659.
    [ "${WORKER_DELIVER_HARD_RESTART:-1}" = "1" ] || return 1
    if ! porcelain="$(git -C "$wt_dir" status --porcelain 2>/dev/null)"; then
        reason=git_failed
    elif [ -n "$porcelain" ]; then
        reason=dirty
    elif ! unpushed="$(git -C "$wt_dir" rev-list --count HEAD --not --remotes 2>/dev/null)"; then
        reason=git_failed
    elif [ "$unpushed" != "0" ]; then
        reason=unpushed
    fi
    # issue #1145: never kill a window whose listener is mid-check/outcome write.
    [ -n "$reason" ] || { worker_deliver_listener_busy "iss-$issue" "$wt_dir" claims_only && reason=listener_busy; }
    if [ -n "$reason" ]; then
        if [ "${WORKER_DELIVER_HARD_RESTART_SKIP_BRIEF[$issue]:-}" != "$brief" ]; then
            WORKER_DELIVER_HARD_RESTART_SKIP_BRIEF[$issue]="$brief"
            log_event worker.deliver.hard_restart_skip "issue=$issue brief=$brief reason=$reason"
        fi
        return 1
    fi

    echo "[$(date +%T)] worker iss-$issue ignored /quit ${WORKER_DELIVER_FAIL_COUNT[$issue]:-$WORKER_DELIVER_MAX_FAILURES} time(s) and its worktree is clean — hard-restarting it so the queued brief ($brief) is claimed..."
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would kill window iss-$issue + container, then provision-worker.sh --wake $issue"
        return 0
    fi
    # Marker FIRST: if it cannot be written, killing the window would leave no
    # window, a reset streak and nothing for sideline_wake_pass to retry, so the
    # brief would sit unclaimed with no alert. Decline instead; the caller then
    # escalates (deliver_stall) with the window still up.
    if ! { mkdir -p "$wt_dir/.swarm" && {
               printf 'sidelined_at=%s\n' "$(date -u +%Y%m%dT%H%M%SZ)"
               printf 'reason=deliver_hard_restart\n'
               printf 'capture=\n'
           } > "$wt_dir/.swarm/sidelined"; } 2>/dev/null; then
        if [ "${WORKER_DELIVER_HARD_RESTART_SKIP_BRIEF[$issue]:-}" != "$brief" ]; then
            WORKER_DELIVER_HARD_RESTART_SKIP_BRIEF[$issue]="$brief"
            log_event worker.deliver.hard_restart_skip "issue=$issue brief=$brief reason=marker_unwritable"
        fi
        return 1
    fi
    # issue #941 race: a slow /quit (the #437 case) can land after the caller's
    # own pending-brief check but before here (the git checks and marker write
    # above take time), letting the session claim the brief. Killing now would
    # destroy that fresh session and strand the brief in processing/. Re-check
    # as late as possible; if it was claimed, undo the marker and decline (rc 1,
    # so the caller records the late claim instead of treating it as handled).
    if ! worker_pending_brief "$wt_dir"; then
        rm -f "$wt_dir/.swarm/sidelined" 2>/dev/null || true
        log_event worker.deliver.hard_restart_skip "issue=$issue brief=$brief reason=claimed_before_kill"
        return 1
    fi
    tmux kill-window -t "$SESSION_NAME:iss-$issue" 2>/dev/null || true
    docker stop -t 10 "swarm-${SESSION_NAME}-iss-${issue}" >/dev/null 2>&1 || true

    local out rc=0 result=ok
    out="$("$PROVISION_WORKER" --wake "$issue" "$PROJECT_DIR" 2>&1)" || rc=$?
    if [ "$rc" != "0" ]; then
        result=retry
        echo "[$(date +%T)] hard restart of iss-$issue: provision-worker.sh --wake exited $rc (sideline_wake_pass will retry): $(printf '%s\n' "$out" | tail -3)"
    fi
    log_event worker.deliver.hard_restart "issue=$issue brief=$brief result=$result rc=$rc"
    # Fresh session either way: the old window's failure streak no longer applies.
    WORKER_DELIVER_PENDING_SEEN[$issue]=""
    worker_deliver_record_success "$issue"
    unset "WORKER_DELIVER_HARD_RESTART_SKIP_BRIEF[$issue]"
    return 0
}

# WORKER_DELIVER_PENDING_SEEN (issue #437)
#
# Cross-sweep bookkeeping keyed by issue: the pending brief's basename last
# observed while the window sat parked in "cli" state (empty string once
# nothing is pending). Only ever touched from worker_deliver_detect_claim,
# which maybe_worker_deliver_brief calls only after its own
# `[ "$state" = "cli" ]` gate — so a "busy" or "shell" sweep never reaches
# that call at all, and this tracker just holds its last cli-observed value
# unchanged straight through those sweeps rather than being cleared. In-memory
# only, same reset-on-restart contract as WORKER_DELIVER_LAST_FAIL et al above.
declare -A WORKER_DELIVER_PENDING_SEEN=()

# WORKER_DELIVER_TIMED_OUT_BRIEF (issue #437 self-review)
#
# Cross-sweep bookkeeping keyed by issue: the basename of the brief this
# script's OWN /quit injection most recently gave up waiting on (maybe_
# worker_deliver_brief's timeout branch below), kept until worker_deliver_
# detect_claim actually observes that exact brief leave inbox/ for
# processing/ — no matter how many sweeps later that turns out to be.
# Without this, only the very next sweep after a timeout was protected from
# misattributing a late-landing effect of our own /quit to a human's manual
# one (release=listener_claim_after_quit); a second or third late sweep
# would wrongly credit the human path. See worker_deliver_detect_claim's
# header comment for how this is consumed.
declare -A WORKER_DELIVER_TIMED_OUT_BRIEF=()

# worker_deliver_detect_claim <issue> <worktree-dir> <pane-state>
#
# The events-log stall this closes (issue #437): a 2026-09-19 delivery
# stall logged 1,812 worker.deliver.skip lines and nothing else, so once it
# finally cleared there was no record of WHETHER it cleared because this
# script's own /quit injection (below, "auto_deliver") finally succeeded,
# or because a human noticed and attached to run /quit by hand
# ("listener_claim_after_quit") — both leave the exact same end state (the
# brief moved out of inbox/), and only maybe_worker_deliver_brief's own
# synchronous wait loop can tell the two apart from the inside. This
# function is that outside observer: called on every sweep a window sits in
# "cli" state (mirroring exactly the scenario maybe_worker_deliver_brief
# itself gates on — a worker parked at rest with a brief genuinely queued),
# it remembers the pending brief's name and, if a PREVIOUSLY remembered
# brief has since vanished, logs the generic success event for it — unless
# maybe_worker_deliver_brief's own auto_deliver path already logged that
# exact transition itself (it clears WORKER_DELIVER_PENDING_SEEN on success
# before this function ever gets a chance to see the "vanished" half of the
# transition, so the two can never double-log the same delivery).
#
# Deliberately scoped to state="cli" only (never called for "shell"): a
# "shell" window is the listener's own idle poll loop already in control
# and self-healing onto new briefs as ordinary, un-ambiguous operation
# (issue #43) — logging every one of *those* routine claims as
# "listener_claim_after_quit" would be false attribution (no /quit, manual
# or otherwise, was ever involved) and would drown the genuinely-ambiguous
# recoveries this event exists to surface in noise from normal traffic.
#
# Self-review finding: "prior brief no longer pending" alone isn't proof it
# was actually claimed — a DRY_RUN=1 sweep (which intentionally never
# delivers anything) still records a $prior, and if the worktree's queue
# state is later disturbed some other way (an operator deleting the stale
# brief outright, a test fixture resetting inbox/) that same $prior would
# read as "vanished" with nothing to do with a real delivery. Requiring the
# exact brief to actually be sitting in processing/ — claim_next_task's own
# atomic mv target, which per worker_current_task_terminal()'s header
# comment stays populated for the task's entire in-flight lifetime — is
# cheap positive confirmation a genuine claim happened, not just an absence.
#
# Self-review finding (round 2): a vanished-and-now-claimed $prior is
# ambiguous between two causes — a human attaching and running /quit by
# hand, or this script's OWN earlier /quit finally taking effect after
# maybe_worker_deliver_brief's synchronous wait already gave up and logged
# worker.deliver.timeout. Checking WORKER_DELIVER_TIMED_OUT_BRIEF (set by
# that timeout branch) tells the two apart correctly no matter how many
# sweeps late the effect surfaces, instead of only the one sweep immediately
# following the timeout.
#
# issue #600: a late=1 success here is reached only AFTER worker_deliver_
# record_failure's 3rd consecutive timeout already set WORKER_DELIVER_
# GAVE_UP=1 for this issue (the ordinary sequence: timeout, timeout, timeout
# -> giving_up, THEN the late effect of that 3rd /quit finally lands and is
# observed here). Calling worker_deliver_record_success below — not just
# the composer/terminal-stall clears #436/#601 added — is what resets that
# GAVE_UP flag; without it, maybe_worker_deliver_brief's give-up gate stays
# tripped forever and silently skips every later sweep for this window, for
# every future queued brief, with zero worker.deliver.* events logged.
#
# issue #653 (coordinator review of #600): worker_deliver_record_success —
# and so the GAVE_UP/LAST_FAIL/FAIL_COUNT/TIMED_OUT_BRIEF reset — is scoped
# to the late=1 branch ONLY, not to listener_claim_after_quit. The two
# branches look like the same kind of "genuine delivery success" but are
# not interchangeable here: late=1 means THIS SCRIPT'S OWN earlier /quit is
# what finally worked, so re-arming automatic /quit delivery for this
# window is exactly correct. listener_claim_after_quit means a HUMAN
# manually ended the session — on a window whose agent never recognizes
# /quit at all (a non-claude agent, the Test 7/FAKE_REPL2 shape), clearing
# GAVE_UP there would buy three more live /quit injections into a pane that
# may take "/quit" as an ordinary prompt line, immediately followed by a
# fresh giving_up — worse than doing nothing, since before #600 that window
# stayed safely given-up after a human release and needed no further
# action. Only the composer/terminal-stall trackers (#436/#601) are cleared
# on the human-release path, same as before #600 — a human manually
# /quit-ing past a stuck composer or a task_not_terminal read does resolve
# those (they're not about retrying /quit), just not the give-up gate
# itself. Clearing WORKER_DELIVER_TIMED_OUT_BRIEF on this path would also be
# wrong on its own: a LATER, unrelated late arrival of the brief this script
# is still genuinely waiting on would then be misattributed to this
# unrelated human release instead of correctly recognized as
# release=auto_deliver late=1 above.
worker_deliver_detect_claim() {
    local issue="$1" wt_dir="$2" state="$3"
    local current="" prior
    [ "$state" = "cli" ] && current="$(basename "$(worker_pending_brief_path "$wt_dir")" 2>/dev/null || true)"
    prior="${WORKER_DELIVER_PENDING_SEEN[$issue]:-}"
    if [ -n "$prior" ] && [ "$prior" != "$current" ] && [ -e "$wt_dir/.swarm/tasks/processing/$prior" ]; then
        if [ -n "${WORKER_DELIVER_TIMED_OUT_BRIEF[$issue]:-}" ] && [ "$prior" = "${WORKER_DELIVER_TIMED_OUT_BRIEF[$issue]}" ]; then
            log_event worker.deliver.ok "issue=$issue brief=$prior release=auto_deliver late=1"
            worker_deliver_record_success "$issue"
        else
            log_event worker.deliver.ok "issue=$issue brief=$prior release=listener_claim_after_quit"
            # issue #436/#601, unchanged by #600/#653: a human manually
            # /quit-ing past a stuck composer or task_not_terminal read
            # still resolves those stalls — see header comment above for
            # why GAVE_UP/LAST_FAIL/FAIL_COUNT/TIMED_OUT_BRIEF must NOT also
            # be cleared here.
            worker_deliver_composer_stall_clear "$issue"
            worker_deliver_terminal_stall_clear "$issue"
        fi
    fi
    WORKER_DELIVER_PENDING_SEEN[$issue]="$current"
}

# maybe_worker_deliver_brief <window>
#
# Called by worker_compact_pass for each `iss-*` window on every
# WORKER_COMPACT_SCAN_SECS sweep (shares that loop rather than its own —
# see WORKER_AUTO_DELIVER's header comment). Fails open at every step: a
# missing precondition, unparseable pane text, or a timeout just leaves the
# window alone this cycle — the brief stays queued for the next sweep or a
# human.
maybe_worker_deliver_brief() {
    local win="$1" issue wt_dir
    issue="${win#iss-}"
    [[ "$issue" =~ ^[0-9]+$ ]] || return 0
    wt_dir="$(own_wt_dir_for_issue "$issue")" || return 0

    local state
    state="$(worker_pane_state "$win")" || state="absent"
    # "shell": the listener's own idle bash loop is normally in control and
    # self-heals onto a new brief on its own (run_idle_shell/poll_for_brief,
    # issue #43) — but only once something redraws that bash prompt (a
    # keypress, a command). A session parked there fully unattended never
    # gets that redraw, so a brief can sit invisibly forever (issue #559).
    # Never inject a keystroke here (no reliable way to confirm the shell's
    # own input line is actually empty, unlike the claude-TUI composer
    # checks below) — just track the stall and escalate once it crosses
    # WORKER_DELIVER_SHELL_STALL_THRESHOLD sweeps. worker_deliver_detect_
    # claim is deliberately still never called for "shell" (see its own
    # header comment) — this is a parallel, independent tracker.
    if [ "$state" = "shell" ]; then
        local shell_brief
        shell_brief="$(basename "$(worker_pending_brief_path "$wt_dir")" 2>/dev/null || true)"
        if [ -n "$shell_brief" ]; then
            worker_deliver_record_shell_stall "$issue" "$shell_brief"
        else
            unset "WORKER_DELIVER_SHELL_STALL_BRIEF[$issue]" "WORKER_DELIVER_SHELL_STALL_COUNT[$issue]" "WORKER_DELIVER_SHELL_STALL_ESCALATED[$issue]"
        fi
        return 0
    fi
    # "absent": no such window — nothing to do.
    [ "$state" = "cli" ] || return 0

    worker_deliver_detect_claim "$issue" "$wt_dir" "$state"

    local brief_before
    brief_before="$(basename "$(worker_pending_brief_path "$wt_dir")" 2>/dev/null || true)"
    [ -n "$brief_before" ] || return 0

    # Self-review finding: never end a session whose CURRENT task hasn't
    # positively confirmed finishing — see worker_current_task_terminal()'s
    # header comment for the false-completion bug this originally guarded
    # against (a `blocked` worker awaiting a decision looks identical to a
    # finished one from pane state alone) and for why, per issue #578,
    # `blocked` now counts as confirmed too: write_outcome() already
    # records a session ended while `blocked` as outcome=err/worker-
    # blocked, so ending it here to deliver a requeue.sh follow-up (the
    # unblock path prompts/coordinator.md documents) is safe. A status
    # file in any OTHER non-terminal state (or no status file yet) still
    # blocks delivery below.
    if ! worker_current_task_terminal "$wt_dir"; then
        log_event worker.deliver.skip "issue=$issue reason=task_not_terminal"
        worker_deliver_record_terminal_stall "$issue" "$brief_before"
        return 0
    fi
    worker_deliver_terminal_stall_clear "$issue"

    if [ "${WORKER_DELIVER_GAVE_UP[$issue]:-0}" = "1" ]; then
        # issue #600: the one-time giving_up WARNING already fired, but
        # that alone goes unnoticed for hours if nothing re-surfaces it —
        # escalate again, once, if the SAME brief is still stuck here many
        # sweeps later. Never clears GAVE_UP itself: only a real success
        # (worker_deliver_record_success, via worker_deliver_detect_claim's
        # late-success path above) does that.
        # issue #659: a clean worktree is hard-restarted instead of escalated.
        worker_deliver_hard_restart "$issue" "$wt_dir" "$brief_before" && return 0
        worker_deliver_record_gave_up_stall "$issue" "$brief_before"
        return 0
    fi

    local bo_now bo_last_fail
    bo_now=$(date +%s)
    bo_last_fail="${WORKER_DELIVER_LAST_FAIL[$issue]:-0}"
    if [ "$bo_last_fail" -gt 0 ] && [ $(( bo_now - bo_last_fail )) -lt "$WORKER_DELIVER_BACKOFF_SECS" ]; then
        log_event worker.deliver.skip "issue=$issue reason=backoff remaining=$(( WORKER_DELIVER_BACKOFF_SECS - (bo_now - bo_last_fail) ))s"
        return 0
    fi

    if worker_pane_busy "$win"; then
        log_event worker.deliver.skip "issue=$issue reason=pane_busy"
        worker_deliver_record_busy_stall "$issue" "$brief_before" "$win"
        return 0   # never interrupt a live turn — see docs/tmux-as-channel.md
    fi
    worker_deliver_busy_stall_clear "$issue"

    # Self-review finding: a WORKER_HEADLESS=1 worker's `claude -p` run
    # renders no interactive TUI chrome at all — worker_pane_busy() never
    # matches it (no "(esc to interrupt)"/spinner), so worker_pane_state()
    # reads "cli" for its entire, possibly still-running, duration with no
    # busy signal to gate on. maybe_worker_compact is structurally immune to
    # this (it already requires worker_pane_ctx_used() to parse a real
    # statusline before doing anything); give this feature the same
    # protection rather than relying solely on compact_composer_clear()'s
    # last-rendered-line check below, which can coincidentally read as
    # "empty" for one poll between two lines of a live `-p` run's plain
    # stdout — nowhere near proof of an actual idle interactive composer.
    # statusline-with-context.sh's "ctx: <used>/<total> (<pct>%)" only
    # renders inside the interactive TUI, never in -p's plain output, so
    # requiring it here is a cheap, already-tested structural gate against
    # ever touching a live headless run (worst case without it: a wasted
    # WORKER_DELIVER_END_TIMEOUT_SECS wait and a false backoff — not outcome
    # corruption, since headless workers write done/*.json themselves the
    # normal way — but free to close outright).
    if ! worker_pane_ctx_used "$win" >/dev/null 2>&1; then
        log_event worker.deliver.skip "issue=$issue reason=no_ctx_parsed"
        return 0
    fi

    # issue #313's constraint: a composer holding unsubmitted text (an
    # observed dimmed suggestion on one parked pane) must never be pasted
    # over — pasting "/quit" into it would produce garbled, unpredictable
    # input rather than a clean exit command.
    local target="$SESSION_NAME:$win.0"
    if ! compact_composer_clear "$target"; then
        log_event worker.deliver.skip "issue=$issue reason=composer_not_clear"
        worker_deliver_record_composer_stall "$issue" "$brief_before"
        return 0
    fi

    echo "[$(date +%T)] worker $win has a brief waiting in inbox/ but its agent session is parked at rest — ending the session (/quit) so its listener claims it..."
    log_event worker.deliver.attempt "issue=$issue"

    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would inject /quit into $target to release the parked session back to worker-listener.sh"
        return 0
    fi

    # Same load-buffer + paste-buffer -d + settle + Enter + resubmit-check
    # mechanism as maybe_worker_compact's /compact injection; own buffer
    # name so a concurrent compact/deliver pass across windows can't clobber
    # each other's buffer content.
    local tmp_quit quit_epoch
    tmp_quit=$(mktemp) || { log_event worker.deliver.skip "issue=$issue reason=mktemp_failed"; return 0; }
    printf '/quit' > "$tmp_quit" 2>/dev/null || true
    # issue #1301: stamp BEFORE the paste; a retry marker the listener writes
    # right after claude exits must not predate this (the settle sleeps follow).
    quit_epoch="$(date +%s)"
    tmux load-buffer -b "llm-worker-deliver-$issue" "$tmp_quit" 2>/dev/null || true
    tmux paste-buffer -b "llm-worker-deliver-$issue" -t "$target" -d 2>/dev/null || true
    rm -f "$tmp_quit" 2>/dev/null || true

    sleep "$COMPACT_SUBMIT_SETTLE_SECS"
    tmux send-keys -t "$target" Enter 2>/dev/null || true
    sleep "$COMPACT_SUBMIT_SETTLE_SECS"
    if ! compact_confirm_submitted "$target" "$WORKER_COMPACT_BUSY_PATTERN" "/quit"; then
        log_event worker.deliver.resubmit "issue=$issue"
        tmux send-keys -t "$target" Enter 2>/dev/null || true
    fi

    # issue #344: polling worker_pane_state for "cli" -> "shell" misses a
    # NORMAL SUCCESS. After /quit, worker-listener.sh's claim_next_task()
    # atomically moves the brief out of inbox/ into processing/ and
    # dispatch_agent() re-launches claude within the same iteration — well
    # inside WORKER_DELIVER_END_TIMEOUT_SECS — so the pane can go
    # cli -> shell -> cli again entirely between two WORKER_DELIVER_POLL_SECS
    # polls, and this loop would then see "cli" on every single poll, time
    # out, and (worst case) run compact_retract_queued's Escape/BSpace
    # against the just-relaunched session's live first turn — keystroke
    # injection into a running agent, exactly what docs/tmux-as-channel.md
    # exists to prevent. worker_pending_brief() going false is the fix:
    # claim_next_task's mv is atomic, so it can never be missed the way a
    # same-poll-window pane-state flap can, and it's true success — the
    # brief left inbox/ — independent of whatever the pane happens to be
    # rendering at that instant.
    local waited=0 listener_busy_logged="" busy_seen_at=""
    while worker_pending_brief "$wt_dir"; do
        sleep "$WORKER_DELIVER_POLL_SECS"
        waited=$((waited + WORKER_DELIVER_POLL_SECS))
        # issue #1145: past the base wait, keep waiting while the listener is
        # demonstrably alive and busy (claude exited; check/outcome running).
        # Only a session still ignoring /quit falls through to timeout.
        # issue #1301: a check-retry agent session is interactive and parks at
        # its prompt, so it is not waited on (that would hold the whole sweep
        # for up to WORKER_DELIVER_LISTENER_WAIT_SECS): leave without timeout,
        # keystrokes, restart or failure; a later sweep delivers once it rests.
        if worker_deliver_check_retry_active "$wt_dir" "$quit_epoch"; then
            log_event worker.deliver.skip "issue=$issue reason=check_retry_session waited=${waited}s"
            return 0
        fi
        # Every busy poll restarts a grace window (busy_seen_at) that must
        # elapse before a timeout: the claim dir goes away before
        # claim_next_task's mv.
        if [ "$waited" -lt "$WORKER_DELIVER_LISTENER_WAIT_SECS" ] &&
           worker_deliver_listener_busy "$win" "$wt_dir"; then
            busy_seen_at="$waited"
            if [ "$waited" -ge "$WORKER_DELIVER_END_TIMEOUT_SECS" ]; then
                if [ -z "${listener_busy_logged:-}" ]; then
                    listener_busy_logged=1
                    log_event worker.deliver.extend "issue=$issue waited=${waited}s reason=listener_busy"
                fi
                continue
            fi
        fi
        if [ -n "$busy_seen_at" ] && [ "$waited" -lt "$WORKER_DELIVER_LISTENER_WAIT_SECS" ] &&
           [ $(( waited - busy_seen_at )) -lt "$WORKER_DELIVER_BUSY_GRACE_SECS" ]; then
            continue   # busy just ended: give claim_next_task time to move the brief
        fi
        if [ "$waited" -ge "$WORKER_DELIVER_END_TIMEOUT_SECS" ]; then
            # Final re-check right at the boundary: the mv could land in the
            # gap between the loop's last poll and this instant. Never let a
            # last-second success get recorded as a timeout, and never let
            # compact_retract_queued fire against a session that already
            # moved on to the delivered brief (fix part 2 — the retract path
            # must not fire once delivery has actually succeeded).
            if ! worker_pending_brief "$wt_dir"; then
                break
            fi
            log_event worker.deliver.timeout "issue=$issue waited=${waited}s"
            if compact_composer_clear "$target"; then
                log_event worker.deliver.delivered_as_text "issue=$issue"
            else
                compact_retract_queued "$target" worker.deliver "issue=$issue" "$WORKER_COMPACT_BUSY_PATTERN" || true
            fi
            worker_deliver_record_failure "$issue"
            # issue #941: a finished session that ignored /quit once is not going
            # to honor it on retry; with a clean worktree, restart it now instead
            # of waiting out WORKER_DELIVER_MAX_FAILURES timeouts plus backoff.
            # The brief-still-queued re-check lives inside worker_deliver_hard_restart,
            # right before the kill (a late /quit may let the listener claim it).
            if [ "${WORKER_DELIVER_FAIL_COUNT[$issue]:-0}" -ge "$WORKER_DELIVER_HARD_RESTART_AFTER" ]; then
                worker_deliver_hard_restart "$issue" "$wt_dir" "$brief_before" && return 0
            fi
            # Self-review finding (issue #437): if this /quit's effect lands
            # LATE — just past this timeout, e.g. a slow-to-render CLI
            # finally processing it a beat after we gave up waiting — a
            # future cli-state sweep's worker_deliver_detect_claim would
            # otherwise see $brief_before vanish and, with nothing to say
            # otherwise, misattribute this script's own (merely late)
            # success to release=listener_claim_after_quit. Recording it
            # here (rather than blindly clearing WORKER_DELIVER_PENDING_SEEN,
            # which only protected the very next sweep — see that tracker's
            # header comment) lets detect_claim correctly credit
            # release=auto_deliver whenever this exact brief's departure is
            # finally observed, however many sweeps late that is.
            WORKER_DELIVER_TIMED_OUT_BRIEF[$issue]="$brief_before"
            return 0
        fi
    done

    echo "[$(date +%T)] worker $win session ended (${waited}s) — its listener claimed the pending brief."
    log_event worker.deliver.ended "issue=$issue waited=${waited}s"
    log_event worker.deliver.ok "issue=$issue brief=$brief_before release=auto_deliver waited=${waited}s"
    # Clears the transition worker_deliver_detect_claim would otherwise see
    # on its NEXT sweep (prior=$brief_before, current=empty) — this success
    # is already fully attributed above; without this, that next sweep
    # would log the exact same delivery a second time as
    # release=listener_claim_after_quit.
    WORKER_DELIVER_PENDING_SEEN[$issue]=""
    worker_deliver_record_success "$issue"
}

# WORKER_COMPACT_LAST_FAIL / WORKER_COMPACT_FAIL_COUNT / WORKER_COMPACT_GAVE_UP
# (issue #252)
#
# Per-window backoff bookkeeping, keyed by issue number. In-memory
# associative arrays, not files — exactly like ORPHAN_PR_LOGGED and
# LAST_AUTO_COMPACT_POLL_TRIGGER elsewhere in this file: only ever read/
# written from run_worker_compact_loop's own dedicated background process,
# so a same-process global is sufficient, and a watcher restart correctly
# clears all three and gives every window a fresh start.
declare -A WORKER_COMPACT_LAST_FAIL=()
declare -A WORKER_COMPACT_FAIL_COUNT=()
declare -A WORKER_COMPACT_GAVE_UP=()

# worker_compact_record_failure <issue>
#
# Called after a maybe_worker_compact attempt ends in `timeout` (either
# phase) or `ineffective` — the two verdicts that mean the injection
# didn't do what it was supposed to (see WORKER_COMPACT_BACKOFF_SECS'
# header comment for the runtime-log evidence this fixes). Records the
# failure timestamp (starts the WORKER_COMPACT_BACKOFF_SECS cooldown) and
# bumps the consecutive-failure count; once that count reaches
# WORKER_COMPACT_MAX_FAILURES, gives up on this window for good — one loud
# warning, then silence (see the WORKER_COMPACT_GAVE_UP check at the top of
# maybe_worker_compact).
worker_compact_record_failure() {
    local issue="$1" now count
    now=$(date +%s)
    WORKER_COMPACT_LAST_FAIL[$issue]=$now
    count=$(( ${WORKER_COMPACT_FAIL_COUNT[$issue]:-0} + 1 ))
    WORKER_COMPACT_FAIL_COUNT[$issue]=$count
    if [ "$count" -ge "$WORKER_COMPACT_MAX_FAILURES" ]; then
        WORKER_COMPACT_GAVE_UP[$issue]=1
        echo "[$(date +%T)] WARNING: worker iss-$issue failed /compact $count times in a row (timeout or ineffective every attempt) — giving up on this window; investigate why the injection isn't taking effect before it repeats"
        log_event worker.compact.giving_up "issue=$issue failures=$count"
    fi
}

# worker_compact_record_success <issue>
#
# Called after a compaction that neither timed out nor came back
# ineffective — a real success, so any prior backoff/near-give-up state no
# longer applies and is cleared.
worker_compact_record_success() {
    local issue="$1"
    unset "WORKER_COMPACT_LAST_FAIL[$issue]" "WORKER_COMPACT_FAIL_COUNT[$issue]" "WORKER_COMPACT_GAVE_UP[$issue]"
}

# maybe_worker_compact <window>
#
# Per-window counterpart to maybe_auto_compact, called by worker_compact_pass
# below for each `iss-*` window on every WORKER_COMPACT_SCAN_SECS sweep.
# Fails open at every step, exactly like maybe_auto_compact — a missing
# precondition, unparseable pane text, or either timeout just returns 0 and
# leaves the worker alone this cycle. This is purely an optimization; it
# never blocks or otherwise gates the worker's own progress.
maybe_worker_compact() {
    local win="$1" issue wt_dir
    issue="${win#iss-}"
    [[ "$issue" =~ ^[0-9]+$ ]] || return 0
    wt_dir="$(own_wt_dir_for_issue "$issue")" || return 0

    local state
    state="$(worker_pane_state "$win")" || state="absent"
    [ "$state" = "cli" ] || return 0   # parked at a bash prompt, or gone — nothing live to compact

    if worker_task_done "$win" "$wt_dir"; then
        log_skip worker.compact.skip "$issue" "issue=$issue reason=task_done"
        return 0   # about to be reaped, or just finished — see worker_task_done's header comment
    fi

    if [ "${WORKER_COMPACT_GAVE_UP[$issue]:-0}" = "1" ]; then
        return 0   # already logged the one worker.compact.giving_up warning — stay silent from here on
    fi

    local bo_now bo_last_fail
    bo_now=$(date +%s)
    bo_last_fail="${WORKER_COMPACT_LAST_FAIL[$issue]:-0}"
    if [ "$bo_last_fail" -gt 0 ] && [ $(( bo_now - bo_last_fail )) -lt "$WORKER_COMPACT_BACKOFF_SECS" ]; then
        log_skip worker.compact.skip "$issue" "issue=$issue reason=backoff remaining=$(( WORKER_COMPACT_BACKOFF_SECS - (bo_now - bo_last_fail) ))s"
        return 0
    fi

    if worker_pane_busy "$win"; then
        log_skip worker.compact.skip "$issue" "issue=$issue reason=pane_busy"
        return 0   # don't race a live turn — see docs/tmux-as-channel.md on send-keys races
    fi

    local used
    used="$(worker_pane_ctx_used "$win")" || {
        log_skip worker.compact.skip "$issue" "issue=$issue reason=no_ctx_parsed"
        return 0
    }

    local base_threshold wrapup_threshold
    read -r base_threshold wrapup_threshold < <(worker_compact_effective_threshold "$win")
    local threshold="$base_threshold" wrapup=0
    if worker_has_open_pr "$wt_dir"; then
        threshold="$wrapup_threshold"
        wrapup=1
    fi

    [ "$used" -ge "$threshold" ] || return 0   # under threshold — the common case

    # issue #296: worker-side twin of maybe_auto_compact's window-confirmation
    # guard above — see AUTO_COMPACT_REQUIRE_WINDOW's header comment for the
    # incident and design rationale (including why this deliberately does
    # NOT re-check the computed threshold's percentage-of-window once the
    # window WAS parsed), and WORKER_COMPACT_REQUIRE_WINDOW's for why this
    # specific branch is unreachable in practice today. Refuses only when
    # worker_pane_ctx_window() — the SAME helper
    # worker_compact_effective_threshold() already called above — can't
    # parse a window size at all, meaning that threshold ALSO fell back to
    # the flat WORKER_COMPACT_THRESHOLD_TOKENS default.
    # WORKER_COMPACT_REQUIRE_WINDOW=0 disables this check.
    if [ "$WORKER_COMPACT_REQUIRE_WINDOW" = "1" ] && ! worker_pane_ctx_window "$win" >/dev/null 2>&1; then
        log_skip worker.compact.skip "$issue" "issue=$issue reason=no_window_for_floor"
        return 0
    fi

    echo "[$(date +%T)] worker $win context at ${used} tokens (>= ${threshold}, wrapup=$wrapup) — compacting before next turn..."
    log_event worker.compact "issue=$issue used=$used threshold=$threshold wrapup=$wrapup"

    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would inject /compact into $SESSION_NAME:$win, wait for it to finish, then nudge to continue"
        return 0
    fi

    # Buffer names scoped per-issue (unlike the coordinator's single
    # llm-coord-autocompact buffer) — worker_compact_pass may be mid-sweep
    # across several windows, and tmux buffer names are session-global, so
    # a shared name would race between concurrent windows' load/paste pairs.
    local tmp_compact
    tmp_compact=$(mktemp) || { log_skip worker.compact.skip "$issue" "issue=$issue reason=mktemp_failed"; return 0; }
    printf '/compact' > "$tmp_compact" 2>/dev/null || true
    tmux load-buffer -b "llm-worker-autocompact-$issue" "$tmp_compact" 2>/dev/null || true
    tmux paste-buffer -b "llm-worker-autocompact-$issue" -t "$SESSION_NAME:$win.0" -d 2>/dev/null || true
    rm -f "$tmp_compact" 2>/dev/null || true

    # issue #290: same autocomplete-menu race as maybe_auto_compact's
    # injection (see that function's comment) — settle, submit, verify,
    # retry once if the composer still holds the pasted text.
    sleep "$COMPACT_SUBMIT_SETTLE_SECS"
    tmux send-keys -t "$SESSION_NAME:$win.0" Enter 2>/dev/null || true
    sleep "$COMPACT_SUBMIT_SETTLE_SECS"
    if ! compact_confirm_submitted "$SESSION_NAME:$win.0" "$WORKER_COMPACT_BUSY_PATTERN" "/compact"; then
        log_event worker.compact.resubmit "issue=$issue"
        tmux send-keys -t "$SESSION_NAME:$win.0" Enter 2>/dev/null || true
    fi

    # Wait for compaction to actually start (busy indicator appears).
    local waited=0
    while ! worker_pane_busy "$win"; do
        sleep "$WORKER_COMPACT_POLL_SECS"
        waited=$((waited + WORKER_COMPACT_POLL_SECS))
        if [ "$waited" -ge "$WORKER_COMPACT_START_TIMEOUT_SECS" ]; then
            log_event worker.compact.timeout "issue=$issue phase=start waited=${waited}s"
            # issue #292 — see maybe_auto_compact's twin check (this file's
            # COMPACT_REPLAY_PATTERN header comment has the full forensics):
            # an already-empty composer here means nothing is left to
            # retract — most likely the injected /compact was delivered as a
            # plain chat message rather than executed as a slash command.
            if compact_composer_clear "$SESSION_NAME:$win.0"; then
                log_event worker.compact.delivered_as_text "issue=$issue"
            else
                compact_retract_queued "$SESSION_NAME:$win.0" worker.compact "issue=$issue" "$WORKER_COMPACT_BUSY_PATTERN" || true
            fi
            worker_compact_record_failure "$issue"
            return 0
        fi
    done

    # Now wait for it to finish (busy indicator clears).
    waited=0
    while worker_pane_busy "$win"; do
        sleep "$WORKER_COMPACT_POLL_SECS"
        waited=$((waited + WORKER_COMPACT_POLL_SECS))
        if [ "$waited" -ge "$WORKER_COMPACT_FINISH_TIMEOUT_SECS" ]; then
            log_event worker.compact.timeout "issue=$issue phase=finish waited=${waited}s"
            worker_compact_record_failure "$issue"
            return 0
        fi
    done

    echo "[$(date +%T)] worker $win compaction done (${waited}s) — nudging to continue"
    log_event worker.compact.done "issue=$issue waited=${waited}s"

    # Poll for the pane to show SOME parseable ctx reading post-compaction,
    # rather than trusting a fixed sleep — the statusline's render cadence
    # isn't guaranteed to land within any fixed window. This is NOT quite
    # the same freshness test as maybe_auto_compact's probe-mtime loop:
    # pane text carries no mtime, so there's no way to tell "genuinely
    # re-rendered with an unchanged value" from "stale leftover frame" —
    # the busy indicator having just cleared (confirmed above) is the only
    # freshness evidence available, and the first sleep in this loop is
    # deliberately BEFORE the first read to give that redraw a moment to
    # land. Any parseable value ends the wait; only the total absence of
    # one within the timeout counts as inconclusive (verify_skip) — an
    # unchanged-but-parseable value is treated as evidence the compact
    # didn't help (ineffective), same verdict maybe_auto_compact reaches
    # when its mtime-fresh probe shows an unchanged value.
    #
    # issue #292: also watch for the CLI's own post-compact continuation
    # replaying this same /compact prompt (see COMPACT_REPLAY_PATTERN's
    # header comment) — a harmless, immediate "Not enough messages to
    # compact." rejection unrelated to whether THIS compaction worked.
    # issue #292 self-review: only trusted when the finish-phase "waited"
    # above cleared COMPACT_REPLAY_MIN_REAL_SECS — otherwise the injected
    # /compact may simply have been rejected OUTRIGHT (identical pane text,
    # identical brief busy-then-idle shape) and never compacted anything at
    # all; see COMPACT_REPLAY_MIN_REAL_SECS's header comment.
    local verify_waited=0 used_after="" replayed=0
    while [ "$verify_waited" -lt "$WORKER_COMPACT_VERIFY_TIMEOUT_SECS" ]; do
        sleep "$WORKER_COMPACT_POLL_SECS"
        verify_waited=$((verify_waited + WORKER_COMPACT_POLL_SECS))
        if compact_replay_detected "$SESSION_NAME:$win.0"; then
            replayed=1
        fi
        used_after="$(worker_pane_ctx_used "$win")" && break
        used_after=""
    done

    if [ "$replayed" = "1" ] && [ "$waited" -ge "$COMPACT_REPLAY_MIN_REAL_SECS" ]; then
        log_event worker.compact.replayed "issue=$issue before=$used"
        # issue #292 self-review: the replay only ever fires after this
        # attempt's OWN busy indicator was already confirmed to start and
        # clear above — a real compaction genuinely ran; the replay is just
        # noise in the verify comparison, not evidence of failure. Treating
        # it as a no-verdict (neither success nor failure) would leave a
        # stale WORKER_COMPACT_FAIL_COUNT from an EARLIER, unrelated attempt
        # uncleared, letting it tip into worker.compact.giving_up (#252) one
        # failure early despite this attempt having worked.
        worker_compact_record_success "$issue"
    elif [ -z "$used_after" ]; then
        log_event worker.compact.verify_skip "issue=$issue reason=ctx_not_refreshed waited=${verify_waited}s"
        # Inconclusive, not a confirmed failure — no backoff/failure-count
        # bump either way; see WORKER_COMPACT_BACKOFF_SECS's header comment.
    elif [ "$used_after" -ge "$used" ]; then
        echo "[$(date +%T)] WARNING: worker $win context did not drop after /compact (before=$used after=$used_after) — the injected command may not have been recognized as a slash command; investigate before this repeats every sweep"
        log_event worker.compact.ineffective "issue=$issue before=$used after=$used_after"
        worker_compact_record_failure "$issue"
    else
        worker_compact_record_success "$issue"
    fi

    # /compact leaves the agent idle with a summarized context — without a
    # nudge it would just sit at the prompt indefinitely instead of
    # resuming work. Same injection mechanism as /compact itself, just a
    # different buffer name (avoids clobbering the one still in flight
    # above on some backend that reuses buffer content after paste).
    local tmp_nudge
    tmp_nudge=$(mktemp) || return 0
    printf '%s' "$WORKER_COMPACT_NUDGE_PROMPT" > "$tmp_nudge" 2>/dev/null || true
    tmux load-buffer -b "llm-worker-nudge-$issue" "$tmp_nudge" 2>/dev/null || true
    tmux paste-buffer -b "llm-worker-nudge-$issue" -t "$SESSION_NAME:$win.0" -d 2>/dev/null || true
    tmux send-keys -t "$SESSION_NAME:$win.0" Enter 2>/dev/null || true
    rm -f "$tmp_nudge" 2>/dev/null || true
}

# worker_compact_pass
#
# Enumerates every `iss-*` window in the session and runs
# maybe_worker_deliver_brief then maybe_worker_compact against each (issue
# #313 folded parked-brief delivery into this same sweep rather than giving
# it a dedicated loop — same per-window capture-pane cost either feature
# would pay alone, and delivery is cheap/fast-path in the common case where
# nothing is queued). Called from run_worker_compact_loop's own dedicated
# background process on its own WORKER_COMPACT_SCAN_SECS interval — kept
# separate from run_watch_timer_loop's tighter status/PR-poll loop because a
# single compaction can block for minutes; see that function's header
# comment for the full rationale. A missing session (no workers provisioned
# yet) or zero iss-* windows is the common case and simply no-ops — this
# always fails open, same as every other pass in this file. Either feature
# can be disabled independently (WORKER_AUTO_COMPACT / WORKER_AUTO_DELIVER)
# without affecting the other.
worker_compact_pass() {
    { [ "$WORKER_AUTO_COMPACT" = "1" ] || [ "$WORKER_AUTO_DELIVER" = "1" ]; } || return 0
    tmux has-session -t "$SESSION_NAME" 2>/dev/null || return 0

    local windows win
    windows="$(tmux list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null | grep '^iss-' || true)"
    [ -n "$windows" ] || return 0

    while IFS= read -r win; do
        [ -n "$win" ] || continue
        [ "$WORKER_AUTO_DELIVER" = "1" ] && maybe_worker_deliver_brief "$win"
        [ "$WORKER_AUTO_COMPACT" = "1" ] && maybe_worker_compact "$win"
    done <<< "$windows"
}

# coord_inbox_write <kind> <content>
#
# (issue #430) Durably records one wake payload to COORD_INBOX_DIR as its
# own <UTC-timestamp>-<kind>-<pid>-<rand>.md file — atomic mktemp (inside
# the dir, WITHOUT the .md suffix, so a glob on *.md never matches a
# half-written temp file) + mv, same convention the worker outbox uses.
# Unconditional and independent of debounce/defer state: called before any
# doorbell decision is made, so the payload is on disk even if the doorbell
# itself is about to be skipped (debounce), deferred (busy pane / dirty
# composer), or fails to submit — the exact gap that let a
# coord.wake.submit_failed wake's content exist "nowhere but the failed
# paste" before this issue (see this file's header comment). Failure here
# is logged but non-fatal — an inbox write that can't land shouldn't also
# block the doorbell attempt that follows it.
#
# (issue #461) Also drops a same-named marker under COORD_INBOX_SELF_DIR —
# see that var's header comment for why on_inbox_drop needs it. The marker
# is touched BEFORE the mv, not after: on_inbox_drop runs in a separate
# process (the inotify reader, or run_poll's own scan tick), and that
# process can observe the final .md file (the inotify moved_to event, or
# just finding it on the next poll) before this process gets to a
# post-mv touch — there is no cross-process ordering guarantee the other
# way. Touching first means the marker is always on disk no later than the
# file a consumer could possibly see, at the cost of a marker very briefly
# existing with no corresponding .md file yet (on_inbox_drop never looks
# for a marker except in response to seeing the .md file itself, so that
# window is never observed). Best-effort like the write itself: a lost
# marker only means this file's own arrival gets treated as if it were an
# external drop (one extra, harmless debounce-covered wake re-check under
# the default DEBOUNCE_SECS), not a correctness problem.
# coord_meta <key=value>... -> one-line JSON of the non-empty pairs (issue #1141).
# issue/pr/prNumber-ish keys become numbers, prs/issues take "1,2,3" -> [1,2,3],
# everything else stays a string. cminder-events.sh sends these as payload fields
# so corpusminder never regex-parses the note text for them.
coord_meta() {
    local a args=() k v
    for a in "$@"; do
        k="${a%%=*}"; v="${a#*=}"
        [ -n "$v" ] || continue
        case "$k" in
            issue|pr) [[ "$v" =~ ^[0-9]+$ ]] || continue; args+=(--argjson "$k" "$v") ;;
            prs|issues) [[ "$v" =~ ^[0-9]+(,[0-9]+)*$ ]] || continue; args+=(--argjson "$k" "[$v]") ;;
            *) args+=(--arg "$k" "$v") ;;
        esac
    done
    jq -nc '$ARGS.named' "${args[@]}" 2>/dev/null || echo '{}'
}

coord_inbox_write() {
    local kind="$1" content="$2" meta="${3:-}" tmp final marker stale_marker stale_note
    mkdir -p "$COORD_INBOX_DIR" "$COORD_INBOX_PROCESSED_DIR" "$COORD_INBOX_SELF_DIR" 2>/dev/null || true
    # A marker whose .md file on_inbox_drop never got to see (the watcher
    # exited right after this write, or wasn't running at all) would
    # otherwise sit forever — sweep anything old enough to plausibly be
    # such an orphan. Age alone isn't sufficient, though (self-review on
    # this issue's own PR): a note can legitimately sit unarchived for
    # over an hour — the #461 incident itself ran 2h23m — so deleting a
    # marker just because it's old would let a later tick redecide a
    # STILL-pending note's wake a second time, breaking the one-decision-
    # per-file promise on_inbox_drop exists to keep. Only delete a marker
    # whose note is actually gone (archived to processed/, or otherwise
    # removed) — that pairing, not age by itself, is what makes it safe.
    while IFS= read -r stale_marker; do
        [ -n "$stale_marker" ] || continue
        stale_note="$COORD_INBOX_DIR/$(basename "$stale_marker" .self)"
        [ -e "$stale_note" ] && continue
        rm -f "$stale_marker" 2>/dev/null || true
    done < <(find "$COORD_INBOX_SELF_DIR" -maxdepth 1 -name '*.self' -mmin +60 -print 2>/dev/null)
    # issue #1141: sidecars outlive their note's archive move; age them out here too.
    find "$COORD_INBOX_DIR" -maxdepth 1 -name '*.meta.json' -type f -mtime +14 -delete 2>/dev/null || true
    tmp="$(mktemp "$COORD_INBOX_DIR/.tmp.coord-inbox.XXXXXX" 2>/dev/null)" || return 1
    printf '%s\n' "$content" > "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
    final="$COORD_INBOX_DIR/$(date -u +%Y%m%dT%H%M%SZ)-${kind}-$$-${RANDOM}.md"
    marker="$COORD_INBOX_SELF_DIR/$(basename "$final").self"
    touch "$marker" 2>/dev/null || true
    # issue #1141: structured facts beside the note (<name>.meta.json, same pattern as
    # coordinator-reports). Written BEFORE the .md appears so a sweep that sees the note
    # always sees its sidecar. Best-effort: a note without one falls back to text parsing.
    if [ -n "$meta" ] && [ "$meta" != "{}" ]; then
        printf '%s\n' "$meta" > "${final%.md}.meta.json" 2>/dev/null || rm -f "${final%.md}.meta.json" 2>/dev/null
    fi
    mv -f "$tmp" "$final" 2>/dev/null || { rm -f "$tmp" "$marker" "${final%.md}.meta.json" 2>/dev/null; return 1; }
    # COORD_MODE=split (issue #767): the conversation session is never woken, so an
    # urgent item is surfaced as a window flag instead. No-op in resident mode.
    coord_split_flag_urgent "$final" "$PROJECT_DIR" || true
}

# coord_inbox_count
#
# (issue #430) Echoes the number of unprocessed coord-inbox/*.md files —
# "unprocessed" because coord_inbox_write's targets always land directly in
# COORD_INBOX_DIR, never COORD_INBOX_PROCESSED_DIR, and the coordinator's
# own triage (prompts/coordinator.md "Inbox") archives each one it handles
# into processed/ by moving it out of this glob's reach. Used only to
# render coord_inbox_nudge_text's "%N" live at paste time.
coord_inbox_count() {
    # `|| true` on the whole pipeline (not just find's own 2>/dev/null,
    # which only silences find's stderr, not its exit status) — under this
    # script's `set -e -o pipefail`, a missing COORD_INBOX_DIR (nothing
    # written yet) would otherwise make find's non-zero status the
    # pipeline's status and abort the caller via the `local n; n=$(...)`
    # two-line assignment pattern (a single-line `local n=$(...)` would
    # mask it instead — see mtime_epoch's callers for why this file always
    # splits local/assign, and why that means failures here DO need an
    # explicit `|| true`, unlike there).
    find "$COORD_INBOX_DIR" -maxdepth 1 -name '*.md' -type f 2>/dev/null | wc -l | tr -d '[:space:]' || true
}

# coord_inbox_nudge_text
#
# (issue #430) Renders COORD_INBOX_NUDGE_TEMPLATE with "%N" replaced by the
# CURRENT coord_inbox_count — computed fresh at call time, not captured
# once and persisted, so a nudge delivered late (after a busy-pane defer or
# a dirty-composer retry) still reports an accurate count instead of a
# stale one from whenever the defer first started.
coord_inbox_nudge_text() {
    local n woke="" rang
    n="$(coord_inbox_count)"
    # Issue #743: with no waiter to ring it, the typed nudge carries the same
    # "Woke for: <kinds>." suffix the waiter/Stop hook add (#730), so the
    # coordinator's quiet-reply rule applies on this path too.
    if coord_typed_batching; then
        rang="$(coord_last_ring)"
        woke="$(coord_woke_for "$COORD_INBOX_DIR" "$rang")"
    fi
    printf '%s%s\n' "${COORD_INBOX_NUDGE_TEMPLATE//%N/$n}" "${woke:+ Woke for: $woke.}"
}

# coord_typed_batching (issue #743)
#
# True when quiet-wake batching applies to the watcher's own typed doorbell:
# COORD_INBOX_WAITER=1 (with COORD_HOOK_STATE=1) opts a swarm into #730's
# batching, and the waiter may be unable to run (background tasks are off by
# default since #715). Swarms with COORD_INBOX_WAITER unset: false, unchanged.
coord_typed_batching() {
    [ "${COORD_HOOK_STATE:-0}" = "1" ] && [ "${COORD_INBOX_WAITER:-0}" = "1" ] && [ "${COORD_QUIET_WAKES:-1}" != "0" ]
}

# coord_last_ring: epoch of the last ring (waiter / Stop hook in
# COORD_HOOK_RANG_FILE, this watcher's typed doorbell in COORD_TYPED_RING_FILE).
coord_last_ring() {
    local r=0 t=0
    read -r r _ 2>/dev/null < "$COORD_HOOK_RANG_FILE" || r=0
    read -r t _ 2>/dev/null < "$COORD_TYPED_RING_FILE" || t=0
    [[ "$r" =~ ^[0-9]+$ ]] || r=0
    [[ "$t" =~ ^[0-9]+$ ]] || t=0
    printf '%s\n' $(( r > t ? r : t ))
}

# coord_batch_note_ring: call right after rendering the nudge for a doorbell
# that is being rung. Stamps COORD_TYPED_RING_FILE so the batch window counts
# from this ring and the waiter / Stop hook (coord_last_ring_at) do not
# re-announce items this nudge already named. Stamped before delivery and undone by
# coord_batch_unnote_ring when the wake fails; it never touches COORD_HOOK_RANG_FILE,
# which coord_hook_rang_since reads as "already delivered". No-op unless
# coord_typed_batching.
coord_batch_note_ring() {
    coord_typed_batching || return 0
    [ "${DRY_RUN:-0}" = "1" ] && return 0
    # Issue #872: the stall-wake loop (a separate process) stamps this file too.
    # Save the previous stamp and remember this ring's own line (a third field,
    # pid.nanoseconds, makes it unique even within one second) so the undo can
    # tell whether the file is still ours. Readers only parse the first field.
    local line rc=0
    line="$(date +%s) $(coord_inbox_count) ${BASHPID:-$$}.$(date +%N)"
    # The old stamp comes back on stdout (no shared temp file: the stall loop is
    # a background subshell with the same $$). The fd-8 redirect sits INSIDE the
    # substitution: on an assignment bash runs the substitution before it opens a
    # redirect written after it, so flock would see no fd 8 and the lock would
    # silently never be held. A lock timeout exits 9 without writing.
    COORD_TYPED_RING_PREV="$(
        (
            flock -w "${COORD_TYPED_RING_LOCK_WAIT:-5}" 8 || exit 9
            [ -e "$COORD_TYPED_RING_FILE" ] && cat "$COORD_TYPED_RING_FILE" 2>/dev/null
            printf '%s\n' "$line" > "$COORD_TYPED_RING_FILE" 2>/dev/null || true
        ) 8>"$COORD_TYPED_RING_FILE.lock"
    )" || rc=$?
    if [ "$rc" -ne 0 ]; then
        # Not stamped: nothing for the undo to give back, and the next item rings
        # again rather than waiting out a batch window on a stamp we never wrote.
        COORD_TYPED_RING_MINE=""
        COORD_TYPED_RING_PREV=""
        log_event coord.ring.lock_failed "WARN: could not lock $COORD_TYPED_RING_FILE.lock (rc=$rc); typed ring not stamped"
        return 0
    fi
    COORD_TYPED_RING_MINE="$line"
}

# coord_batch_unnote_ring (issue #761): undo coord_batch_note_ring for a wake
# that failed (neither delivered nor handed to the dirty-composer retry), by
# putting the previous stamp back. Otherwise the items that nudge named count
# as announced and later non-urgent items can wait a whole batch window without
# being re-announced. Not called for rc 3: that nudge is still pending delivery.
coord_batch_unnote_ring() {
    coord_typed_batching || return 0
    [ "${DRY_RUN:-0}" = "1" ] && return 0
    # Issue #872: compare and restore. If another ring (the stall-wake loop)
    # stamped after ours, the file no longer holds our line and its newer stamp
    # must survive; only our own stamp is given back.
    [ -n "${COORD_TYPED_RING_MINE:-}" ] || return 0
    local urc=0
    (
        flock -w "${COORD_TYPED_RING_LOCK_WAIT:-5}" 8 || exit 9
        cur=""
        [ -e "$COORD_TYPED_RING_FILE" ] && cur="$(cat "$COORD_TYPED_RING_FILE" 2>/dev/null)"
        [ "$cur" = "$COORD_TYPED_RING_MINE" ] || exit 0
        if [ -n "${COORD_TYPED_RING_PREV:-}" ]; then
            printf '%s\n' "$COORD_TYPED_RING_PREV" > "$COORD_TYPED_RING_FILE" 2>/dev/null || true
        else
            rm -f "$COORD_TYPED_RING_FILE" 2>/dev/null || true
        fi
    ) 8>"$COORD_TYPED_RING_FILE.lock" 2>/dev/null || urc=$?
    [ "$urc" -ne 9 ] || log_event coord.ring.lock_failed "WARN: could not lock $COORD_TYPED_RING_FILE.lock; failed-wake ring stamp left in place"
    COORD_TYPED_RING_MINE=""
}

# coord_inbox_nudge_pattern
#
# (issue #497) Echoes COORD_INBOX_NUDGE_TEMPLATE as an ERE with every literal
# ERE metacharacter escaped and "%N" turned into a "[0-9]+" digit wildcard —
# the one escaping rule shared by human_typed_since's EXACT match (which
# anchors this pattern at both ends itself) and coord_wake_already_submitted's
# SUBSTRING match (used bare, unanchored). Kept as its own function so the
# escaping logic is written, and gets its ERE-vs-BRE wildcard syntax right,
# in exactly one place.
coord_inbox_nudge_pattern() {
    printf '%s' "$COORD_INBOX_NUDGE_TEMPLATE" \
        | sed 's/[][\.^$*+?(){}|\\]/\\&/g; s/%N/[0-9]+/; s/$/( Woke for: [0-9]+ [a-z ]+(, [0-9]+ [a-z ]+)*[.])?/'
}

# ── issue #456: the doorbell debounce clock, on disk ─────────────────────────
#
# wake_clock_get echoes the epoch seconds of the last doorbell actually
# delivered (0 when none ever was, or the file is missing/unparseable —
# fail-open, i.e. "debounce window has long passed, ring it").
# wake_clock_set stamps it. See COORD_WAKE_LAST_FILE's declaration for why
# this is a file and not the pre-#456 pair of shell globals.
wake_clock_get() {
    local v
    v="$(cat "$COORD_WAKE_LAST_FILE" 2>/dev/null)" || v=""
    [[ "$v" =~ ^[0-9]+$ ]] || v=0
    printf '%s\n' "$v"
}

wake_clock_set() {
    printf '%s\n' "${1:-$(date +%s)}" > "$COORD_WAKE_LAST_FILE" 2>/dev/null || true
}

# wake_debounced
#
# True (rc 0) if a doorbell right now would fall inside DEBOUNCE_SECS of the
# last one. DEBOUNCE_SECS=0 disables the window entirely.
#
# Never true under ONCE=1. Coalescing only makes sense when there is a later
# tick to deliver the held doorbell on, and ONCE=1 exits after the first
# wake — so a debounce hold there would strand the doorbell AND swallow the
# exit, leaving the smoke-test watcher running forever. (Pre-#456 this was
# latent: the clock was a per-process global, so a fresh ONCE=1 watcher
# always started at 0 and never debounced. Making it a file, which is what
# lets the retry pass in another process see it, is what exposed it.)
wake_debounced() {
    [ "$ONCE" = "1" ] && return 1
    [ "$DEBOUNCE_SECS" -gt 0 ] || return 1
    local last now
    last="$(wake_clock_get)"
    now=$(date +%s)
    [ $((now - last)) -lt "$DEBOUNCE_SECS" ]
}

# ── issue #459: human-presence detection ────────────────────────────────────
#
# watcher_paste_epochs
#
# Echoes, one per line, the epoch seconds of every paste THIS WATCHER made
# into a Claude Code pane recently enough to still matter — read back out of
# its own events.log. Used by human_typed_since to subtract the watcher's own
# pastes from "someone typed into this session".
#
# Why this is needed at all: a pasted doorbell is recorded in the session
# transcript with `origin: {kind: "human"}` and `promptSource: "typed"` —
# byte-identical in shape to the operator typing it by hand (verified on live
# fand-app transcripts, 2026-09-23; worker brief deliveries land the same
# way). There is no metadata field that distinguishes them, so the only
# ground truth available is the watcher's own record of what it sent and when.
#
# (issue #497 self-review finding) worker.start MUST be in the pattern
# below: provision-worker.sh logs it right as it spawns a fresh interactive
# worker window and pastes that worker's initial task brief — a 3-7k
# character typed turn, same shape as any other machine paste. Dropping
# COORD_HUMAN_MAX_TYPED_CHARS (this same issue) removed the length cutoff
# that used to hide this specific gap by accident: without worker.start
# here, EVERY freshly spawned interactive worker's own brief would read as
# "a human is present in that worker's pane" for WORKER_HUMAN_IDLE_SECS —
# and coord_wake_hold_reason() consults worker_human_present() too, so that
# would hold the COORDINATOR's own doorbell, not just that worker's.
#
# (issue #506) worker.listener.selfheal MUST also be in the pattern below,
# for the identical reason but a different code path: worker.start only
# covers a worktree's FIRST dispatch (provision-worker.sh spawning a brand
# new window and pasting its initial brief). Every later brief a listener
# claims on its own — an idle listener parked at a shell prompt, or one
# draining several queued briefs back-to-back — relaunches the agent with
# that brief piped in exactly the same way, but worker-listener.sh cannot
# call log_event itself (its sandboxed container never mounts $PROJECT_DIR,
# see #514), so this event is forwarded from a worktree-local marker
# instead (dispatch_selfheal_claim/on_selfheal_claim) rather than logged
# directly at paste time.
#
# Bounded by `tail -n $WATCHER_PASTE_SCAN_LINES` rather than reading the whole
# log: only pastes inside the largest idle window can possibly correlate, and
# events.log grows without bound over a swarm's life. 2000 lines is generous
# on purpose — the window that matters is the largest idle window (10 min by
# default), and a busy swarm mid-storm can log hundreds of events in that
# time. Undershooting here is the one direction with a bad failure mode: a
# paste whose event has scrolled out of the tail reads as a human, and the
# doorbell stays held.
WATCHER_PASTE_SCAN_LINES="${WATCHER_PASTE_SCAN_LINES:-2000}"
watcher_paste_epochs() {
    [ -r "$EVENTS_LOG" ] || return 0
    tail -n "$WATCHER_PASTE_SCAN_LINES" "$EVENTS_LOG" 2>/dev/null \
        | LC_ALL=C grep -E '(coord\.wake|coord\.wake\.deferred_delivered|worker\.deliver\.(ok|attempt)|worker\.start|worker\.listener\.selfheal)[[:space:]]' \
        | awk '{print $1}' \
        | while read -r ts; do
              date -u -d "$ts" +%s 2>/dev/null || true
          done
}

# coord_paste_epochs
#
# Same idea as watcher_paste_epochs, but scoped to only what the watcher
# actually pastes into the COORDINATOR's own pane (coord.wake and its
# deferred-delivery counterpart) — never a worker.start or worker.deliver.*
# epoch, both of which are pastes into a WORKER's pane, not this one.
#
# (issue #497 self-review finding, round 7) coord_human_present() used to
# call watcher_paste_epochs() directly, sharing the exact same list
# worker_human_present() uses. human_typed_since's timestamp exclusion has
# no text check of its own — it fires on proximity alone — so every entry
# in that shared list could excuse a genuine operator turn in ANY
# transcript it's checked against, coordinator included. worker.start is
# the single most frequent event in the list (once per worker spawn) and a
# worker spawn is typically the direct, near-immediate result of an
# operator turn in the coordinator's own transcript — so left unscoped,
# that fix for the worker-side gap (see watcher_paste_epochs above)
# systematically excused the very operator turns that caused it, in the
# one transcript that isn't a worker pane at all.
coord_paste_epochs() {
    [ -r "$EVENTS_LOG" ] || return 0
    tail -n "$WATCHER_PASTE_SCAN_LINES" "$EVENTS_LOG" 2>/dev/null \
        | LC_ALL=C grep -E '(coord\.wake|coord\.wake\.deferred_delivered)[[:space:]]' \
        | awk '{print $1}' \
        | while read -r ts; do
              date -u -d "$ts" +%s 2>/dev/null || true
          done
}

# human_typed_since <transcript-dir> <cutoff-epoch> <paste-epochs> <grace-secs>
#
# True (rc 0) if that Claude Code session has a typed turn newer than
# <cutoff-epoch> that is NOT one of this watcher's own pastes. <paste-epochs>
# is coord_paste_epochs' or watcher_paste_epochs' output (whichever matches
# the pane actually being checked — see each call site), passed in so a
# sweep over many worker sessions computes it once. <grace-secs> is the
# caller's own COORD_HUMAN_PASTE_GRACE_SECS or WORKER_HUMAN_PASTE_GRACE_SECS
# (issue #497 self-review finding, round 10: these two windows have
# different, non-interchangeable causes — see their own declarations above
# — so this function takes the value explicitly rather than reading either
# global itself).
#
# Two independent exclusions, either of which marks a turn machine-origin:
#
#   1. Exact text match — the turn, trimmed of surrounding whitespace, is
#      EXACTLY the rendered inbox nudge (the template with its "%N"
#      wildcarded) or EXACTLY the wake-prompt head line — nothing more,
#      nothing less. (issue #497: this used to be a prefix/substring match,
#      which misread a turn that contains the nudge alongside real operator
#      text — e.g. the operator finishing their own message on top of a
#      pasted, not-yet-submitted nudge and hitting Enter once — as this
#      watcher's own paste, and let a doorbell ring straight into a present
#      operator. An exact match only ever fires on a turn that carries
#      NOTHING but what this watcher itself would have pasted.)
#   2. Event correlation — the turn's timestamp lands within <grace-secs>
#      of a paste in <paste-epochs>.
#
# Both, not either: text match alone misses operator-customised templates
# (COORD_INBOX_NUDGE_TEMPLATE / WAKE_PROMPT are env-overridable), and event
# correlation alone misses a paste whose event has scrolled out of the log
# tail. (issue #497: a third, length-based exclusion — "too long to have
# been typed by hand" — was dropped rather than kept or raised; see
# COORD_HUMAN_MAX_TYPED_CHARS's former declaration, near
# COORD_HUMAN_PASTE_GRACE_SECS above, for why: it had no correlation to
# actual typed-by-hand-ness and was the #497 incident's second hole, tripped
# by a genuine long operator turn.) Each exclusion only ever moves a turn
# from "human" to "machine", i.e. toward ringing the doorbell — the safe
# direction.
#
# Fails OPEN throughout (rc 1 — "no human here") on a missing transcript dir,
# absent jq, or an unreadable file. A muted swarm is a far worse failure than
# a doorbell that rings while the operator is reading, so every uncertainty
# resolves toward ringing.
human_typed_since() {
    local dir="$1" cutoff="$2" pastes="$3" grace_secs="$4"
    [ "$HAVE_JQ" = "1" ] || return 1
    [ -d "$dir" ] || return 1

    # Every transcript in this dir touched since the cutoff, not just the
    # newest one. A single working dir routinely holds several concurrent
    # session files — subagent runs write their own (promptSource "sdk", no
    # typed turns at all), and a resumed session starts a fresh file — so
    # "newest file" can easily be a subagent's while the operator is typing
    # in the main session next to it, which would read as nobody here.
    #
    # The mtime pre-filter keeps this cheap: a dir with no recent activity
    # costs one stat per file and no reads at all.
    local candidates=() f fmtime
    for f in "$dir"/*.jsonl; do
        [ -r "$f" ] || continue
        fmtime=$(mtime_epoch "$f") || fmtime=0
        # mtime_epoch can echo nothing (both stat spellings failed); an empty
        # operand makes `[ -ge ]` a syntax error under `set -e`, so normalize
        # to 0 = "far older than any cutoff" rather than let it through.
        [[ "$fmtime" =~ ^[0-9]+$ ]] || fmtime=0
        [ "$fmtime" -ge "$cutoff" ] && candidates+=("$f")
    done
    [ "${#candidates[@]}" -gt 0 ] || return 1

    # The nudge template with "%N" turned into a digit wildcard, anchored at
    # both ends — issue #497 made this a FULL-STRING match, not a prefix, so
    # an operator turn that contains the nudge plus real text of their own no
    # longer matches it. The wildcard is ERE ("[0-9]+", not BRE's "[0-9]\+")
    # because it's matched with bash's own `=~` (ERE); getting that wrong
    # makes the pattern match nothing, which reads every pasted doorbell as
    # a human and mutes the swarm.
    local nudge_re
    nudge_re="^$(coord_inbox_nudge_pattern)\$"

    # Walk each candidate's typed turns newest-first and stop at the first
    # one that survives both exclusions. tac + grep on the raw line keeps jq
    # off every line of what can be a very large transcript.
    local line ts epoch text text_trimmed p wake_head
    wake_head="$(printf '%s' "$WAKE_PROMPT" | sed -n 1p)"
    # Trim wake_head's own surrounding whitespace too, so it compares on the
    # same "modulo surrounding whitespace" footing as the turn text below.
    wake_head="${wake_head#"${wake_head%%[![:space:]]*}"}"
    wake_head="${wake_head%"${wake_head##*[![:space:]]}"}"
    for f in "${candidates[@]}"; do
        while IFS= read -r line; do
            ts="$(printf '%s' "$line" | jq -r '.timestamp // empty' 2>/dev/null)" || continue
            [ -n "$ts" ] || continue
            epoch=$(date -u -d "$ts" +%s 2>/dev/null) || continue
            # Turns are appended in order, so once we are past the cutoff
            # going backwards, every remaining turn in THIS file is older
            # still — move on to the next candidate.
            [ "$epoch" -ge "$cutoff" ] || break

            text="$(printf '%s' "$line" | jq -r '
                .message.content as $c |
                if ($c | type) == "string" then $c
                elif ($c | type) == "array" then ([$c[] | select(.type == "text") | .text] | join("\n"))
                else "" end' 2>/dev/null)" || text=""

            # Exclusion 1 — this turn IS, exactly (modulo surrounding
            # whitespace), the watcher's own doorbell or wake-prompt head —
            # not merely contains it. `[[ =~ ]]` matches the pattern against
            # the WHOLE string (unlike grep, which matches per line), so a
            # turn with the nudge on one line and the operator's own text on
            # another correctly fails this match instead of firing on the
            # nudge-shaped line alone.
            text_trimmed="${text#"${text%%[![:space:]]*}"}"
            text_trimmed="${text_trimmed%"${text_trimmed##*[![:space:]]}"}"
            [[ "$text_trimmed" =~ $nudge_re ]] && continue
            [ -n "$wake_head" ] && [ "$text_trimmed" = "$wake_head" ] && continue

            # Exclusion 2 — it coincides with a paste the watcher logged.
            local matched=0
            for p in $pastes; do
                local delta=$((epoch - p))
                [ "$delta" -lt 0 ] && delta=$((-delta))
                if [ "$delta" -le "$grace_secs" ]; then matched=1; break; fi
            done
            [ "$matched" = "1" ] && continue

            return 0
        # Whitespace-tolerant: the CLI writes compact JSON today, but a
        # pretty-printed or re-spaced line must not silently read as "no
        # typed turns here" — that direction ends in a permanently held
        # doorbell. (A miss the other way just rings.)
        done < <(LC_ALL=C grep -E '"promptSource"[[:space:]]*:[[:space:]]*"typed"' "$f" 2>/dev/null | tac)
    done

    return 1
}

# transcript_dir_for <dir>
#
# Echoes the Claude Code session-transcript directory for a working dir,
# using the CLI's own slug convention (path with "/" → "-"). Same derivation
# as scripts/capture-worker.sh's --verify path (issue #360) and
# worker-listener.sh's no-op detector.
transcript_dir_for() {
    printf '%s\n' "$HOME/.claude/projects/$(printf '%s' "$1" | tr '/' '-')"
}

# coord_human_present
#
# True (rc 0) if the operator has typed into the COORDINATOR session within
# COORD_HUMAN_IDLE_SECS. 0 disables the gate (pre-#459 behavior).
coord_human_present() {
    [ "$COORD_HUMAN_IDLE_SECS" -gt 0 ] || return 1
    local cutoff
    cutoff=$(( $(date +%s) - COORD_HUMAN_IDLE_SECS ))
    human_typed_since "$(transcript_dir_for "$PROJECT_DIR")" "$cutoff" "$(coord_paste_epochs)" "$COORD_HUMAN_PASTE_GRACE_SECS"
}

# coord_wake_already_submitted <since-epoch>
#
# (issue #497) True (rc 0) if the COORDINATOR transcript already has a
# typed turn, timestamped strictly after <since-epoch>, whose text CONTAINS
# the current nudge line. <since-epoch> is always a pending-wake marker's own
# mtime (COORD_WAKE_HOLD_PENDING_FILE or COORD_WAKE_PENDING_FILE) — "has the
# operator submitted the nudge themselves since this wake started waiting".
#
# This is the #497 incident's re-ring hole: a nudge pasted into the composer
# as an unsubmitted draft (issue #422's dirty-composer case), then finished
# and submitted by the operator as part of their own message, satisfies
# EVERY existing gate — the pane goes idle (or busy-then-idle), the draft is
# gone, nothing looks stuck — so the retry pass would go ahead and paste the
# SAME nudge a second time, moments after the operator already acted on it
# (the incident's "held two hours, re-rang as 2 items" case). Checking for
# it here, once, right before a retry would otherwise paste or re-evaluate
# its hold, is cheaper and more direct than teaching every hold reason about
# it individually.
#
# Deliberately a SUBSTRING match (via coord_inbox_nudge_pattern, used bare —
# contrast human_typed_since's own use of the same pattern, which anchors it
# for an EXACT match instead): unlike that detector, which must never
# misread a genuine operator turn as this watcher's own paste, this one only
# ever needs to notice that the nudge content reached the coordinator by
# SOME turn, however it arrived — anchoring it would miss the exact case
# this function exists to catch (the nudge plus the operator's own text in
# one submitted turn).
#
# Fails OPEN (rc 1 — "not already submitted") on missing jq or an unreadable
# transcript dir: uncertain here just means the normal retry/paste path
# runs, same posture as human_typed_since throughout this file.
#
# (issue #497 self-review finding) A matching turn only counts if it is at
# least as new as every CURRENT coord-inbox/*.md file. Without this, a
# payload that lands AFTER the operator's confirming turn — genuinely new
# work the operator has not seen yet — would still get swept into
# "already_submitted" on the strength of an older turn that merely happens
# to contain the (count-agnostic) nudge text, silently dropping that new
# item's wake. Comparing against the newest surviving file, not "since",
# also protects the case where the operator quotes or references an old
# nudge line long after it was resolved: that turn is real and can be newer
# than "since", but if newer inbox content has arrived since, it does not
# yet cover it.
#
# (issue #497 self-review finding, round 11) Each candidate file's typed
# turns are walked newest-first (tac) and broken out of at the FIRST
# nudge-matching line, same shape as human_typed_since's own cutoff break —
# older turns in that same file can't beat this file's own newest match, so
# there is no need to keep spawning jq against them. This only tracks each
# file's own best (newest) matching epoch, never decides on one file alone:
# human_typed_since's own comment warns a project dir can hold several
# concurrent session files (a resumed session's fresh file, a subagent
# run's own file) whose mtimes do not reliably order their CONTENTS against
# each other, so a cross-file "first match wins" short-circuit would risk
# missing a fresher match sitting in a file visited later. Aggregating the
# max match epoch across every candidate file before the one freshness
# check at the end keeps the semantics identical to the original full scan
# while still cutting the per-tick cost from "every typed line since
# <since>" to "typed lines back to the newest nudge mention, per file."
coord_wake_already_submitted() {
    local since="$1"
    [ "$HAVE_JQ" = "1" ] || return 1
    local dir
    dir="$(transcript_dir_for "$PROJECT_DIR")"
    [ -d "$dir" ] || return 1

    local nudge_re
    nudge_re="$(coord_inbox_nudge_pattern)"

    local newest_inbox=0 g gm
    for g in "$COORD_INBOX_DIR"/*.md; do
        [ -f "$g" ] || continue
        gm=$(mtime_epoch "$g") || gm=0
        [[ "$gm" =~ ^[0-9]+$ ]] || gm=0
        [ "$gm" -gt "$newest_inbox" ] && newest_inbox=$gm
    done

    local candidates=() f fmtime
    for f in "$dir"/*.jsonl; do
        [ -r "$f" ] || continue
        fmtime=$(mtime_epoch "$f") || fmtime=0
        [[ "$fmtime" =~ ^[0-9]+$ ]] || fmtime=0
        [ "$fmtime" -ge "$since" ] && candidates+=("$f")
    done
    [ "${#candidates[@]}" -gt 0 ] || return 1

    local line ts epoch text best_match=-1
    for f in "${candidates[@]}"; do
        while IFS= read -r line; do
            ts="$(printf '%s' "$line" | jq -r '.timestamp // empty' 2>/dev/null)" || continue
            [ -n "$ts" ] || continue
            epoch=$(date -u -d "$ts" +%s 2>/dev/null) || continue
            # Turns are appended in order, so once we are past "since" going
            # backwards, every remaining turn in THIS file is older still —
            # move on to the next candidate file.
            [ "$epoch" -gt "$since" ] || break

            text="$(printf '%s' "$line" | jq -r '
                .message.content as $c |
                if ($c | type) == "string" then $c
                elif ($c | type) == "array" then ([$c[] | select(.type == "text") | .text] | join("\n"))
                else "" end' 2>/dev/null)" || text=""

            if printf '%s' "$text" | LC_ALL=C grep -qE "$nudge_re"; then
                # This file's newest matching turn — older matches further
                # back in this same file can never beat it, so stop here
                # and move to the next candidate file.
                [ "$epoch" -gt "$best_match" ] && best_match=$epoch
                break
            fi
        done < <(LC_ALL=C grep -E '"promptSource"[[:space:]]*:[[:space:]]*"typed"' "$f" 2>/dev/null | tac)
    done

    # `-ge`, not `-gt`: whole-second epochs mean a turn and an inbox write
    # in the SAME second are indistinguishable here. Treating that tie as
    # "covered" narrowly risks dropping a doorbell for an item that
    # actually landed a moment later in that same second — but the item
    # itself is never lost (it stays in coord-inbox/ regardless), only its
    # nudge is delayed to the next real wake trigger. Self-review-noted
    # tradeoff, not fixed: sub-second precision isn't available from
    # either timestamp source this file uses.
    [ "$best_match" -ge 0 ] && [ "$best_match" -ge "$newest_inbox" ] && return 0

    return 1
}

# worker_human_present
#
# True (rc 0) if the operator has typed into ANY of this project's own worker
# sessions within WORKER_HUMAN_IDLE_SECS — the operator driving a worker pane
# by hand is still the operator being present, and a coordinator that wakes
# and re-dispatches underneath them is the same interruption. Scoped through
# list-own-worktrees.sh (issue #357), never a flat glob, so a sibling
# project's swarm in the same workspace can't hold this one's doorbells.
#
# In practice this is nearly always false and costs one mtime check per
# worktree (human_typed_since's pre-filter) — worker sessions get very little
# direct human input.
worker_human_present() {
    [ "$WORKER_HUMAN_IDLE_SECS" -gt 0 ] || return 1
    local cutoff pastes wt
    cutoff=$(( $(date +%s) - WORKER_HUMAN_IDLE_SECS ))
    pastes="$(watcher_paste_epochs)"
    while read -r wt; do
        [ -n "$wt" ] || continue
        human_typed_since "$(transcript_dir_for "$wt")" "$cutoff" "$pastes" "$WORKER_HUMAN_PASTE_GRACE_SECS" && return 0
    done < <(own_worktree_dirs_for_scan "$PROJECT_DIR" 2>/dev/null || true)
    return 1
}

# swarm_busy
#
# True (rc 0) if any own worker is mid-turn, or has a brief sitting queued
# and unclaimed in its tasks/inbox/ — i.e. work is already in flight and the
# coordinator is not what it's waiting on.
#
# Deliberately NOT consulted by default (WAKE_DEFER_ON_SWARM_BUSY=0). Holding
# doorbells while workers are busy was considered for issue #459 and rejected:
# the moment one worker finishes while others churn, it parks idle needing a
# top-up, and a swarm-busy gate suppresses precisely the wake that would
# dispatch its next brief. On a long run the swarm never goes fully quiet, so
# triage never re-engages and slots bleed. Human presence is the lever that
# matches the reported problem; this one is kept behind a flag for the
# low-value paths and for operators who want the stricter quiescence rule.
#
# Note the asymmetry in what counts: a brief ALREADY WRITTEN into a worker's
# inbox and not yet claimed is busy (the work is dispatched; nothing is owed
# by the coordinator). A worker parked with an EMPTY inbox is the opposite —
# idle and demanding attention — and must never register as busy here, or the
# gate would suppress the very doorbell that feeds it.
swarm_busy() {
    local wt issue
    while read -r wt; do
        [ -n "$wt" ] || continue
        worker_pending_brief "$wt" && return 0
        issue="$(basename "$wt" | sed -nE 's/^wt-issue-([0-9]+)$/\1/p')"
        [ -n "$issue" ] || continue
        worker_pane_busy "iss-$issue" && return 0
    done < <(own_worktree_dirs_for_scan "$PROJECT_DIR" 2>/dev/null || true)
    return 1
}

# coord_hook_state
#
# (issue #666) Echoes busy|idle|waiting from COORD_HOOK_STATE_FILE, or
# returns 1 (caller falls back to the screen) when the feature is off, the
# file is missing or unparseable, or a "busy" is older than
# COORD_HOOK_BUSY_MAX_SECS.
coord_hook_state() {
    [ "$COORD_HOOK_STATE" = "1" ] || return 1
    local state epoch
    read -r state epoch 2>/dev/null < "$COORD_HOOK_STATE_FILE" || return 1
    [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
    case "$state" in
        busy) [ $(( $(date +%s) - epoch )) -le "$COORD_HOOK_BUSY_MAX_SECS" ] || return 1 ;;
        idle|waiting) ;;
        *) return 1 ;;
    esac
    printf '%s\n' "$state"
}

# coord_wake_pane_busy
#
# (issue #666) The wake path's busy check: the hook state file when it has
# an answer, coordinator_pane_busy's screen match otherwise. Auto-compact
# keeps calling coordinator_pane_busy directly — /compact's own busy phase
# is not bracketed by the turn hooks.
coord_wake_pane_busy() {
    local s
    if s="$(coord_hook_state)"; then
        [ "$s" = "busy" ]
        return
    fi
    coordinator_pane_busy
}

# coord_hook_rang_since <epoch>
#
# (issue #666) True when coord-hook.sh rang the inbox doorbell at or after
# <epoch> — the wake that has been pending since then was delivered at
# turn end and must not be pasted again.
coord_hook_rang_since() {
    [ "$COORD_HOOK_STATE" = "1" ] || return 1
    local rang
    read -r rang _ 2>/dev/null < "$COORD_HOOK_RANG_FILE" || return 1
    [[ "$rang" =~ ^[0-9]+$ ]] && [ "$rang" -ge "$1" ]
}

# coord_inbox_waiter_armed
#
# True when coord-inbox-wait.sh is running for this project: pid alive and
# heartbeat no older than COORD_INBOX_WAITER_STALE_SECS. It will ring the
# doorbell itself (recorded in COORD_HOOK_RANG_FILE, like the Stop hook).
coord_inbox_waiter_armed() {
    [ "$COORD_HOOK_STATE" = "1" ] && [ "$COORD_INBOX_WAITER" = "1" ] || return 1
    local pid m
    read -r pid _ 2>/dev/null < "$COORD_INBOX_WAITER_FILE" || return 1
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || return 1
    m=$(mtime_epoch "$COORD_INBOX_WAITER_FILE") || return 1
    [ $(( $(date +%s) - m )) -le "$COORD_INBOX_WAITER_STALE_SECS" ]
}

# coord_wake_waiter_hold <since>
#
# For the retry passes: true while a wake pending since <since> should keep
# waiting for the waiter. Past the grace it logs coord.wake.waiter_overdue
# once per pending wake and returns false so the caller types it.
COORD_WAKE_WAITER_OVERDUE_SINCE=""
coord_wake_waiter_hold() {
    coord_inbox_waiter_armed || return 1
    local age=$(( $(date +%s) - $1 )) allow="$COORD_INBOX_WAITER_GRACE_SECS" rang=0
    # Issue #730: the batch window extends the grace only when everything
    # pending is non-urgent (the waiter is deliberately sitting on it). An
    # urgent item, or nothing classifiable, keeps the plain grace.
    if [ "${COORD_INBOX_BATCH_SECS:-0}" -gt 0 ]; then
        read -r rang _ 2>/dev/null < "$COORD_HOOK_RANG_FILE" || rang=0
        [[ "$rang" =~ ^[0-9]+$ ]] || rang=0
        coord_inbox_scan "$COORD_INBOX_DIR" "$rang" 1
        if [ "$CIB_URGENT" -eq 0 ] && [ "$CIB_BATCHED" -gt 0 ]; then
            allow=$(( allow + COORD_INBOX_BATCH_SECS ))
        fi
    fi
    [ "$age" -lt "$allow" ] && return 0
    if [ "$COORD_WAKE_WAITER_OVERDUE_SINCE" != "$1" ]; then
        log_event coord.wake.waiter_overdue "age=${age}s"
        COORD_WAKE_WAITER_OVERDUE_SINCE="$1"
    fi
    return 1
}

# coord_wake_hold_reason
#
# (issue #459) The single gate every doorbell path consults. Echoes the
# reason this doorbell must be HELD right now, or nothing at all when it is
# clear to ring. Reason vocabulary, and each one's retry policy in
# coord_wake_hold_retry_pass:
#
#   paused         the operator ran watch-pause.sh (#457). No ceiling: it ends
#                  at its own expiry, when the held wake is delivered with the
#                  live item count.
#   human_present  the operator typed into the coordinator (or a worker)
#                  session inside its idle window. NO CEILING — a present
#                  human is never forced over; the doorbell waits for them
#                  to leave. Durability is unaffected: inbox payloads are
#                  written unconditionally (#430), so nothing is lost.
#   pane_busy      the coordinator is mid-turn (#430). Ceilinged by
#                  COORD_WAKE_BUSY_CEILING_SECS — Claude Code queues a paste
#                  into a busy pane, so forcing eventually is safe.
#   debounce       another doorbell rang inside DEBOUNCE_SECS (#456). Clears
#                  on its own once the window passes.
#   swarm_busy     opt-in only (WAKE_DEFER_ON_SWARM_BUSY=1), ceilinged the
#                  same way pane_busy is.
#   waiter_armed   COORD_INBOX_WAITER: the coordinator's background waiter
#                  will ring it. Held for COORD_INBOX_WAITER_GRACE_SECS, then
#                  re-gated without it (coord_wake_waiter_hold). Outranks
#                  everything: the waiter never types, so nothing here can
#                  disturb a human or a turn.
#
# Order matters: the reason reported is the one a human reading the log most
# needs to see, so human presence outranks a busy pane outranks the clock.
coord_wake_hold_reason() {
    # issue #457: an operator-declared pause outranks everything, the waiter
    # included (coord-inbox-wait.sh checks the same sentinel before it rings).
    # Self-clearing: watch_pause_read drops the sentinel once it expires, so no
    # ceiling applies (see coord_wake_hold_retry_pass).
    watch_pause_active "$PROJECT_DIR/.swarm" && { printf 'paused\n'; return 0; }
    # (COORD_INBOX_WAITER) The coordinator's background waiter rings this
    # doorbell itself, without typing. The retry passes pass skip_waiter
    # once the wake outlives COORD_INBOX_WAITER_GRACE_SECS.
    if [ "${1:-}" != "skip_waiter" ] && coord_inbox_waiter_armed; then
        printf 'waiter_armed\n'; return 0
    fi
    coord_human_present && { printf 'human_present\n'; return 0; }
    worker_human_present && { printf 'human_present\n'; return 0; }
    if [ "$COORD_WAKE_BUSY_RETRY_SECS" -gt 0 ] && coord_wake_pane_busy; then
        printf 'pane_busy\n'; return 0
    fi
    if [ "$WAKE_DEFER_ON_SWARM_BUSY" = "1" ] && swarm_busy; then
        printf 'swarm_busy\n'; return 0
    fi
    # Issue #1087: corpusminder's wake gate. wake_gate_wait self-clears (the gate
    # rings anyway once CMINDER_WAKE_GATE_TIMEOUT_SECS passes); wake_gate_record
    # is dropped by coord_wake_hold_retry_pass, which logs coord.wake.gate_skip.
    case "$(coord_wake_gate_verdict)" in
        wait)   printf 'wake_gate_wait\n'; return 0 ;;
        record) printf 'wake_gate_record\n'; return 0 ;;
    esac
    wake_debounced && { printf 'debounce\n'; return 0; }
    # Issue #743: no armed waiter (it can't start with background tasks off),
    # so the watcher does the batching itself. Last, so a busy pane / present
    # human / debounce are still reported as such; self-clearing (see
    # coord_wake_hold_retry_pass).
    coord_batch_window_open && { printf 'batch_window\n'; return 0; }
    return 0
}

# coord_batch_window_open (issue #743)
#
# True while everything unannounced in the inbox is non-urgent and the last
# ring was less than COORD_INBOX_BATCH_SECS ago. Uses _coord-inbox-batch.sh,
# the same rules as the waiter and Stop hook. An urgent item, no prior ring,
# nothing classifiable, or a doorbell already released but not yet delivered
# (COORD_WAKE_PENDING_FILE: a dirty-composer retry) all return false.
coord_batch_window_open() {
    coord_typed_batching || return 1
    [ "${COORD_INBOX_BATCH_SECS:-0}" -gt 0 ] || return 1
    [ -e "$COORD_WAKE_PENDING_FILE" ] && return 1
    local rang
    rang="$(coord_last_ring)"
    [ "$rang" -gt 0 ] || return 1
    coord_inbox_scan "$COORD_INBOX_DIR" "$rang" 1
    [ "$CIB_URGENT" -eq 0 ] && [ "$CIB_BATCHED" -gt 0 ] || return 1
    ! coord_batch_due "$rang" "$(date +%s)"
}

# coord_wake_hold_mark_pending <reason>
#
# (issue #430; #459 added the reason) Records "a doorbell wake is currently
# withheld, for <reason>" by writing COORD_WAKE_HOLD_PENDING_FILE. Only the
# reason is persisted, not the nudge text (unlike COORD_WAKE_PENDING_FILE,
# which stores the deferred prompt itself) — this gate's eventual delivery
# always re-renders coord_inbox_nudge_text fresh, so a nudge held for an
# hour still reports an accurate live inbox count.
#
# Never overwrites an already-pending marker — same "earliest defer time
# wins" reasoning as coord_wake_set_pending, since COORD_WAKE_BUSY_CEILING_
# SECS counts from when this wake was FIRST held, not from the most recent
# on_outcome/on_message call that found it still held. The first reason
# recorded therefore sticks even if the cause has since changed; that only
# affects the log line and the ceiling, and coord_wake_hold_retry_pass
# re-evaluates the LIVE reason on every tick before deciding anything.
coord_wake_hold_mark_pending() {
    local reason="${1:-pane_busy}"
    (
        flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 9 || exit 0
        [ -e "$COORD_WAKE_HOLD_PENDING_FILE" ] && exit 0
        printf '%s\n' "$reason" > "$COORD_WAKE_HOLD_PENDING_FILE" 2>/dev/null || true
    ) 9>"$COORD_WAKE_LOCK" || true
}

# coord_wake_hold_clear_pending
#
# (issue #430) Removes COORD_WAKE_HOLD_PENDING_FILE — called once
# coord_wake_hold_retry_pass has either delivered the wake (pane went idle,
# or the ceiling fired) or handed it off to the dirty-draft mechanism
# instead (coord_wake_set_pending).
coord_wake_hold_clear_pending() {
    ( flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 9 && rm -f "$COORD_WAKE_HOLD_PENDING_FILE" ) 9>"$COORD_WAKE_LOCK" || true
}

# coord_wake_hold_retry_pass
#
# (issue #430) Ticked from run_watch_timer_loop on COORD_WAKE_BUSY_RETRY_SECS
# — a no-op when nothing is busy-pending. Otherwise: if the pane is STILL
# busy and the marker's age hasn't reached COORD_WAKE_BUSY_CEILING_SECS yet,
# waits for the next tick without logging (per-tick log spam adds nothing —
# coord.wake.defer already fired once, at first detection, in
# on_outcome/on_message). Once either the pane goes idle OR the ceiling is
# reached (logged as coord.wake.defer_ceiling, still-busy case only), it
# delivers through the SAME single injection site every other wake path
# uses (llm-start.sh's reprompt_inject via $LLM_START) — no new send-keys
# surface. A dirty-composer rc 3 from that delivery attempt is handed off
# to coord_wake_set_pending rather than invented as a second parallel
# mechanism: once the busy phase is over, a human draft sitting in the
# composer is exactly issue #422's case, with its own indefinite-retry-
# without-forcing semantics.
#
# (issue #497) Before any of that, two guards that fire regardless of the
# hold reason — either means THIS pending wake has nothing left to
# accomplish, so it clears without ever touching llm-start.sh:
#   inbox_empty        coord_inbox_count is now 0 — every payload this wake
#                       would have announced was already triaged by the time
#                       the retry ran.
#   already_submitted  the coordinator transcript already has a typed turn,
#                       newer than this marker, that itself contains the
#                       nudge line (coord_wake_already_submitted) — the
#                       operator finished the draft the paste landed in, or
#                       otherwise submitted it themselves, before the retry
#                       got to it (the "held two hours, re-rang as 2 items"
#                       half of the #497 incident).
coord_wake_hold_retry_pass() {
    [ -e "$COORD_WAKE_HOLD_PENDING_FILE" ] || return 0

    local since now age held_for
    since=$(mtime_epoch "$COORD_WAKE_HOLD_PENDING_FILE") || since=$(date +%s)
    now=$(date +%s)
    age=$((now - since))
    # Pre-#459 writers left this file empty; empty always meant pane_busy.
    held_for="$(cat "$COORD_WAKE_HOLD_PENDING_FILE" 2>/dev/null | tr -d '[:space:]')" || held_for=""
    [ -n "$held_for" ] || held_for="pane_busy"

    if [ "$(coord_inbox_count)" = "0" ]; then
        echo "[$(date +%T)] held coordinator wake's inbox is now empty — clearing without pasting"
        log_event coord.wake.skip "reason=inbox_empty trigger=hold_retry age=${age}s"
        coord_wake_hold_clear_pending
        return 0
    fi
    # (issue #666) Rung by the coordinator's own Stop hook at turn end.
    if coord_hook_rang_since "$since"; then
        log_event coord.wake.skip "reason=hook_rang trigger=hold_retry age=${age}s"
        coord_wake_hold_clear_pending
        return 0
    fi
    if coord_wake_already_submitted "$since"; then
        echo "[$(date +%T)] operator already submitted the nudge themselves — clearing held wake without pasting"
        log_event coord.wake.skip "reason=already_submitted trigger=hold_retry age=${age}s"
        coord_wake_hold_clear_pending
        return 0
    fi

    # Re-evaluate LIVE — the reason recorded at mark time may have cleared,
    # or been replaced by a different one (the operator started typing while
    # the pane was busy, say). The recorded reason only decides the ceiling.
    local reason_now
    reason_now="$(coord_wake_hold_reason)"
    # issue #457: held-wake age counts from when the wake was held OR when the
    # last pause ended, whichever is later, so paused time never counts toward
    # a ceiling or the waiter grace and resume behaves like a fresh hold.
    # (The coord_wake_hold_reason call above stamps an expired pause;
    # watch-pause.sh --resume stamps a manual one.)
    local ended ceil_age="$age" base_since="$since"
    read -r ended 2>/dev/null < "$PROJECT_DIR/.swarm/watch-paused-ended" || ended=""
    if [[ "$ended" =~ ^[0-9]+$ ]] && [ "$ended" -gt "$since" ]; then
        base_since="$ended"
        ceil_age=$((now - ended))
        [ "$ceil_age" -ge 0 ] || ceil_age=0
    fi
    if [ "$reason_now" = "waiter_armed" ]; then
        coord_wake_waiter_hold "$base_since" && return 0
        reason_now="$(coord_wake_hold_reason skip_waiter)"
    fi

    if [ -n "$reason_now" ]; then
        # issue #459: a present human is NEVER forced over. Unlike a busy
        # pane (Claude Code queues a paste into one, so forcing eventually is
        # safe), pasting into a session someone is actively working in is the
        # exact interruption this gate exists to prevent — so no ceiling
        # applies while a human is here, however long that lasts. The inbox
        # payload is already durable (#430); only the nudge waits.
        if [ "$reason_now" = "human_present" ]; then
            return 0
        fi
        # issue #457: a declared pause always waits for its own expiry.
        if [ "$reason_now" = "paused" ]; then
            return 0
        fi
        # Every other reason is self-clearing (debounce) or ceilinged.
        if [ "$reason_now" = "debounce" ] || [ "$reason_now" = "batch_window" ]; then
            return 0
        fi
        # Issue #1087: waiting for corpusminder's decision is bounded by the gate's
        # own timeout, after which it answers "ring"; no ceiling here.
        if [ "$reason_now" = "wake_gate_wait" ]; then
            return 0
        fi
        # Every new item was decided RECORD or ASK_OPERATOR: drop this doorbell.
        # skip exits non-zero when the answer changed meanwhile; re-check next tick.
        if [ "$reason_now" = "wake_gate_record" ]; then
            if EVENTS_LOG="$EVENTS_LOG" COORD_INBOX_DIR="$COORD_INBOX_DIR" "$CMINDER_WAKE_GATE_SCRIPT" skip --project "$PROJECT_DIR" >/dev/null 2>&1; then
                echo "[$(date +%T)] corpusminder wake gate decided no doorbell for the new inbox items — clearing held wake"
                coord_wake_hold_clear_pending
            fi
            return 0
        fi
        # (issue #666) The ceiling guards against a screen match that reads
        # busy forever. A fresh hook "busy" is the session's own word, and
        # its Stop hook rings this doorbell at turn end — no forced paste.
        if [ "$reason_now" = "pane_busy" ] && [ "$(coord_hook_state 2>/dev/null)" = "busy" ]; then
            return 0
        fi
        if [ "$COORD_WAKE_BUSY_CEILING_SECS" -eq 0 ] || [ "$ceil_age" -lt "$COORD_WAKE_BUSY_CEILING_SECS" ]; then
            return 0
        fi
        echo "[$(date +%T)] coordinator wake held for ${reason_now} hit its ${COORD_WAKE_BUSY_CEILING_SECS}s ceiling — delivering anyway"
        log_event coord.wake.defer_ceiling "age=${ceil_age}s reason=$reason_now"
    fi

    local nudge
    nudge="$(coord_inbox_nudge_text)"
    coord_batch_note_ring

    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would deliver held wake: cd $PROJECT_DIR && NON_INTERACTIVE=1 $LLM_START \"$nudge\" (held ${age}s, reason=$held_for)"
        coord_wake_hold_clear_pending
        wake_clock_set "$now"
        return 0
    fi

    echo "[$(date +%T)] delivering held coordinator wake (pending ${age}s, reason=$held_for)..."
    local wake_rc=0
    ( flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 9 && cd "$PROJECT_DIR" && NON_INTERACTIVE=1 "$LLM_START" "$nudge" ) 9>"$COORD_WAKE_LOCK" || wake_rc=$?
    coord_wake_hold_clear_pending
    case "$wake_rc" in
        0)
            echo "[$(date +%T)] held coordinator wake delivered."
            log_event coord.wake.deferred_delivered "age=${age}s trigger=$held_for"
            # issue #456: stamp the shared debounce clock. Pre-#456 this path
            # didn't, so a held delivery left the window looking stale and the
            # next outcome could ring again seconds later.
            wake_clock_set "$now"
            ;;
        3)
            echo "[$(date +%T)] coordinator composer now holds an unsubmitted draft — handing off to the dirty-composer retry"
            log_event coord.wake.deferred "reason=composer_dirty trigger=${held_for}_handoff age=${age}s"
            coord_wake_set_pending "$nudge"
            ;;
        *)
            echo "[$(date +%T)] WARN: held coordinator wake retry exited non-zero (continuing watch)"
            log_event coord.wake.error "trigger=${held_for}_retry rc=$wake_rc age=${age}s"
            coord_batch_unnote_ring
            ;;
    esac
}

# coord_wake_set_pending <prompt>
#
# (issue #422) Records <prompt> as a wake still owed to the coordinator
# after llm-start.sh's reprompt_inject deferred it (rc 3 — composer held
# an unsubmitted human draft; see that function's header comment in
# llm-start.sh). Writes COORD_WAKE_PENDING_FILE atomically (mktemp + mv)
# under COORD_WAKE_LOCK, and — deliberately — never overwrites an already-
# pending prompt: the first deferred wake already instructs a full
# re-triage/re-scan (every default WAKE_PROMPT/OUTBOX_WAKE_PROMPT/
# ACTIVITY_WAKE_PROMPT does), so delivering it late is sufficient to catch
# whatever a second, still-deferred wake would also have said, and
# overwriting would reset the file's mtime — the "since when has this been
# deferred" clock coord_wake_retry_pass's bounded warning depends on —
# for no benefit. Failure to acquire the lock or write the file is
# non-fatal and silent here on purpose: the ORIGINAL caller (on_outcome/
# on_message/on_activity) has already logged coord.wake.deferred before
# calling this, so a lost pending-file write degrades to "wake dropped,
# but visibly logged" rather than a wholly silent failure — the same
# fail-open posture every other best-effort write in this file takes.
coord_wake_set_pending() {
    local prompt="$1"
    (
        flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 9 || exit 0
        [ -e "$COORD_WAKE_PENDING_FILE" ] && exit 0
        local tmp
        tmp="$(mktemp "$(dirname "$COORD_WAKE_PENDING_FILE")/.tmp.coord-wake-pending.XXXXXX")" || exit 0
        printf '%s' "$prompt" > "$tmp" 2>/dev/null && mv -f "$tmp" "$COORD_WAKE_PENDING_FILE" 2>/dev/null || rm -f "$tmp" 2>/dev/null
    ) 9>"$COORD_WAKE_LOCK" || true
}

# coord_wake_clear_pending
#
# (issue #422) Removes both pending-wake files under COORD_WAKE_LOCK —
# called once coord_wake_retry_pass confirms a deferred wake actually
# landed (rc 0 from the retry's own llm-start.sh call).
coord_wake_clear_pending() {
    ( flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 9 && rm -f "$COORD_WAKE_PENDING_FILE" "$COORD_WAKE_PENDING_WARNED_FILE" ) 9>"$COORD_WAKE_LOCK" || true
    # (issue #973) Pending gone means nothing is held behind the composer.
    coord_composer_blocked_clear
}

# coord_composer_blocked_note_dirty
#
# (issue #973) Called by coord_wake_retry_pass each time the retry finds the
# composer still dirty (llm-start.sh rc 3). Stamps the start of the episode on
# the first call; once COMPOSER_DIRTY_ALERT_SECS has passed, emits one
# coord.wake.blocked state=start event and files one needs-you item. Never
# fails the caller: a needs-you.sh failure is logged and the event still stands.
coord_composer_blocked_note_dirty() {
    [ "$COMPOSER_DIRTY_ALERT_SECS" -gt 0 ] || return 0
    local now since="" held label=""
    now=$(date +%s)
    if [ ! -e "$COORD_WAKE_BLOCKED_FILE" ]; then
        printf 'since=%s\n' "$now" > "$COORD_WAKE_BLOCKED_FILE" 2>/dev/null || return 0
        return 0
    fi
    grep -q '^alerted=' "$COORD_WAKE_BLOCKED_FILE" 2>/dev/null && return 0
    since="$(sed -n 's/^since=//p;T;q' "$COORD_WAKE_BLOCKED_FILE" 2>/dev/null)" || since=""
    [[ "$since" =~ ^[0-9]+$ ]] || since="$now"
    held=$((now - since))
    [ "$held" -ge "$COMPOSER_DIRTY_ALERT_SECS" ] || return 0

    local proj mins
    proj="$(basename "$PROJECT_DIR")"
    mins=$((held / 60))
    echo "[$(date +%T)] WARNING: coordinator wakes held ${held}s behind an unsent draft in $SESSION_NAME:coordinator — filing a needs-you item"
    log_event coord.wake.blocked "state=start reason=composer_dirty blocked=${held}s project=$proj"
    if [ "$DRY_RUN" != "1" ] && [ -x "$SCRIPT_DIR/needs-you.sh" ]; then
        label="$(timeout 60 "$SCRIPT_DIR/needs-you.sh" add --project "$PROJECT_DIR" --kind todo --check-source operator \
            --title "$proj coordinator has not been woken for ${mins} minutes: unsent text sits in its input box" \
            --background "The $proj coordinator's input box holds text that was typed but never sent. The watcher will not type over it, so every wake for finished workers and new work is being skipped and retried. Until the text is sent or cleared, nothing gets triaged or dispatched in $proj." \
            --do "Attach with \`tmux attach -t $SESSION_NAME:coordinator\`, then press Enter to send the text or Ctrl-U to clear it." \
            --risk "$proj stays idle while this is open" \
            --rec "Send or clear the text now; the watcher delivers the held wake within a retry or two." \
            --default "The watcher keeps retrying, backing off to every ${COMPOSER_DIRTY_BACKOFF_SECS}s, and closes this item itself when a wake lands." \
            2>/dev/null)" || label=""
        [ -n "$label" ] || log_event coord.wake.blocked "state=needs_you_failed project=$proj"
    fi
    printf 'alerted=%s\nlabel=%s\n' "$now" "$label" >> "$COORD_WAKE_BLOCKED_FILE" 2>/dev/null || true
}

# coord_composer_blocked_clear
#
# (issue #973) Ends the episode coord_composer_blocked_note_dirty opened:
# removes the state file and, if the alert had fired, emits
# coord.wake.blocked state=clear with the total hold time and closes the
# needs-you item. A no-op (one -e test) when no episode is open.
coord_composer_blocked_clear() {
    [ -e "$COORD_WAKE_BLOCKED_FILE" ] || return 0
    local since alerted label now claimed="$COORD_WAKE_BLOCKED_FILE.clearing.${BASHPID:-$$}"
    # (issue #975) The timer loop and the main loop can both reach here at once.
    # mv is atomic: exactly one caller claims the marker and logs/closes; the
    # loser's mv fails and it returns without a second state=clear.
    mv "$COORD_WAKE_BLOCKED_FILE" "$claimed" 2>/dev/null || return 0
    since="$(sed -n 's/^since=//p;T;q' "$claimed" 2>/dev/null)"
    alerted="$(sed -n 's/^alerted=//p;T;q' "$claimed" 2>/dev/null)"
    label="$(sed -n 's/^label=//p;T;q' "$claimed" 2>/dev/null)"
    rm -f "$claimed"
    [ -n "$alerted" ] || return 0
    now=$(date +%s)
    [[ "$since" =~ ^[0-9]+$ ]] || since="$now"
    log_event coord.wake.blocked "state=clear reason=composer_dirty blocked=$((now - since))s project=$(basename "$PROJECT_DIR")"
    if [ -n "$label" ] && [ "$DRY_RUN" != "1" ] && [ -x "$SCRIPT_DIR/needs-you.sh" ]; then
        timeout 60 "$SCRIPT_DIR/needs-you.sh" done "$label" --project "$PROJECT_DIR" >/dev/null 2>&1 || true
    fi
}

# coord_composer_blocked_sweep
#
# (issue #975) Closes a blocked episode nothing else will. Resident mode: no
# pending wake means nothing is held (orphan marker, hand-deleted pending
# file). Split mode: the composer is never typed into and the retry passes are
# off, so a leftover pending wake file cannot be held by a dirty composer;
# any marker is stale and is closed even while that file sits there. Cheap
# when idle (one -e test on the marker).
coord_composer_blocked_sweep() {
    [ -e "$COORD_WAKE_BLOCKED_FILE" ] || return 0
    if coord_split_active || [ ! -e "$COORD_WAKE_PENDING_FILE" ]; then
        coord_composer_blocked_clear
    fi
}

# coord_wake_retry_interval
#
# (issue #973) The cadence run_watch_timer_loop gates coord_wake_retry_pass on:
# COORD_WAKE_RETRY_SECS normally, COMPOSER_DIRTY_BACKOFF_SECS once the blocked
# alert has fired (and only if that is slower).
coord_wake_retry_interval() {
    if [ "$COMPOSER_DIRTY_BACKOFF_SECS" -gt "$COORD_WAKE_RETRY_SECS" ] \
       && grep -q '^alerted=' "$COORD_WAKE_BLOCKED_FILE" 2>/dev/null; then
        printf '%s' "$COMPOSER_DIRTY_BACKOFF_SECS"
    else
        printf '%s' "$COORD_WAKE_RETRY_SECS"
    fi
}

# coord_wake_retry_pass
#
# (issue #422) Re-attempts a wake previously deferred by
# coord_wake_set_pending, on COORD_WAKE_RETRY_SECS's cadence from
# run_watch_timer_loop (see COORD_WAKE_RETRY_SECS's header comment). A
# no-op when nothing is pending. Otherwise re-invokes llm-start.sh with
# the SAME saved prompt through the SAME single injection site every other
# wake path uses (llm-start.sh's reprompt_inject) — no new send-keys
# surface, per this issue's own constraint. A clean delivery (rc 0) clears
# the pending file; a repeat deferral (rc 3) leaves it in place for the
# next tick, so the wake is retried indefinitely and never dropped —
# only the SILENCE around a long-stuck deferral is bounded, via the
# COORD_WAKE_DEFER_WARN_SECS WARN below (see that var's header comment for
# why: reprompt_composer_dirty reads any TUI chrome it doesn't yet
# recognise as a draft — most recently the background-task footer,
# 2026-10-27 — so a wake CAN get stuck on a misread rather than a
# genuine draft, and that needs to be visible to a human, not silent).
#
# (issue #430 self-review) Also checks coordinator_pane_busy before
# retrying: a composer that was dirty (human draft) when first deferred may
# since have been submitted, making the pane busy rather than idle —
# retrying blindly through llm-start.sh's busy-always-clears rule would
# splice this stale wake into that live turn, which is exactly what #430
# exists to prevent. A busy pane on a retry tick just skips this tick
# (coord.wake.skip reason=pane_busy) rather than delivering or escalating —
# the pending file stays in place for the next tick either way.
#
# (issue #497) Before any of that, two guards that fire regardless of pane
# state — either means THIS pending wake has nothing left to accomplish, so
# it clears without ever touching llm-start.sh: coord_inbox_count is now 0
# (reason=inbox_empty), or the coordinator transcript already has a typed
# turn, newer than this pending file, that itself contains the nudge line
# (reason=already_submitted, coord_wake_already_submitted) — the operator
# finished the dirty draft this file was deferred over and submitted it
# themselves before this retry got to it. See coord_wake_hold_retry_pass's
# header comment for the same two guards on that pass, and
# coord_wake_already_submitted's own header comment for the full incident.
coord_wake_retry_pass() {
    if [ ! -e "$COORD_WAKE_PENDING_FILE" ]; then
        # (issue #973) No pending wake means nothing is held: a leftover blocked
        # marker (pending hand-deleted) must not keep its alert open.
        coord_composer_blocked_clear
        return 0
    fi

    local pending_prompt
    pending_prompt="$(cat "$COORD_WAKE_PENDING_FILE" 2>/dev/null)" || return 0
    if [ -z "$pending_prompt" ]; then
        # Empty/unreadable — nothing worth retrying; drop it rather than
        # retry forever on a file that can never satisfy anything.
        coord_wake_clear_pending
        return 0
    fi

    local since now age
    since=$(mtime_epoch "$COORD_WAKE_PENDING_FILE") || since=$(date +%s)
    now=$(date +%s)
    age=$((now - since))

    if [ "$(coord_inbox_count)" = "0" ]; then
        echo "[$(date +%T)] deferred coordinator wake's inbox is now empty — clearing without pasting"
        log_event coord.wake.skip "reason=inbox_empty trigger=retry age=${age}s"
        coord_wake_clear_pending
        return 0
    fi
    # (issue #666) The turn-end hook rang it, or will: a busy coordinator
    # gets the doorbell from its own Stop hook, so don't paste over a turn.
    if coord_hook_rang_since "$since"; then
        log_event coord.wake.skip "reason=hook_rang trigger=retry age=${age}s"
        coord_wake_clear_pending
        return 0
    fi
    if [ "$(coord_hook_state 2>/dev/null)" = "busy" ]; then
        return 0
    fi
    if coord_wake_already_submitted "$since"; then
        echo "[$(date +%T)] operator already submitted the nudge themselves — clearing deferred wake without pasting"
        log_event coord.wake.skip "reason=already_submitted trigger=retry age=${age}s"
        coord_wake_clear_pending
        return 0
    fi

    if [ "$age" -ge "$COORD_WAKE_DEFER_WARN_SECS" ]; then
        local warned_at=0
        if [ -e "$COORD_WAKE_PENDING_WARNED_FILE" ]; then
            warned_at=$(mtime_epoch "$COORD_WAKE_PENDING_WARNED_FILE" 2>/dev/null || echo 0)
        fi
        if [ $((now - warned_at)) -ge "$COORD_WAKE_DEFER_WARN_SECS" ]; then
            echo "[$(date +%T)] WARNING: coordinator wake has been deferred for ${age}s — composer keeps reading dirty on every retry (every ${COORD_WAKE_RETRY_SECS}s); check pane $SESSION_NAME:coordinator for a stuck human draft, or an autofill suggestion being misread as one (docs/tmux-as-channel.md §1d)"
            log_event coord.wake.deferred_stale "age=${age}s"
            touch "$COORD_WAKE_PENDING_WARNED_FILE" 2>/dev/null || true
        fi
    fi

    # issue #430 self-review finding: a composer that was DIRTY (human
    # draft) when this got deferred may since have been SUBMITTED — which
    # makes the pane BUSY (Claude Code processing that turn), not idle.
    # llm-start.sh's reprompt_composer_dirty treats a busy match as always
    # "clear, proceed to paste" (safe for a FRESH wake, since Claude Code
    # queues it) — but blindly retrying through that same path here would
    # splice this stale wake into the middle of the turn the human's draft
    # just started, exactly the incident #430 exists to prevent. Skip this
    # tick (not a ceiling — a genuinely stuck dirty draft still gets the
    # existing indefinite-retry-with-WARN treatment above; this only delays
    # delivery while the pane is ACTIVELY busy) and let the next
    # COORD_WAKE_RETRY_SECS tick re-check.
    #
    # issue #459 widened this from coordinator_pane_busy to the full hold
    # gate: an operator who submitted that draft and is now mid-conversation
    # is the same "don't splice a stale wake into their turn" case, and a
    # dirty composer that has since been submitted is exactly how a session
    # with a live human looks. Same skip-this-tick treatment, whatever the
    # reason.
    # Issue #1087: this prompt already passed the wake gate when it was first
    # rung, so the gate does not hold it again (COORD_WAKE_GATE_OFF).
    local hold_reason
    hold_reason="$(COORD_WAKE_GATE_OFF=1 coord_wake_hold_reason)"
    if [ "$hold_reason" = "waiter_armed" ]; then
        coord_wake_waiter_hold "$since" && return 0
        hold_reason="$(COORD_WAKE_GATE_OFF=1 coord_wake_hold_reason skip_waiter)"
    fi
    if [ -n "$hold_reason" ]; then
        echo "[$(date +%T)] deferred coordinator wake still pending (held: $hold_reason) — retrying next tick"
        log_event coord.wake.skip "reason=$hold_reason trigger=retry age=${age}s"
        return 0
    fi

    echo "[$(date +%T)] retrying deferred coordinator wake (pending ${age}s)..."
    log_event coord.wake.retry "age=${age}s"

    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would retry: cd $PROJECT_DIR && NON_INTERACTIVE=1 $LLM_START <pending prompt, deferred ${age}s>"
        log_event coord.wake.deferred_delivered "age=${age}s dry_run=1"
        coord_wake_clear_pending
        return 0
    fi

    local wake_rc=0
    ( flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 9 && cd "$PROJECT_DIR" && NON_INTERACTIVE=1 "$LLM_START" "$pending_prompt" ) 9>"$COORD_WAKE_LOCK" || wake_rc=$?

    case "$wake_rc" in
        0)
            echo "[$(date +%T)] deferred coordinator wake delivered."
            log_event coord.wake.deferred_delivered "age=${age}s"
            coord_wake_clear_pending
            ;;
        3)
            log_event coord.wake.skip "reason=composer_dirty trigger=retry age=${age}s"
            coord_composer_blocked_note_dirty
            ;;
        *)
            echo "[$(date +%T)] WARN: deferred coordinator wake retry exited non-zero (continuing watch)"
            log_event coord.wake.error "trigger=retry rc=$wake_rc age=${age}s"
            ;;
    esac
}

# Trigger logic — called when a NEW outcome JSON path is observed
# outcome_fold_outbox_msg <ok-outcome-path> <task_id>
#
# (issue #1174) Prints the path of an UNPROCESSED ci-handoff outbox message from
# the same worktree and task_id (exact `task_id: <id>` frontmatter line plus a
# `ci-handoff:` body line), but only while its coord-inbox item still sits
# unarchived — otherwise nothing, and the outcome keeps its own item. A
# decision-needed or other mid-task message never matches: it does not say the
# task finished. Archived messages live in outbox/processed/ and are not matched.
outcome_fold_outbox_msg() {
    local path="$1" task_id="$2" outbox hits f
    [ -n "$task_id" ] || return 0
    outbox="$(dirname "$(dirname "$path")")/outbox"
    [ -d "$outbox" ] || return 0
    hits="$(grep -lxF -- "task_id: $task_id" "$outbox"/*.md 2>/dev/null || true)"
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        grep -q '^ci-handoff:' "$f" 2>/dev/null || continue
        grep -qF -- "Triggering message: $f" "$COORD_INBOX_DIR"/*.md 2>/dev/null || continue
        printf '%s' "$f"
        return 0
    done <<< "$hits"
}

on_outcome() {
    local path="$1"
    local now issue outcome task_id is_correction
    now=$(date +%s)

    issue=$(outcome_path_issue "$path")
    task_id=$(outcome_path_task_id "$path")
    case "$path" in
        *.ok.json)  outcome=ok ;;
        *.err.json) outcome=err ;;
        *)          outcome=unknown ;;
    esac

    # issue #468: recognize a check-fail retry's corrected record (a
    # DIFFERENT filename for a task_id already announced once — see
    # OUTCOME_TASK_ANNOUNCED's and outcome_path_task_id's own comments)
    # before it can fire a second real coordinator wake for the same brief.
    # Marked immediately, not after any of the work below, so this task_id
    # is "announced" the instant its FIRST completion is seen — regardless
    # of whether that first wake ends up held/deferred by debounce further
    # down; a correction must never get to add a second episode.
    is_correction=0
    [ -n "${OUTCOME_TASK_ANNOUNCED[$task_id]:-}" ] && is_correction=1
    OUTCOME_TASK_ANNOUNCED["$task_id"]=1

    if [ "$is_correction" = "1" ]; then
        log_event worker.finish.corrected "issue=$issue outcome=$outcome task_id=$task_id path=$path"
    else
        log_event worker.finish "issue=$issue outcome=$outcome path=$path"
    fi

    # issue #594: 📬 reflects the outcome JSON's OWN task_state field
    # (copied straight from the worker's status file by write_outcome) —
    # "done-no-pr" is the one state that means "nothing more for this
    # worker to do, and nothing to merge" (ready-for-review has a PR for
    # pr_poll_pass's own sweep to flag 👀 on; blocked gets ✋ instead, from
    # whatever decision-needed outbox message a blocked worker is expected
    # to have posted — see worker.md's status contract). Runs for a
    # correction too (a check-fail retry can flip the recorded state), so
    # the flag always reflects the LATEST outcome for this task_id, not
    # just its first announcement.
    if [ "$HAVE_JQ" = "1" ] && [ -r "$path" ]; then
        local outcome_task_state
        outcome_task_state="$(jq -r '.task_state // empty' "$path" 2>/dev/null)" || outcome_task_state=""
        if [ "$outcome_task_state" = "done-no-pr" ]; then
            set_window_flag "iss-$issue" "📬" "worker_finish_no_pr task_id=$task_id"
        else
            clear_window_flag "iss-$issue" "📬" "worker_finish_state=${outcome_task_state:-unknown} task_id=$task_id"
        fi
    fi

    # Audit posting fires for EVERY outcome (not gated by wake-debounce).
    # The sweep is idempotent via .posted markers, so repeated calls are
    # cheap, and we don't want auditing to be coalesced — every finished
    # task should get its comment posted.
    if [ "$POST_OUTCOMES" = "1" ]; then
        if [ "$DRY_RUN" = "1" ]; then
            echo "[$(date +%T)] [DRY] would: $SWEEP $PROJECT_DIR"
            log_event sweep.dry "issue=$issue"
        else
            echo "[$(date +%T)] sweep: posting outcomes…"
            log_event sweep.run "issue=$issue"
            "$SWEEP" "$PROJECT_DIR" || {
                echo "[$(date +%T)] WARN: sweep returned non-zero (continuing watch)"
                log_event sweep.error "issue=$issue"
            }
        fi
    fi

    # issue #430: the inbox write is UNCONDITIONAL, before the debounce
    # check below — a burst of outcomes landing inside one coalesced
    # doorbell window still produces one coord-inbox/*.md file PER outcome
    # (only the doorbell paste itself, below, is coalesced to one nudge).
    # This is also what fixes the "content existed nowhere but the failed
    # paste" gap a coord.wake.submit_failed used to leave (see this file's
    # own header comment): the payload is durable before any paste attempt.
    # issue #1174: an ok outcome whose task already has an unprocessed ci-handoff
    # message with a live inbox item gets no inbox item of its own (the item is
    # not edited: a touched file would be re-announced by the inbox poll) — one item per
    # finished task. The slot-freeing autoclose pass still runs; no doorbell,
    # because the outbox message's own wake covers it. Reverse order (outbox
    # arrives AFTER the ok outcome) is not merged: the outcome item is already
    # on disk by then. err outcomes and ok outcomes with no outbox keep theirs.
    local fold_msg=""
    [ "$outcome" = "ok" ] && [ "$ONCE" != "1" ] && [ "$is_correction" = "0" ] && fold_msg="$(outcome_fold_outbox_msg "$path" "$task_id")" || fold_msg=""
    if [ -n "$fold_msg" ] && [ "$DRY_RUN" != "1" ]; then
        log_event watch.outcome_folded "task=$task_id issue=$issue msg=$fold_msg"
        echo "[$(date +%T)] outcome: $path — folded into outbox message $fold_msg, no separate inbox item"
        if [ "$WATCHER_AUTOCLOSE" = "1" ]; then
            cleanup_eligible_workers outcome
        fi
        return 0
    fi

    if [ "$DRY_RUN" = "1" ]; then
        echo "[$(date +%T)] [DRY] would write coord-inbox entry: issue=$issue outcome=$outcome path=$path"
    else
        if coord_inbox_write outcome "$(printf '%s\n\nTriggering outcome: issue=%s outcome=%s path=%s\n' "$WAKE_PROMPT" "$issue" "$outcome" "$path")"; then
            log_event coord.inbox.write "issue=$issue trigger=outcome:$(basename "$path")"
        else
            echo "[$(date +%T)] WARN: failed to write coord-inbox entry for $path" >&2
        fi
    fi

    # issue #468: a correction gets logged (above) and durably recorded (the
    # sweep post + coord-inbox write above already ran) but never a second
    # doorbell paste — the coordinator already got a real wake for this
    # task_id and will pick up the corrected content on its own next wake
    # (any trigger), per #430's "the inbox is durable, the paste is just a
    # nudge" design. Stopping here also skips autoclose/debounce/hold-state
    # bookkeeping below, none of which a correction should touch.
    #
    # KNOWN TRADEOFF (self-review of this PR, not yet acted on): unlike the
    # debounce/hold-busy paths below, a correction never marks
    # COORD_WAKE_HOLD_PENDING_FILE — so if this correction's outcome is the
    # LAST event of the watcher's session (nothing else ever wakes the
    # coordinator again), its coord-inbox entry can sit unread indefinitely.
    # Same failure shape #456 fixed for debounce collisions ("zero doorbells
    # was the bug"), deliberately left open here because closing it would
    # need a bounded, correction-specific eventual-delivery timer distinct
    # from the debounce/busy retry machinery (which exists to coalesce
    # bursts, not to guarantee a single deferred delivery) — worth a
    # follow-up issue, not a same-session fix on top of two other findings.
    if [ "$is_correction" = "1" ]; then
        echo "[$(date +%T)] outcome: $path — correction of an already-announced task_id=$task_id, no second wake"
        return
    fi

    # issue #456: a debounced doorbell is HELD, not dropped. Pre-#456 this
    # returned outright, so when two workers finished inside one window the
    # second outcome's inbox item had no doorbell attached at all and could
    # sit unread until some unrelated later wake — measured at ~11h in the
    # 2026-09-22 SAMlytics incident. Marking it pending hands it to
    # coord_wake_hold_retry_pass, which rings once the window passes; N
    # skipped doorbells coalesce into one "Inbox: N item(s)" nudge, which is
    # the intended outcome. Zero doorbells was the bug.
    #
    # issue #765: split mode starts a work run instead (no debounce, no pane
    # gates, nothing typed). The inbox item is already on disk; the autoclose
    # pass below still runs first so the run sees fresh worker slots.
    if coord_split_active; then
        if [ "$WATCHER_AUTOCLOSE" = "1" ]; then
            echo "[$(date +%T)] running autoclose pass before work run..."
            cleanup_eligible_workers outcome
        fi
        echo "[$(date +%T)] outcome: $path"
        coord_split_wake "outcome:$(basename "$path")" once
        return 0
    fi
    if wake_debounced; then
        echo "[$(date +%T)] outcome: $path — within debounce window (${DEBOUNCE_SECS}s), holding doorbell for retry"
        log_event coord.wake.defer "issue=$issue reason=debounce window=${DEBOUNCE_SECS}s trigger=outcome"
        coord_wake_hold_mark_pending debounce
        return
    fi

    # Free slots from parked + PR-safe workers (PRs merged/closed) before
    # the coordinator wakes — otherwise its slot computation sees stale
    # alive-worker counts and reports cap-reached when wave 2 should fire.
    if [ "$WATCHER_AUTOCLOSE" = "1" ]; then
        echo "[$(date +%T)] running autoclose pass before wake..."
        cleanup_eligible_workers outcome
    fi

    echo "[$(date +%T)] outcome: $path"

    # issue #430/#459: don't paste a doorbell into a coordinator pane that
    # isn't free to take it. #430 covered "mid-turn" — Claude Code queues an
    # ill-timed paste and delivers it as an unrelated ❯ user turn spliced
    # into whatever the coordinator was already doing (the fand-app swarm PR
    # #1108 merge-turn incident, 2026-09-16). #459 added "the operator is
    # sitting here working" — a pane between turns reads idle, which is
    # exactly when someone is reading and thinking. coord_wake_hold_reason
    # is the single gate; see its header for the reason vocabulary.
    #
    # This gate sits BEFORE maybe_auto_compact too: a /compact injection is
    # itself a paste into the same composer, so there's nothing safe to
    # attempt while held either.
    local hold_reason
    hold_reason="$(coord_wake_hold_reason)"
    if [ -n "$hold_reason" ]; then
        echo "[$(date +%T)] coordinator not free to take a doorbell ($hold_reason) — deferring, will retry"
        log_event coord.wake.defer "issue=$issue reason=$hold_reason trigger=outcome"
        coord_wake_hold_mark_pending "$hold_reason"
    else
        maybe_auto_compact wake

        echo "[$(date +%T)] waking coordinator..."
        local nudge
        nudge="$(coord_inbox_nudge_text)"
        coord_batch_note_ring
        log_event coord.wake "issue=$issue trigger=$(basename "$path")"

        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would: cd $PROJECT_DIR && NON_INTERACTIVE=1 $LLM_START \"$nudge\""
        else
            # Run llm-start.sh in a subshell so its `set -e` doesn't kill us.
            # NON_INTERACTIVE=1 prevents auto-attach; coordinator runs detached
            # in its tmux session. flock's COORD_WAKE_LOCK (issue #392) so this
            # can't race on_activity's own llm-start.sh call from a different
            # OS process — see that lock's header comment. -w (not an unbounded
            # wait) plus && (not `;`) so EITHER a lock timeout OR a flock error
            # skips the unlocked llm-start.sh call entirely, falling through to
            # the same error handling below.
            local wake_rc=0
            ( flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 9 && cd "$PROJECT_DIR" && NON_INTERACTIVE=1 "$LLM_START" "$nudge" ) 9>"$COORD_WAKE_LOCK" || wake_rc=$?
            if [ "$wake_rc" = "3" ]; then
                # issue #422: llm-start.sh's reprompt_inject found the composer
                # holding an unsubmitted human draft and refused to paste over
                # it. Not an error — persist the prompt for coord_wake_retry_pass
                # (run_watch_timer_loop, COORD_WAKE_RETRY_SECS) instead of
                # dropping it; see coord_wake_set_pending's header comment for
                # why it's a file, not a plain global.
                echo "[$(date +%T)] coordinator composer holds an unsubmitted draft — deferring wake, will retry"
                log_event coord.wake.deferred "issue=$issue reason=composer_dirty"
                coord_wake_set_pending "$nudge"
            elif [ "$wake_rc" != "0" ]; then
                echo "[$(date +%T)] WARN: coordinator wake exited non-zero (continuing watch)"
                log_event coord.wake.error "issue=$issue rc=$wake_rc"
                coord_batch_unnote_ring
            else
                # issue #422 self-review finding: this fresh wake just landed
                # directly — drop any STALE prompt left over from an earlier
                # deferral (coord_wake_set_pending never overwrites a pending
                # entry, so one could still be sitting there from before the
                # composer cleared). Without this, coord_wake_retry_pass would
                # later deliver that stale prompt as a redundant duplicate wake,
                # even though the coordinator already has fresher instructions.
                # No-op (cheap) when nothing was pending.
                coord_wake_clear_pending
                # issue #430 self-review finding, same class as #422's above:
                # a PRIOR outcome/message could have busy-marked a pending
                # doorbell (coord_wake_hold_mark_pending) that hasn't been
                # retried yet — if the pane went idle and THIS wake pasted
                # directly (this branch) before coord_wake_hold_retry_pass's
                # next tick, that marker is now stale. Left uncleared,
                # coord_wake_hold_retry_pass would still deliver a SECOND,
                # redundant nudge once its tick runs, even though the
                # coordinator already got one just now.
                coord_wake_hold_clear_pending
            fi
        fi
    fi
    [ "${hold_reason:-}" = "batch_window" ] || wake_clock_set "$now"

    if [ "$ONCE" = "1" ]; then
        echo "[$(date +%T)] ONCE=1 — exiting after first wake."
        log_event watch.exit "reason=once"
        # Brief grace period so the pane-echo tail (issue #38) catches up on
        # this burst of writes (worker.finish, watch.autoclose, coord.wake,
        # watch.exit) before cleanup_on_exit kills it — without this, a
        # fast ONCE=1 exit can race past tail's polling interval and
        # silently drop the last few lines from stdout (the log file
        # itself is unaffected either way). 1.5s (not 0.2s) deliberately:
        # this smoke-test-only path has to clear tail's WORST-CASE
        # interval, not the GNU --sleep-interval=0.2 fast path above — a
        # non-GNU tail without that flag falls back to its own default
        # (commonly ~1.0s), and ONCE=1 is never on the real long-running
        # daemon's hot path, so the extra latency here is free.
        [ "$WATCHER_QUIET" = "1" ] || sleep 1.5
        exit 0
    fi
}

# on_message <outbox-message-path>
#
# (issue #129) A worker dropped a message file into its
# `.swarm/tasks/outbox/`. Wake the coordinator with a message-triage prompt.
# Mirrors on_outcome's shape (inbox write -> debounce -> busy gate ->
# pre-wake compact -> llm-start -> ONCE) minus the outcome-only steps: no
# sweep (nothing to post — the message IS the payload) and no autoclose
# pass (a message never frees a slot).
on_message() {
    local path="$1"
    local now issue
    now=$(date +%s)
    issue=$(msg_issue "$path")
    log_event worker.message "issue=$issue path=$path"

    # issue #1309: the coordinator (or a worker) may archive the message to
    # outbox/processed/ between the watcher event and this read. Skip it with a
    # logged reason; the reads below also tolerate a vanish mid-handler (set -e
    # would otherwise kill the watcher with the sed/awk exit status 2).
    if [ ! -f "$path" ]; then
        log_event worker.message.skip "issue=$issue reason=archived_before_read path=$path"
        return 0
    fi

    # Default prompt is built per-event so it can name the triggering file,
    # but it always instructs a full outbox scan — that's what makes the
    # debounce below safe (coalesced messages surface on the next wake) and
    # what picks up messages that predate this watcher process.
    local wake_prompt="$OUTBOX_WAKE_PROMPT"
    if [ -z "$wake_prompt" ]; then
        wake_prompt="Worker iss-$issue posted a message to its outbox: $path. List every unprocessed message with: for wt in \$($LLM_SWARM_DIR/scripts/list-own-worktrees.sh $PROJECT_DIR); do ls \"\$wt\"/.swarm/tasks/outbox/*.md 2>/dev/null; done — then, oldest first, read each and act on its kind (fyi: note it in your status picture; decision-needed: decide or surface to the operator; brief-draft: review the drafted brief and dispatch it via provision-worker.sh or requeue.sh if warranted, otherwise tell the operator why not). After handling a message, archive it: mkdir -p <its-outbox>/processed && mv <message> <its-outbox>/processed/. Never leave a handled message in outbox/ — unarchived means unread."
    fi

    # issue #430: unconditional inbox write — see on_outcome's identical
    # step for the full rationale.
    if [ "$DRY_RUN" = "1" ]; then
        echo "[$(date +%T)] [DRY] would write coord-inbox entry: issue=$issue path=$path"
    else
        local ob_kind ob_body ob_tid ob_hdr
        ob_kind=""; ob_tid=""
        ob_hdr="$(sed -n '1,10p' "$path" 2>/dev/null)" || ob_hdr=""
        [[ "$ob_hdr" =~ (^|$'\n')kind:[[:space:]]*([A-Za-z_-]+) ]] && ob_kind="${BASH_REMATCH[2]}"
        [[ "$ob_hdr" =~ (^|$'\n')task_id:[[:space:]]*([^[:space:]]+) ]] && ob_tid="${BASH_REMATCH[2]}"
        ob_body="$(awk 'NR==1 && /^---$/ {fm=1; next} fm && /^---$/ {fm=0; next} !fm' "$path" 2>/dev/null)" || ob_body=""
        ob_body="${ob_body:0:2000}"
        if coord_inbox_write outbox "$(printf '%s\n\nTriggering message: %s\n' "$wake_prompt" "$path")" \
            "$(coord_meta issue="$issue" outboxKind="$ob_kind" taskId="$ob_tid" outboxBody="$ob_body" outboxPath="$path")"; then
            log_event coord.inbox.write "issue=$issue trigger=outbox:$(basename "$path")"
        else
            echo "[$(date +%T)] WARN: failed to write coord-inbox entry for $path" >&2
        fi
    fi

    # issue #456 — see on_outcome's identical branch for the full rationale
    # (hold, don't drop; the outbox path had the same hole).
    #
    # issue #765: split mode starts a work run instead; see on_outcome.
    if coord_split_active; then
        echo "[$(date +%T)] message: $path"
        coord_split_wake "outbox:$(basename "$path")" once
        return 0
    fi
    if wake_debounced; then
        echo "[$(date +%T)] message: $path — within debounce window (${DEBOUNCE_SECS}s), holding doorbell for retry"
        log_event coord.wake.defer "issue=$issue reason=debounce window=${DEBOUNCE_SECS}s trigger=outbox"
        coord_wake_hold_mark_pending debounce
        return
    fi

    echo "[$(date +%T)] message: $path"

    # issue #430/#459: same doorbell hold gate as on_outcome — see that
    # function's identical branch for the full rationale.
    local hold_reason
    hold_reason="$(coord_wake_hold_reason)"
    if [ -n "$hold_reason" ]; then
        echo "[$(date +%T)] coordinator not free to take a doorbell ($hold_reason) — deferring, will retry"
        log_event coord.wake.defer "issue=$issue reason=$hold_reason trigger=outbox"
        coord_wake_hold_mark_pending "$hold_reason"
    else
        maybe_auto_compact wake

        echo "[$(date +%T)] waking coordinator (outbox)..."
        local nudge
        nudge="$(coord_inbox_nudge_text)"
        coord_batch_note_ring
        log_event coord.wake "issue=$issue trigger=outbox:$(basename "$path")"

        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would: cd $PROJECT_DIR && NON_INTERACTIVE=1 $LLM_START \"$nudge\""
        else
            # flock's COORD_WAKE_LOCK (issue #392, bounded -w) — see its
            # header comment and on_outcome's call site above for why -w/&&.
            local wake_rc=0
            ( flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 9 && cd "$PROJECT_DIR" && NON_INTERACTIVE=1 "$LLM_START" "$nudge" ) 9>"$COORD_WAKE_LOCK" || wake_rc=$?
            if [ "$wake_rc" = "3" ]; then
                # issue #422 — see on_outcome's identical branch for the full
                # rationale.
                echo "[$(date +%T)] coordinator composer holds an unsubmitted draft — deferring wake, will retry"
                log_event coord.wake.deferred "issue=$issue reason=composer_dirty trigger=outbox"
                coord_wake_set_pending "$nudge"
            elif [ "$wake_rc" != "0" ]; then
                echo "[$(date +%T)] WARN: coordinator wake exited non-zero (continuing watch)"
                log_event coord.wake.error "issue=$issue trigger=outbox rc=$wake_rc"
                coord_batch_unnote_ring
            else
                # issue #422 self-review finding — see on_outcome's identical
                # branch for the full rationale (drop a stale pending prompt
                # now that a fresh one just landed directly).
                coord_wake_clear_pending
                # issue #430 self-review finding — see on_outcome's identical
                # branch for the full rationale (drop a stale busy-pending
                # marker too, or coord_wake_hold_retry_pass's next tick would
                # deliver a redundant second nudge).
                coord_wake_hold_clear_pending
            fi
        fi
    fi
    [ "${hold_reason:-}" = "batch_window" ] || wake_clock_set "$now"

    if [ "$ONCE" = "1" ]; then
        echo "[$(date +%T)] ONCE=1 — exiting after first wake."
        log_event watch.exit "reason=once"
        # Same pane-echo grace period as on_outcome's ONCE path — see the
        # comment there for why 1.5s.
        [ "$WATCHER_QUIET" = "1" ] || sleep 1.5
        exit 0
    fi
}

# on_inbox_drop <coord-inbox-md-path>
#
# (issue #461) A *.md file landed in COORD_INBOX_DIR itself. Before this,
# nothing watched that directory for arrivals — on_outcome/on_message/
# on_activity/the stall/stranded-brief/worktree-vanished sweeps all write
# there via coord_inbox_write, but each of THOSE already attempts its own
# wake right after writing, so the gap was invisible as long as every
# coord-inbox file came from one of them. The case this closes is a file
# dropped there by something ELSE — a util-pane driver script signaling
# job completion into the inbox is the documented #430 idiom for "tell the
# coordinator something without polling" — which no dispatch path ever
# observed: the reported incident left a done-note sitting unannounced for
# 2h23m (coordinator idle, zero workers, so zero outcome/outbox events ever
# gave it a chance to ride along on an unrelated wake).
#
# External producers should write the same way coord_inbox_write does —
# a tmp file elsewhere plus an atomic `mv` into COORD_INBOX_DIR, never an
# in-place truncate+write (`echo ... > done.md` over an existing file) —
# for two reasons self-review found (round 6): (1) the inotify backend
# only arms on create/moved_to, so an in-place rewrite of an existing
# filename fires neither and is never seen at all; (2) on the poll
# backend, a non-atomic write caught mid-write can get its marker touched
# before the write finishes, making the finished file look "newer than
# its own marker" to the round-4 freshness check and ring a second,
# spurious doorbell for what was really one note. Both go away if the
# file only ever appears via a single atomic rename.
#
# No coord_inbox_write call here — the file already exists; this is purely
# the missing wake ATTEMPT, run through the same debounce/hold-gate/
# llm-start path as on_outcome/on_message/on_activity. The COORD_INBOX_
# SELF_DIR marker is what keeps this from re-litigating the SAME file's
# wake more than once, for either of two reasons a re-scan can see the
# same path again: (1) one of on_outcome/on_message/on_activity/the
# periodic sweeps already wrote it and decided its own wake (coord_
# inbox_write touches the marker before it even does the mv — see that
# function's header), or (2) dispatch_inbox_drops itself already decided
# this exact file on an earlier pass and the note is simply still sitting
# there unprocessed (run_poll's POLL_SECS tick, by design, re-lists every
# unarchived file on every pass — see scan_inbox_drops' header for why it
# carries no baseline/seen-state of its own). Either way, finding the
# marker here means a decision for this filename already happened — UNLESS
# the note's own mtime is now newer than the marker's, which only happens
# when something rewrote the file under that name after the marker was set
# (a fixed-name producer reusing e.g. "done.md" for a second, later note);
# that case is treated as a fresh arrival rather than skipped (self-review
# round 4). Otherwise, this call creates the marker itself for case (2)
# before doing anything else, so the NEXT re-scan (one second later, by
# default) doesn't redecide it too. A first version of this fix instead
# assumed wake_debounced() would
# always see a clock the original caller just set and hold this as a
# harmless no-op — true at the default DEBOUNCE_SECS=30, but this file's
# own tests run several scenarios at DEBOUNCE_SECS=0, where nothing
# stopped this function from re-deciding the SAME wake a second time
# through a different path and racing coord_wake_hold_retry_pass/
# coord_wake_retry_pass for who delivers it (caught by
# test-coordinator-inbox.sh's busy-pane-defer case misfiring as a direct
# delivery instead of the expected deferred one). The marker is never
# removed here — on a lost race it would just mean this one file's
# arrival got the "probably debounced" treatment again, mirroring the
# cost of a lost marker described in coord_inbox_write's own header — and
# coord_inbox_write's 60-minute sweep prunes stale markers whenever it
# runs. That sweep only runs from inside coord_inbox_write itself, though
# (self-review round 9) — in this issue's own idle/no-workers conditions,
# nothing may call it again for a long time, so a marker for a file an
# external producer writes just once can sit around well past 60 minutes.
# Accepted: the marker is a few bytes, and the cost of one surviving is a
# single harmless no-op re-scan, not unbounded growth of anything that
# matters. The already-decided case returns with no
# logging at all — see its own comment below (self-review round 5): a
# still-pending note is re-seen on every POLL_SECS tick for as long as it
# sits unarchived, so logging there would grow events.log unboundedly for
# precisely the long-pending notes this issue exists to handle.
on_inbox_drop() {
    local path="$1"
    local now self_marker marker_mtime note_mtime
    now=$(date +%s)

    self_marker="$COORD_INBOX_SELF_DIR/$(basename "$path").self"
    if [ -e "$self_marker" ]; then
        # Self-review (#461 round 4): a bare existence check means an
        # external producer that reuses a fixed filename (the incident's own
        # note was literally "parity7-sweep-done.md", not a unique name) gets
        # permanently swallowed after its first use — coord_inbox_write's
        # 60-minute sweep only prunes a marker once its note is gone, and in
        # the incident's own idle/no-workers conditions coord_inbox_write may
        # never run again to do that pruning. mtime_epoch comparison closes
        # this without needing coord_inbox_write to run at all: the marker is
        # always touched no later than the note's own content-write (see
        # coord_inbox_write's header, and the mkdir+touch a few lines below
        # for the external-first-sight case), so a note whose mtime is
        # strictly newer than its marker's can only mean the file was
        # rewritten after that decision — a genuinely new arrival under an
        # old name, not the same one being re-seen. mtime_epoch's 1-second
        # resolution (same as every other staleness check in this file)
        # leaves a theoretical gap if the SAME filename gets rewritten twice
        # inside one wall-clock second — accepted, not closed: the producers
        # this closes for are periodic driver scripts, not a sub-second
        # retry loop (self-review round 5).
        # Self-review round 8: under this script's set -e, a plain
        # var="$(cmd)" assignment propagates cmd's exit status — and
        # mtime_epoch fails if the note gets archived between
        # scan_inbox_drops listing it and this stat (routine: the poll
        # backend re-stats every pending note every second). Unguarded,
        # that would abort the whole watcher process. `|| true` keeps a
        # failed stat as an empty value instead, and a vanished note is
        # simply nothing left to decide.
        # Explicit "return 0": a bare `return` here would propagate the
        # just-failed `[ -e ]` test's own nonzero status, and both of this
        # function's callers invoke it as a bare statement under set -e —
        # the exact hazard this whole guard exists to avoid, just moved
        # one line earlier.
        [ -e "$path" ] || return 0
        marker_mtime="$(mtime_epoch "$self_marker")" || true
        note_mtime="$(mtime_epoch "$path")" || true
        if [ -z "$marker_mtime" ] || [ -z "$note_mtime" ] || [ "$note_mtime" -le "$marker_mtime" ]; then
            # Already decided and the note hasn't changed since — silent,
            # on purpose (self-review round 5): scan_inbox_drops carries no
            # baseline, so every unarchived note is re-listed on every
            # POLL_SECS tick for as long as it sits waiting — logging here
            # would grow events.log (and this process's own stdout log)
            # without bound for exactly the long-pending notes this issue
            # cares about: the incident's own note sat 2h23m, which at the
            # default POLL_SECS would be ~7,000 lines; a day-old note would
            # be ~43,000. Explicit "return 0" for the same reason as the
            # [ -e "$path" ] guard above — this function is always called
            # as a bare statement under set -e.
            return 0
        fi
        echo "[$(date +%T)] inbox: $path — stale marker predates this note's content (filename reused since the last decision), treating as a new arrival"
        log_event coord.inbox.drop.stale_marker "path=$path marker_mtime=$marker_mtime note_mtime=$note_mtime"
    fi
    log_event coord.inbox.drop "path=$path"
    mkdir -p "$COORD_INBOX_SELF_DIR" 2>/dev/null || true
    touch "$self_marker" 2>/dev/null || true

    # issue #765: split mode starts a work run for the new inbox file (an
    # operator note, say) instead of typing a doorbell; see on_outcome.
    if coord_split_active; then
        echo "[$(date +%T)] inbox: $path"
        coord_split_wake "inbox_drop:$(basename "$path")" once
        return 0
    fi

    if wake_debounced; then
        echo "[$(date +%T)] inbox: $path — within debounce window (${DEBOUNCE_SECS}s), holding doorbell for retry"
        log_event coord.wake.defer "reason=debounce window=${DEBOUNCE_SECS}s trigger=inbox_drop"
        coord_wake_hold_mark_pending debounce
        return
    fi

    echo "[$(date +%T)] inbox: $path"

    # issue #430/#459: same doorbell hold gate as on_outcome/on_message —
    # see on_outcome's identical branch for the full rationale.
    local hold_reason
    hold_reason="$(coord_wake_hold_reason)"
    if [ -n "$hold_reason" ]; then
        echo "[$(date +%T)] coordinator not free to take a doorbell ($hold_reason) — deferring, will retry"
        log_event coord.wake.defer "reason=$hold_reason trigger=inbox_drop"
        coord_wake_hold_mark_pending "$hold_reason"
    else
        maybe_auto_compact wake

        echo "[$(date +%T)] waking coordinator (inbox drop)..."
        local nudge
        nudge="$(coord_inbox_nudge_text)"
        coord_batch_note_ring
        log_event coord.wake "trigger=inbox_drop:$(basename "$path")"

        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would: cd $PROJECT_DIR && NON_INTERACTIVE=1 $LLM_START \"$nudge\""
        else
            local wake_rc=0
            ( flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 9 && cd "$PROJECT_DIR" && NON_INTERACTIVE=1 "$LLM_START" "$nudge" ) 9>"$COORD_WAKE_LOCK" || wake_rc=$?
            if [ "$wake_rc" = "3" ]; then
                echo "[$(date +%T)] coordinator composer holds an unsubmitted draft — deferring wake, will retry"
                log_event coord.wake.deferred "reason=composer_dirty trigger=inbox_drop"
                coord_wake_set_pending "$nudge"
            elif [ "$wake_rc" != "0" ]; then
                echo "[$(date +%T)] WARN: coordinator wake exited non-zero (continuing watch)"
                log_event coord.wake.error "trigger=inbox_drop rc=$wake_rc"
                coord_batch_unnote_ring
            else
                coord_wake_clear_pending
                coord_wake_hold_clear_pending
            fi
        fi
    fi
    [ "${hold_reason:-}" = "batch_window" ] || wake_clock_set "$now"

    if [ "$ONCE" = "1" ]; then
        echo "[$(date +%T)] ONCE=1 — exiting after first wake."
        log_event watch.exit "reason=once"
        # Same pane-echo grace period as on_outcome's ONCE path — see the
        # comment there for why 1.5s.
        [ "$WATCHER_QUIET" = "1" ] || sleep 1.5
        exit 0
    fi
}

# on_activity <lines>
#
# (issue #392) activity_poll_pass found operator activity (PR merge / issue
# close) with no other wake path — see WATCH_ACTIVITY_POLL_SECS's header
# comment. Called from the run_watch_timer_loop background process (not
# the main inotify/poll loop that calls on_outcome/on_message) — its own
# debounce clock, LAST_ACTIVITY_WAKE, keeps it from being swallowed by, or
# swallowing, an unrelated outcome/outbox wake.
#
# (issue #430) INBOX-ONLY, no doorbell: unlike on_outcome/on_message, this
# never calls llm-start.sh at all. An activity-poll finding only matters
# the next time the coordinator speaks — "something you may be reporting
# as pending was resolved in the GitHub web UI" is never urgent enough to
# justify interrupting a live turn or a busy-pane retry/ceiling dance — and
# prompts/coordinator.md's "Inbox" section already has the coordinator
# scanning coord-inbox/ at the start of every turn and after finishing an
# operator request, which is sufficient delivery. This also removes the
# COORD_WAKE_LOCK cross-process race this function used to need to guard
# against (issue #392 self-review) — coord_inbox_write's own mktemp+mv is
# safe against concurrent writers on its own, no lock required.
#
# Returns 1 on a debounced skip OR a failed inbox write, 0 otherwise — the
# caller, activity_poll_pass, only marks its ACTIVITY_ANNOUNCED_PR/_ISSUE
# dedup maps on a 0 return, so a finding that didn't actually get recorded
# stays eligible for a later tick to retry rather than being marked
# "announced" for a write that never landed. DRY_RUN always counts as
# success (0), matching every other side-effecting pass in this file.
on_activity() {
    local lines="$1"
    local now
    now=$(date +%s)

    if [ $((now - LAST_ACTIVITY_WAKE)) -lt "$DEBOUNCE_SECS" ]; then
        echo "[$(date +%T)] activity: within debounce window (${DEBOUNCE_SECS}s), skipping"
        log_event coord.wake.skip "reason=debounce window=${DEBOUNCE_SECS}s trigger=activity_poll"
        return 1
    fi

    local body="$ACTIVITY_WAKE_PROMPT"
    if [ -z "$body" ]; then
        body="A periodic gh-search poll (issue #392) found GitHub activity that didn't come through the usual worker-outcome wake path — most likely the operator resolved it directly in the GitHub web UI while this swarm's workers for it were already reaped:
$lines
Re-check your own picture of outstanding decisions/PRs/issues against this (gh pr list / gh issue list) and correct anything you were still reporting as pending on these."
    fi

    echo "[$(date +%T)] activity: detected — writing to coordinator inbox (no doorbell, issue #430)"

    local write_ok=1
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would write coord-inbox activity entry"
    else
        local a_prs a_issues
        a_prs="$(grep -oE '(PR|pull/) ?#?[0-9]+' <<<"$lines" | grep -oE '[0-9]+' | sort -un | paste -sd, -)"
        a_issues="$(grep -oE '[Ii]ssue #[0-9]+' <<<"$lines" | grep -oE '[0-9]+' | sort -un | paste -sd, -)"
        # No single subject: send every PR/issue the findings name, never one "primary".
        if coord_inbox_write activity "$body" "$(coord_meta prs="$a_prs" issues="$a_issues")"; then
            log_event coord.inbox.write "trigger=activity_poll"
        else
            echo "[$(date +%T)] WARN: failed to write coord-inbox activity entry" >&2
            write_ok=0
        fi
    fi

    [ "$write_ok" = "1" ] || return 1
    LAST_ACTIVITY_WAKE=$now
    return 0
}

# stall_wake_pass
#
# (issue #366 Part A) Ticked from its own background loop, run_stall_wake_loop,
# on STALL_WAKE_SECS — not from any worker event, since the whole point is to
# resurface a swarm where no worker event is ever going to arrive. Mirrors
# on_message's shape (inbox write -> debounce/hold gate -> pre-wake compact ->
# llm-start -> ONCE) with no triggering path to name and no autoclose/sweep
# (nothing finished; there's nothing to post or reap).
#
# "No wake of any kind delivered for STALL_WAKE_SECS" is read off
# wake_clock_get — the same on-disk clock on_outcome/on_message already stamp
# on every real wake (delivered OR hold-deferred; see their own wake_clock_set
# call sites) via wake_debounced's DEBOUNCE_SECS window. Reusing it here means
# a real outcome/message wake, at ANY point, pushes the next stall check out
# by a full STALL_WAKE_SECS with no extra bookkeeping — exactly the "timer
# reset by any real wake" the issue's constraints ask for. A stall wake that
# itself gets delivered also stamps the clock (same call site, below), which
# is what keeps this to "at most one stall wake per interval" rather than
# firing again on every subsequent tick until something else resets it.
stall_wake_pass() {
    [ "$STALL_WAKE_SECS" -gt 0 ] || return 0
    # Operator park switch (issue #366): a marker file, not just
    # STALL_WAKE_SECS=0, so a deliberately idled swarm can go quiet without
    # losing the configured interval.
    [ -e "$SWARM_PARKED_FILE" ] && return 0

    local now last_wake quiet_secs
    now=$(date +%s)
    last_wake="$(wake_clock_get)"
    # wake_clock_get fails open to 0 ("no wake ever") — on a freshly started
    # watcher that reads as quiet since the Unix epoch, which would fire on
    # the very first tick regardless of STALL_WAKE_SECS. Anchor "never" to
    # this watcher's own start time instead (see WATCHER_STARTED_AT_EPOCH's
    # header comment).
    [ "$last_wake" -gt 0 ] || last_wake="$WATCHER_STARTED_AT_EPOCH"
    quiet_secs=$((now - last_wake))
    [ "$quiet_secs" -ge "$STALL_WAKE_SECS" ] || return 0

    log_event stall.check "quiet_secs=$quiet_secs threshold=${STALL_WAKE_SECS}s"

    # issue #430: unconditional inbox write before any debounce/hold check —
    # see on_outcome's identical step for the full rationale.
    if [ "$DRY_RUN" = "1" ]; then
        echo "[$(date +%T)] [DRY] would write coord-inbox entry: trigger=stall quiet_secs=$quiet_secs"
    else
        if coord_inbox_write stall "$STALL_WAKE_PROMPT"; then
            log_event coord.inbox.write "trigger=stall quiet_secs=$quiet_secs"
        else
            echo "[$(date +%T)] WARN: failed to write coord-inbox entry for stall wake" >&2
        fi
    fi

    # issue #456 — hold, don't drop; see on_outcome's identical branch. Note
    # this does NOT call wake_clock_set: a debounce skip must leave the clock
    # exactly where the wake it's coalescing behind left it, or a run of
    # skips would keep pushing the window forward and the debounce would
    # never actually clear (same reasoning as on_outcome's own debounce
    # branch, which returns before its wake_clock_set call too).
    #
    # issue #765: split mode starts a work run instead. Stamp the clock here
    # too so a run that could not start (lock held) does not make the next
    # stall check write a second stall note straight away.
    if coord_split_active; then
        coord_split_tick stall
        wake_clock_set "$now"
        return 0
    fi
    if wake_debounced; then
        echo "[$(date +%T)] stall: within debounce window (${DEBOUNCE_SECS}s), holding doorbell for retry"
        log_event coord.wake.defer "reason=debounce window=${DEBOUNCE_SECS}s trigger=stall"
        coord_wake_hold_mark_pending debounce
        return
    fi

    echo "[$(date +%T)] stall: quiet for ${quiet_secs}s (>= ${STALL_WAKE_SECS}s) — waking coordinator..."

    # issue #430/#459: same doorbell hold gate as on_outcome/on_message — see
    # coord_wake_hold_reason's header for the reason vocabulary. This is what
    # makes a stall wake safe against a present operator or an unsubmitted
    # composer draft (issue #366 Part B, already shipped as #431/#440/#460)
    # without this function needing to know anything about either.
    local hold_reason
    hold_reason="$(coord_wake_hold_reason)"
    if [ -n "$hold_reason" ]; then
        echo "[$(date +%T)] coordinator not free to take a doorbell ($hold_reason) — deferring, will retry"
        log_event coord.wake.defer "reason=$hold_reason trigger=stall"
        coord_wake_hold_mark_pending "$hold_reason"
    else
        maybe_auto_compact wake

        echo "[$(date +%T)] waking coordinator (stall)..."
        local nudge
        nudge="$(coord_inbox_nudge_text)"
        coord_batch_note_ring
        log_event coord.wake "trigger=stall quiet_secs=$quiet_secs"

        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would: cd $PROJECT_DIR && NON_INTERACTIVE=1 $LLM_START \"$nudge\""
        else
            # Same flock'd single injection site every other wake path uses
            # — see on_outcome's identical call site for the full rationale.
            local wake_rc=0
            ( flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 9 && cd "$PROJECT_DIR" && NON_INTERACTIVE=1 "$LLM_START" "$nudge" ) 9>"$COORD_WAKE_LOCK" || wake_rc=$?
            if [ "$wake_rc" = "3" ]; then
                # issue #422 — see on_outcome's identical branch.
                echo "[$(date +%T)] coordinator composer holds an unsubmitted draft — deferring wake, will retry"
                log_event coord.wake.deferred "reason=composer_dirty trigger=stall"
                coord_wake_set_pending "$nudge"
            elif [ "$wake_rc" != "0" ]; then
                echo "[$(date +%T)] WARN: coordinator wake exited non-zero (continuing watch)"
                log_event coord.wake.error "trigger=stall rc=$wake_rc"
                coord_batch_unnote_ring
            else
                coord_wake_clear_pending
                coord_wake_hold_clear_pending
            fi
        fi
    fi
    [ "${hold_reason:-}" = "batch_window" ] || wake_clock_set "$now"
    # No ONCE=1 exit branch here, unlike on_outcome/on_message: this function
    # runs inside run_stall_wake_loop's OWN backgrounded process (`&`), so an
    # `exit` here would only kill that background timer — not the watcher —
    # while still logging a misleading "whole daemon exited" event. ONCE=1's
    # smoke-test semantics belong to the foreground dispatch loop that owns
    # process lifetime; every other background-loop pass (auto_compact_poll_
    # pass, coord_wake_retry_pass, coord_wake_hold_retry_pass, pr_poll_pass)
    # follows the same rule and has no ONCE handling either.
}

# ── Night-queue wakes: dispatch pause lifted / idle capacity ────────────────
#
# Both write one coord-inbox note and ring through coord_ring_doorbell, so
# the waiter / human / busy / debounce gates apply exactly as for every
# other wake. Ticked from run_capacity_wake_loop (own process: a doorbell
# can block on llm-start.sh, same reasoning as run_stall_wake_loop). See
# WATCH_DISPATCH_PAUSE_WAKE / WATCH_IDLE_CAPACITY_WAKE_SECS in the header.

# coord_ring_doorbell <trigger> [extra k=v for coord.wake]
#
# The gate-and-deliver half of stall_wake_pass, for a note already written
# with coord_inbox_write: debounce → hold gate → llm-start.sh under
# COORD_WAKE_LOCK. A held doorbell is marked pending for
# coord_wake_hold_retry_pass, same as every other path.
coord_ring_doorbell() {
    local trigger="$1" extra="${2:-}" now ring_failed=0
    now=$(date +%s)
    # issue #765: split mode starts a work run for the note just written.
    if coord_split_active; then
        coord_split_tick "$trigger"
        return 0
    fi
    if wake_debounced; then
        log_event coord.wake.defer "reason=debounce window=${DEBOUNCE_SECS}s trigger=$trigger"
        coord_wake_hold_mark_pending debounce
        return 0
    fi
    local hold_reason
    hold_reason="$(coord_wake_hold_reason)"
    if [ -n "$hold_reason" ]; then
        log_event coord.wake.defer "reason=$hold_reason trigger=$trigger"
        coord_wake_hold_mark_pending "$hold_reason"
    else
        maybe_auto_compact wake
        local nudge
        nudge="$(coord_inbox_nudge_text)"
        coord_batch_note_ring
        log_event coord.wake "trigger=$trigger${extra:+ $extra}"
        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would: cd $PROJECT_DIR && NON_INTERACTIVE=1 $LLM_START \"$nudge\""
        else
            local wake_rc=0
            ( flock -w "$COORD_WAKE_LOCK_TIMEOUT_SECS" 9 && cd "$PROJECT_DIR" && NON_INTERACTIVE=1 "$LLM_START" "$nudge" ) 9>"$COORD_WAKE_LOCK" || wake_rc=$?
            if [ "$wake_rc" = "3" ]; then
                log_event coord.wake.deferred "reason=composer_dirty trigger=$trigger"
                coord_wake_set_pending "$nudge"
            elif [ "$wake_rc" != "0" ]; then
                log_event coord.wake.error "trigger=$trigger rc=$wake_rc"
                ring_failed=1
                coord_batch_unnote_ring
            else
                coord_wake_clear_pending
                coord_wake_hold_clear_pending
            fi
        fi
    fi
    [ "${hold_reason:-}" = "batch_window" ] || wake_clock_set "$now"
    # issue #739: nonzero only when the wake itself failed (lock timeout or llm-start error); a hold,
    # debounce or composer-dirty deferral is already re-marked pending and returns 0.
    [ "$ring_failed" = "0" ]
}

# ── issue #765: COORD_MODE=split — the watcher starts short work runs ───────
#
# coord_split_active: true when this watcher starts work runs instead of
# typing a doorbell into the coordinator pane.
coord_split_active() { [ "$(coord_mode "$PROJECT_DIR")" = "split" ]; }

# coord_split_last_start: epoch of the last work-run start (minus one second,
# stamped by coord-work-run.sh), 0 when none. Plays the role the last ring
# plays for the waiter: the batch window counts from it, and only inbox items
# newer than it are "not yet announced".
coord_split_last_start() {
    local v=0
    read -r v _ 2>/dev/null < "$COORD_WORK_RUN_DIR/last-start" || v=0
    [[ "$v" =~ ^[0-9]+$ ]] || v=0
    printf '%s\n' "$v"
}

# coord_split_scan <last-start>: coord_inbox_scan against the last work-run
# start. Uses the sub-second mark when it agrees with last-start (its second is
# last-start + 1 or + 2); otherwise the integer, as a hand-seeded or stale
# last-start (tests, older runs) has no trustworthy mark. Issue #774: with the
# integer alone, the item that triggered a run (same second as the start,
# stamped start-1) looked unannounced again and skipped the back-off.
coord_split_scan() {
    local last="$1" mark="$COORD_WORK_RUN_DIR/last-start.mark" ms=""
    ms="$(stat -c %Y "$mark" 2>/dev/null)" || ms=""
    if [[ "$ms" =~ ^[0-9]+$ ]] && [ "$((ms - last))" -ge 1 ] && [ "$((ms - last))" -le 2 ]; then
        coord_inbox_scan "$COORD_INBOX_DIR" "$last" 1 "$mark"
    else
        coord_inbox_scan "$COORD_INBOX_DIR" "$last" 1
    fi
}

# coord_split_run_busy: true while some process holds the single-flight run
# lock. A probe only; coord-work-run.sh makes the real decision, so a race
# here costs one wrapper start that exits 75.
coord_split_run_busy() {
    # A run this process just started may not hold the lock yet.
    if [ -n "$COORD_SPLIT_RUN_PID" ] && kill -0 "$COORD_SPLIT_RUN_PID" 2>/dev/null; then
        return 0
    fi
    [ -e "$COORD_WORK_RUN_LOCK" ] || return 1
    ! ( flock -n 8 ) 8>"$COORD_WORK_RUN_LOCK" 2>/dev/null
}

# coord_split_gate_cmd <subcommand>: run cminder-wake-gate.sh with the watcher's
# paths. Prints its stdout; its exit status is the script's.
coord_split_gate_cmd() {
    EVENTS_LOG="$EVENTS_LOG" COORD_INBOX_DIR="$COORD_INBOX_DIR" "$CMINDER_WAKE_GATE_SCRIPT" "$1" --project "$PROJECT_DIR" 2>/dev/null
}

# coord_split_gate (issue #1112): corpusminder's wake gate for a split-mode work
# run that is due. Returns 0 to start the run, 1 to hold off. Off (the default,
# CMINDER_WAKE_GATE unset or 0) or any script failure returns 0: the gate only
# ever fails open. Sets SPLIT_GATE_BRIEF to the WAKE brief (maybe empty).
#   - wait   an item has no decision yet: no run now; the periodic tick re-checks
#            and the gate rings anyway once CMINDER_WAKE_GATE_TIMEOUT_SECS passes.
#   - record every item was decided RECORD / ASK_OPERATOR: log it (gate_skip),
#            mark the items done and stamp last-start so the same items are not
#            "new" on the next tick. They stay in the inbox for the next run.
#   - ring   start the run; "ring" logs the decision (or the fallback reason) and
#            remembers the items, which coord-work-run.sh commits once the run is ok.
# Called under the launch lock, so the last-start stamp cannot race a launch.
coord_split_gate() {
    SPLIT_GATE_BRIEF=""
    if [ "${CMINDER_WAKE_GATE:-0}" != "1" ] || [ ! -x "$CMINDER_WAKE_GATE_SCRIPT" ]; then
        return 0
    fi
    local v
    v="$(coord_split_gate_cmd check)" || v=ring
    case "$v" in
        wait) return 1 ;;
        record)
            if coord_split_gate_cmd skip >/dev/null; then
                mkdir -p "$COORD_WORK_RUN_DIR" 2>/dev/null || true
                printf '%s\n' "$(( $(date +%s) - 1 ))" > "$COORD_WORK_RUN_DIR/last-start"
                : > "$COORD_WORK_RUN_DIR/last-start.mark"
                return 1
            fi
            # Verdict changed since check (new item or decision): run as usual.
            ;;
    esac
    # A dry run must not log a decision or remember items it never ran for.
    [ "$DRY_RUN" = "1" ] || SPLIT_GATE_BRIEF="$(coord_split_gate_cmd ring)" || SPLIT_GATE_BRIEF=""
    return 0
}

# coord_split_tick <trigger>
#
# Decides whether a work run is due and starts one. Due = the shared batching
# rules (_coord-inbox-batch.sh): any urgent item newer than the last run
# start, or batched items once COORD_INBOX_BATCH_SECS has passed since it.
# Called after every event that writes an inbox item, by the periodic split
# loop, and when a run exits (the recheck that keeps an item arriving
# mid-run from being dropped).
coord_split_tick() {
    local trigger="${1:-tick}" rc=0
    coord_split_active || return 0
    # issue #457: a pause withholds the work run too. run_split_loop rechecks
    # the inbox every tick, so the run starts after the pause ends.
    watch_pause_active "$PROJECT_DIR/.swarm" && return 0
    [ -d "$COORD_INBOX_DIR" ] || return 0
    # Unlocked, read-only pre-check: an idle tick takes no lock and writes nothing.
    coord_split_decide "$trigger" || return 0
    mkdir -p "$COORD_WORK_RUN_DIR" 2>/dev/null || true
    # Issue #878: the periodic tick, inbox_drop and the exit recheck run in
    # different processes. Without this lock two of them read the same
    # last-start, both decide a run is due, and both launch a wrapper before
    # either has stamped it. Decide again and launch under one flock. The launch
    # then stays "in flight" (launch-inflight marker, cleared by the launch's own
    # subshell once its wrapper has exited and any failure back-off is
    # recorded), so a path that gets the lock next backs off.
    # The group keeps 2>/dev/null on the open alone: a bare `exec ... 2>/dev/null`
    # would redirect this process's stderr for good and swallow every later ERROR:.
    if ! { exec {COORD_SPLIT_LOCK_FD}>"$COORD_WORK_RUN_DIR/launch.lock"; } 2>/dev/null; then
        COORD_SPLIT_LOCK_FD=""
        coord_split_gate || return 0
        coord_split_start_run "$SPLIT_TRIGGER" "$SPLIT_SINCE"
        return $?
    fi
    if flock -w "${COORD_SPLIT_LAUNCH_LOCK_SECS:-30}" "$COORD_SPLIT_LOCK_FD" 2>/dev/null; then
        if coord_split_decide "$trigger"; then
            if coord_split_gate; then
                coord_split_start_run "$SPLIT_TRIGGER" "$SPLIT_SINCE" || rc=$?
            fi
        fi
    else
        log_event coord.workrun.busy "trigger=$trigger reason=launch_lock_timeout"
    fi
    exec {COORD_SPLIT_LOCK_FD}>&-
    COORD_SPLIT_LOCK_FD=""
    return $rc
}

# coord_split_launch_inflight: true while a launch this or another watcher
# process made is still going: the marker lasts until the launch subshell has
# seen its wrapper exit and recorded any failure back-off. The marker holds
# "<subshell pid> <epoch>"; a dead pid or one older than the run timeout plus
# slack (pid reuse after a crash) does not count.
coord_split_launch_inflight() {
    local pid="" at="" f="$COORD_WORK_RUN_DIR/launch-inflight" lim
    read -r pid at _ 2>/dev/null < "$f" || return 1
    [[ "$pid" =~ ^[0-9]+$ ]] && [[ "$at" =~ ^[0-9]+$ ]] || return 1
    lim=$(( ${COORD_WORK_RUN_TIMEOUT_SECS:-1800} + 300 ))
    [ $(( $(date +%s) - at )) -le "$lim" ] || return 1
    kill -0 "$pid" 2>/dev/null
}

# coord_split_clear_inflight <pid>: drop the in-flight marker, but only if it is
# still this launch's. Another launch may own it by now (a later run's marker
# must survive an older run finishing). Takes the launch lock first so the
# launcher's own marker write, made under that lock after the spawn, has landed.
coord_split_clear_inflight() {
    local me="$1" f="$COORD_WORK_RUN_DIR/launch-inflight" pid="" fd
    if { exec {fd}>"$COORD_WORK_RUN_DIR/launch.lock"; } 2>/dev/null; then
        flock -w "${COORD_SPLIT_LAUNCH_LOCK_SECS:-30}" "$fd" 2>/dev/null || true
        read -r pid _ 2>/dev/null < "$f" || pid=""
        [ "$pid" = "$me" ] && rm -f "$f" 2>/dev/null
        exec {fd}>&-
    fi
    return 0
}

# coord_split_decide <trigger>: read-only. Returns 0 and sets SPLIT_TRIGGER /
# SPLIT_SINCE when a run is due and none is running or being launched; returns
# 1 otherwise. Idle ticks therefore write nothing under work-run/.
coord_split_decide() {
    local trigger="${1:-tick}" last now from="" fails=0 since
    last="$(coord_split_last_start)"
    now=$(date +%s)
    coord_split_scan "$last"
    since="$last"
    if ! coord_should_ring "$last" "$now"; then
        # Retry of a run that did not finish cleanly: coord-work-run.sh left
        # retry-from (where the unfinished window starts, and how many runs in
        # a row failed) because its last-start already counts the items it
        # never handled as announced. Back off COORD_WORK_RUN_RETRY_SECS from
        # the failed start and give up after COORD_WORK_RUN_MAX_RETRIES, so a
        # run that always dies (budget, timeout, crash) cannot loop on spend.
        read -r from fails _ 2>/dev/null < "$COORD_WORK_RUN_DIR/retry-from" || return 1
        [[ "$from" =~ ^[0-9]+$ ]] && [[ "$fails" =~ ^[0-9]+$ ]] || return 1
        [ "$fails" -le "$COORD_WORK_RUN_MAX_RETRIES" ] || return 1
        [ $((now - last)) -ge "$COORD_WORK_RUN_RETRY_SECS" ] || return 1
        coord_inbox_scan "$COORD_INBOX_DIR" "$from" 1
        [ $((CIB_URGENT + CIB_BATCHED)) -gt 0 ] || return 1
        trigger="retry"
        since="$from"
    fi
    if coord_split_launch_inflight || coord_split_run_busy; then
        # The exit recheck of the running run picks these items up. The
        # periodic tick stays quiet so a long run does not fill events.log.
        [ "$trigger" = "tick" ] || log_event coord.workrun.busy "trigger=$trigger urgent=$CIB_URGENT batched=$CIB_BATCHED"
        return 1
    fi
    SPLIT_TRIGGER="$trigger" SPLIT_SINCE="$since"
    return 0
}

# coord_split_start_run <trigger> <last-start>: backgrounds coord-work-run.sh
# plus the recheck that follows it. Counts as a wake for the debounce / stall
# clock. Never types anything.
coord_split_start_run() {
    local trigger="$1" last="$2" n woke prompt
    n="$(coord_inbox_count)"
    woke="$(coord_woke_for "$COORD_INBOX_DIR" "$last")"
    prompt="${COORD_INBOX_NUDGE_TEMPLATE//%N/$n}${woke:+ Woke for: $woke.}"
    [ -z "${SPLIT_GATE_BRIEF:-}" ] || prompt="$prompt"$'\n'"$SPLIT_GATE_BRIEF"
    log_event coord.workrun.start "trigger=$trigger urgent=$CIB_URGENT batched=$CIB_BATCHED items=$n"
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would: $COORD_WORK_RUN $PROJECT_DIR \"$prompt\""
        return 0
    fi
    mkdir -p "$COORD_WORK_RUN_DIR" 2>/dev/null || true
    wake_clock_set "$(date +%s)"
    (
        rc=0; sig_before=""; sig_after=""; from=0; n=0; now2=0
        # Do not carry the launch lock into the run (it would stay held for the
        # whole run): the in-flight marker, not the fd, covers the launch.
        [ -n "$COORD_SPLIT_LOCK_FD" ] && eval "exec $COORD_SPLIT_LOCK_FD>&-"
        sig_before="$(stat -c %y "$COORD_WORK_RUN_DIR/last-start" 2>/dev/null || true)"
        # setsid: the run gets its own session and process group, so a watcher
        # restart (watcher_check_staleness kills this group) or a stop does not
        # kill the wrapper and leave the command running without the lock held.
        # -w keeps the wrapper's exit status.
        setsid -w "$COORD_WORK_RUN" "$PROJECT_DIR" "$prompt" >/dev/null 2>>"$COORD_WORK_RUN_DIR/wrapper.err" || rc=$?
        if [ "$rc" = "75" ]; then
            log_event coord.workrun.busy "trigger=$trigger reason=lock_held_at_start"
        else
            log_event coord.workrun.exit "trigger=$trigger rc=$rc"
            sig_after="$(stat -c %y "$COORD_WORK_RUN_DIR/last-start" 2>/dev/null || true)"
            if [ "$sig_after" = "$sig_before" ]; then
                # The wrapper died before it stamped a run (not executable, env
                # load or lock open failed): nothing moved the "announced"
                # mark, so the same items would be due again at once, forever.
                # Do the wrapper's failure bookkeeping here so the usual
                # back-off and retry cap apply.
                now2=$(date +%s)
                from="$(coord_split_last_start)"
                read -r from n _ 2>/dev/null < "$COORD_WORK_RUN_DIR/retry-from" || { from="$(coord_split_last_start)"; n=0; }
                [[ "$from" =~ ^[0-9]+$ ]] || from=0
                [[ "$n" =~ ^[0-9]+$ ]] || n=0
                printf '%s\n' "$((now2 - 1))" > "$COORD_WORK_RUN_DIR/last-start"
                : > "$COORD_WORK_RUN_DIR/last-start.mark"
                printf '%s %s\n' "$from" "$((n + 1))" > "$COORD_WORK_RUN_DIR/retry-from"
                log_event coord.workrun.error "trigger=$trigger rc=$rc reason=wrapper_did_not_start see=$COORD_WORK_RUN_DIR/wrapper.err"
            fi
            if read -r _ n _ 2>/dev/null < "$COORD_WORK_RUN_DIR/retry-from" \
                && [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt "$COORD_WORK_RUN_MAX_RETRIES" ]; then
                log_event coord.workrun.gave_up "failures=$n max_retries=$COORD_WORK_RUN_MAX_RETRIES"
            fi
        fi
        # The watcher was stopped while this run went: do not start another
        # paid run on its behalf ($$ is the watcher's pid, also in a subshell).
        kill -0 $$ 2>/dev/null || exit 0
        # Launch bookkeeping is done: last-start is stamped (or the failure
        # recorded), so other paths may decide from it again.
        coord_split_clear_inflight "$BASHPID"
        coord_split_tick exit_recheck
    ) &
    COORD_SPLIT_RUN_PID=$!
    # Grouped so the failed open is catchable without touching fd 2. Without the
    # marker a second path could start a run alongside this one: say so.
    { printf '%s %s\n' "$COORD_SPLIT_RUN_PID" "$(date +%s)" > "$COORD_WORK_RUN_DIR/launch-inflight"; } 2>/dev/null ||
        log_event coord.workrun.warn "reason=inflight_marker_write_failed dir=$COORD_WORK_RUN_DIR"
}

# coord_split_wake <trigger> [once]
#
# The split-mode replacement for a wake site's gate-and-type block. With
# "once", an ONCE=1 watcher waits for the run it started (if any) and exits,
# like the resident wake paths do.
coord_split_wake() {
    local trigger="$1" mode="${2:-}"
    coord_split_tick "$trigger"
    if [ "$mode" = "once" ] && [ "$ONCE" = "1" ]; then
        [ -n "$COORD_SPLIT_RUN_PID" ] && wait "$COORD_SPLIT_RUN_PID" 2>/dev/null
        echo "[$(date +%T)] ONCE=1 — exiting after first wake."
        log_event watch.exit "reason=once"
        [ "$WATCHER_QUIET" = "1" ] || sleep 1.5
        exit 0
    fi
    return 0
}

# run_split_loop: the batch window and any item the event paths did not start
# a run for (an operator note dropped while the lock was held) are rechecked
# here every COORD_SPLIT_TICK_SECS. coord_split_tick returns first thing when the
# mode is not split, so a resident watcher's loop does nothing.
run_split_loop() {
    while true; do
        sleep "$COORD_SPLIT_TICK_SECS"
        coord_split_tick tick || true
    done
}

# dispatch_pause_active: true while nightly-full-tests.sh's host-wide
# dispatch-paused marker exists and hasn't expired (provision-worker.sh's
# own reading: an expired or malformed marker no longer blocks).
dispatch_pause_active() {
    local until_epoch=""
    [ -f "$DISPATCH_PAUSE_FILE" ] || return 1
    read -r until_epoch _ < "$DISPATCH_PAUSE_FILE" 2>/dev/null || true
    [[ "$until_epoch" =~ ^[0-9]+$ ]] && [ "$until_epoch" -gt "$(date +%s)" ]
}

# capacity_free_slots: echoes min(MAX_WORKERS - alive iss-* windows,
# MAX_TMUX_WINDOWS - all windows) for this session; returns 1 when the
# session isn't there to count.
capacity_free_slots() {
    local names alive total a b
    names="$(tmux list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null)" || return 1
    [ -n "$names" ] || return 1
    total=$(printf '%s\n' "$names" | wc -l)
    alive=$(printf '%s\n' "$names" | grep -c '^iss-' || true)
    a=$(( ${MAX_WORKERS:-5} - alive ))
    b=$(( ${MAX_TMUX_WINDOWS:-10} - total ))
    printf '%s\n' $(( a < b ? a : b ))
}

# dispatchable_issue_counts: echoes "<ready> <night_ok> <set_hash> <nums>" — the mechanical
# AVAILABLE set (available-issues.sh, the same script the startup checklist
# runs) minus issues that already have an own worktree here (in progress,
# including sidelined), and how many of those carry night-ok. night-ok issues
# are already inside AVAILABLE (available-issues.sh only drops blocked,
# deferred, awaiting-review, demo, other-owner and other-assignee issues, none
# of which the swarm may take), so no separate night-ok query is made (#688).
# Titles starting epic/tracking/tracker/fyi are dropped (never dispatchable,
# #718); the rest of the coordinator's judgment filters (open PRs, pending
# proposals) are not applied, so this can still overcount. set_hash is a
# checksum of the remaining issue numbers plus which of them are night-ok:
# idle_capacity_wake_pass uses it to stay quiet while the same set sits there
# undispatchable (#718). The night-ok numbers are in it so labelling an
# already-listed issue night-ok changes the hash and notes again (#728).
dispatchable_issue_counts() {
    local json busy="" wt n out nums ready night_ok
    json="$(cd "$PROJECT_DIR" && "$AVAILABLE_ISSUES" 2>/dev/null)" || return 1
    while IFS= read -r wt; do
        n="$(basename "$wt" | sed -nE 's/^wt-issue-([0-9]+)$/\1/p')"
        [ -n "$n" ] && busy="$busy,$n"
    done < <(own_worktree_dirs_for_scan "$PROJECT_DIR" 2>/dev/null || true)
    out="$(printf '%s' "$json" | jq -r --arg busy "${busy#,}" '
        ($busy | split(",") | map(select(. != "") | tonumber)) as $b
        | [.[] | select(.number as $n | $b | index($n) | not)
               | select((.title // "") | test("^[\\[( ]*(epic\\b|(tracking|tracker|fyi)[\\])]*\\s*([:–—-]|$))"; "i") | not)] as $r
        | "\($r | length) \([$r[] | select(any(.labels[]?; .name == "night-ok"))] | length) \([$r[].number] | sort | join(","))|\([$r[] | select(any(.labels[]?; .name == "night-ok")) | .number] | sort | join(","))"' 2>/dev/null)" || return 1
    read -r ready night_ok nums <<< "$out"
    printf '%s %s %s %s\n' "$ready" "$night_ok" "$(printf '%s' "$nums" | cksum | cut -d' ' -f1)" "$nums"
}

# idle_set_has_new <current_nums> <saved_nums> (issue #1046 A)
#
# Both args are dispatchable_issue_counts' "<all numbers>|<night-ok numbers>"
# string. Returns 0 when the current set holds an issue number the saved set
# did not, or an issue now labelled night-ok that was not before (#728). A
# SHRUNK set (issues closed or picked up elsewhere) is not a change: nothing
# new is there for the coordinator to dispatch. Empty saved_nums (a state file
# written before #1046) returns 0 so the caller falls back to the hash compare.
idle_set_has_new() {
    local cur_all="${1%%|*}" cur_nok="${1#*|}" old_all old_nok n
    [ -n "${2:-}" ] || return 0
    old_all=",${2%%|*},"; old_nok=",${2#*|},"
    for n in ${cur_all//,/ }; do
        case "$old_all" in *",$n,"*) ;; *) return 0 ;; esac
    done
    for n in ${cur_nok//,/ }; do
        case "$old_nok" in *",$n,"*) ;; *) return 0 ;; esac
    done
    return 1
}

# dispatch_pause_wake_pass
#
# Remembers (in $DISPATCH_PAUSE_SEEN_FILE, so a respawned watcher keeps it)
# seeing an active dispatch pause; on the first tick after it is
# gone (removed by nightly-full-tests.sh's trap, or expired) writes one
# dispatch_pause_lifted note and rings. Dispatches refused with
# cap.refused reason=dispatch_paused otherwise waited for the next human
# turn — overnight, until morning.
dispatch_pause_wake_pass() {
    [ "$WATCH_DISPATCH_PAUSE_WAKE" = "1" ] || return 0
    if dispatch_pause_active; then
        # On disk, not in a shell variable: a watcher respawned mid-pause
        # (02:05 to ~03:40) must still see the lift (#688).
        [ -e "$DISPATCH_PAUSE_SEEN_FILE" ] || : > "$DISPATCH_PAUSE_SEEN_FILE" 2>/dev/null || true
        return 0
    fi
    [ -e "$DISPATCH_PAUSE_SEEN_FILE" ] || return 0
    rm -f "$DISPATCH_PAUSE_SEEN_FILE" 2>/dev/null || true

    local slots
    slots="$(capacity_free_slots)" || slots="?"
    if [ "$slots" != "?" ] && [ "$slots" -le 0 ]; then
        log_event capacity.pause_lifted "slots=$slots reason=no_free_slots"
        return 0
    fi
    log_event capacity.pause_lifted "slots=$slots"
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would write coord-inbox entry: trigger=dispatch_pause_lifted slots=$slots"
    elif coord_inbox_write dispatch_pause_lifted "Nightly dispatch pause lifted; $slots worker slot(s) free. Dispatch ready AVAILABLE / night-ok issues now (act, then report) — including any provision-worker.sh call refused earlier with dispatch_paused."; then
        log_event coord.inbox.write "trigger=dispatch_pause_lifted slots=$slots"
        # This note already says "dispatch now"; don't stack an idle_capacity
        # note on it in the same tick.
        printf '%s\n' "$(date +%s)" > "$IDLE_CAPACITY_WAKE_FILE" 2>/dev/null || true
    else
        echo "[$(date +%T)] WARN: failed to write coord-inbox dispatch_pause_lifted entry" >&2
        return 0
    fi
    coord_ring_doorbell dispatch_pause_lifted "slots=$slots"
}

# host_load_wake_pass (issue #803)
#
# A dispatch refused for host load (provision-worker.sh exit 3, cap.refused
# reason=host_load) used to be retried by nobody: idle_capacity_wake_pass
# stays quiet while the ready set is unchanged, so a swarm sat at 0 workers
# for ~1h45m after a load spike had already passed. provision-worker.sh now
# leaves $HOST_LOAD_REFUSED_FILE ("<epoch> <max_load> <issue>"); this pass
# (cheap: reads loadavg, no gh) clears it and writes one host_load_cleared
# note once BOTH load1 and load5 are at or under the ceiling the refusal
# used — load5 so a 45<->80 load1 swing doesn't fire a wake the next
# dispatch would bounce off. Silent while the marker is absent, the swarm is
# parked or paused, or nothing is free; those cases drop the marker.
host_load_wake_pass() {
    [ -e "$HOST_LOAD_REFUSED_FILE" ] || return 0
    local _ts max_load issue l1 l5 slots
    read -r _ts max_load issue < "$HOST_LOAD_REFUSED_FILE" 2>/dev/null || return 0
    [ -n "$max_load" ] || return 0   # empty read: leave the marker for the next tick
    [[ "$max_load" =~ ^[0-9]+([.][0-9]+)?$ ]] || { rm -f "$HOST_LOAD_REFUSED_FILE" 2>/dev/null; return 0; }
    read -r l1 l5 _ < "${HOST_LOADAVG_FILE:-/proc/loadavg}" 2>/dev/null || return 0
    awk -v a="${l1:-0}" -v b="${l5:-0}" -v m="$max_load" 'BEGIN{exit !(a+0 <= m+0 && b+0 <= m+0)}' || return 0
    [ "$DRY_RUN" = "1" ] || rm -f "$HOST_LOAD_REFUSED_FILE" 2>/dev/null || true
    if [ -e "$SWARM_PARKED_FILE" ] || dispatch_pause_active; then
        log_event capacity.load_cleared "load1=$l1 load5=$l5 max=$max_load reason=parked_or_paused"
        return 0
    fi
    slots="$(capacity_free_slots)" || slots="?"
    if [ "$slots" != "?" ] && [ "$slots" -le 0 ]; then
        log_event capacity.load_cleared "load1=$l1 load5=$l5 max=$max_load slots=$slots reason=no_free_slots"
        return 0
    fi
    log_event capacity.load_cleared "load1=$l1 load5=$l5 max=$max_load slots=$slots"
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would write coord-inbox entry: trigger=host_load_cleared slots=$slots"
    elif coord_inbox_write host_load_cleared "Host load is back under the dispatch ceiling (load1=$l1, load5=$l5, max=$max_load); $slots worker slot(s) free. Dispatch ready AVAILABLE / night-ok issues now (act, then report) — including issue #${issue:-?}, whose provision-worker.sh call was refused with host_load."; then
        log_event coord.inbox.write "trigger=host_load_cleared slots=$slots"
        # Already says "dispatch now"; don't stack an idle_capacity note on it.
        printf '%s\n' "$(date +%s)" > "$IDLE_CAPACITY_WAKE_FILE" 2>/dev/null || true
    else
        echo "[$(date +%T)] WARN: failed to write coord-inbox host_load_cleared entry" >&2
        return 0
    fi
    coord_ring_doorbell host_load_cleared "slots=$slots"
}

# dispatch_retry_pass (issue #1156 D5)
#
# provision-worker.sh refuses a spawn for a short wait (cap.refused reason=
# spawn_stagger or host_load, exit 3) and leaves .swarm/dispatch-retry/<issue>
# ("<epoch> <reason> [<last attempt epoch>]"). Nothing used to retry those, so a
# direct dispatch that lost the stagger race (3 of 4 workers in the 2026-12-08
# fand-etl incident) waited for a human. This pass re-runs provision-worker.sh
# for each marker: exit 0/5/6 (started, already running, still starting) drops
# it; exit 3 for the same short wait keeps it; exit 2 with a gh.unavailable
# line (GitHub unreachable or API limit used up, #1323) keeps it, spaced like host_load; any other outcome drops it and is
# logged (the issue is visible to idle_capacity again, since a refusal discards
# its fresh worktree). Markers expire after WATCH_DISPATCH_RETRY_TTL_SECS (gh_unavailable
# ones after WATCH_DISPATCH_RETRY_GH_TTL_SECS, both counted from first queue), and
# host_load and gh_unavailable retries are spaced WATCH_DISPATCH_RETRY_LOAD_GAP_SECS apart.
# Marker: "<epoch> <reason> <last attempt> <original first-queued epoch>" (last two optional). When a retry moves a
# marker from gh_unavailable to spawn_stagger/host_load, the first field restarts at now (a fresh normal window); the
# fourth field keeps the original time and the marker is dropped GH TTL + TTL after it, so alternating can't live forever.
# Silent while parked or paused (markers kept for when that lifts).
dispatch_retry_pass() {
    [ -d "$DISPATCH_RETRY_DIR" ] || return 0
    [ "$WATCH_DISPATCH_RETRY_TTL_SECS" -gt 0 ] || return 0
    [ -e "$SWARM_PARKED_FILE" ] && return 0
    dispatch_pause_active && return 0
    local f issue ts reason last orig now out rc slots wins ttl prev_reason new_ts new_reason max_life
    now=$(date +%s)
    for f in "$DISPATCH_RETRY_DIR"/*; do
        [ -f "$f" ] || continue
        issue="$(basename "$f")"
        [[ "$issue" =~ ^[0-9]+$ ]] || continue
        read -r ts reason last orig < "$f" 2>/dev/null || continue
        [[ "$ts" =~ ^[0-9]+$ ]] || { rm -f "$f"; continue; }
        [[ "${last:-}" =~ ^[0-9]+$ ]] || last=0
        [[ "${orig:-}" =~ ^[0-9]+$ ]] || orig="$ts"
        prev_reason="$reason"
        max_life=$((WATCH_DISPATCH_RETRY_TTL_SECS + WATCH_DISPATCH_RETRY_TTL_SECS))
        if [ "${WATCH_DISPATCH_RETRY_GH_TTL_SECS:-0}" -gt "$WATCH_DISPATCH_RETRY_TTL_SECS" ]; then max_life=$((WATCH_DISPATCH_RETRY_GH_TTL_SECS + WATCH_DISPATCH_RETRY_TTL_SECS)); fi
        ttl="$WATCH_DISPATCH_RETRY_TTL_SECS"
        if [ "$reason" = gh_unavailable ] && [ "${WATCH_DISPATCH_RETRY_GH_TTL_SECS:-0}" -gt "$ttl" ]; then ttl="$WATCH_DISPATCH_RETRY_GH_TTL_SECS"; fi
        if [ $((now - ts)) -ge "$ttl" ] || [ $((now - orig)) -ge "$max_life" ]; then
            rm -f "$f"; log_event dispatch.retry_expired "issue=$issue reason=$reason"; continue
        fi
        wins="$(tmux list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null || true)"
        if grep -qx "iss-$issue" <<<"$wins"; then
            rm -f "$f"; log_event dispatch.retry_dropped "issue=$issue reason=window_alive"; continue
        fi
        if { [ "$reason" = host_load ] || [ "$reason" = gh_unavailable ]; } && [ $((now - last)) -lt "$WATCH_DISPATCH_RETRY_LOAD_GAP_SECS" ]; then continue; fi
        slots="$(capacity_free_slots)" || slots=0
        [ "$slots" -gt 0 ] || continue
        if [ "$DRY_RUN" = "1" ]; then echo "[DRY] would retry queued dispatch of issue #$issue ($reason)"; continue; fi
        printf '%s %s %s %s\n' "$ts" "$reason" "$now" "$orig" > "$f" 2>/dev/null || true
        rc=0
        out="$(timeout 300 "$PROVISION_WORKER" "$issue" "$PROJECT_DIR" 2>&1)" || rc=$?
        case "$rc" in
            0|5|6) rm -f "$f"; log_event dispatch.retry "issue=$issue reason=$reason result=rc$rc" ;;
            3)
                case "$out" in
                    # still waiting: the marker stays and its reason follows the latest refusal
                    # Leaving gh_unavailable (GitHub answered again) restarts the normal window at now; orig keeps the overall limit.
                    *"cap.refused reason=host_load"*|*"cap.refused reason=spawn_stagger"*)
                        new_reason=spawn_stagger; case "$out" in *"cap.refused reason=host_load"*) new_reason=host_load ;; esac
                        new_ts="$ts"; [ "$prev_reason" = gh_unavailable ] && new_ts="$now"
                        printf '%s %s %s %s\n' "$new_ts" "$new_reason" "$now" "$orig" > "$f" 2>/dev/null || true ;;
                    *) rm -f "$f"; log_event dispatch.retry_dropped "issue=$issue reason=cap_other" ;;
                esac ;;
            2)
                case "$out" in
                    # GitHub unreachable / API limit used up (#1323): keep the marker, spaced like host_load
                    *"gh.unavailable reason="*) printf '%s gh_unavailable %s %s\n' "$ts" "$now" "$orig" > "$f" 2>/dev/null || true
                        log_event dispatch.retry_deferred "issue=$issue reason=gh_unavailable" ;;
                    *) rm -f "$f"; log_event dispatch.retry_dropped "issue=$issue reason=exit_2" ;;
                esac ;;
            *) rm -f "$f"; log_event dispatch.retry_dropped "issue=$issue reason=exit_$rc" ;;
        esac
    done
}

# idle_capacity_outcome_pass (issue #901, ADR 0008 F4/D7)
#
# Measures what an idle_capacity wake achieved. The wake pass leaves a snapshot
# (wake time, slots/ready/night_ok, the iss-* windows open then) in
# IDLE_CAPACITY_OUTCOME_FILE. Once the coordinator has consumed the note and is
# idle again, a window not in the snapshot means a worker started (silent);
# none logs `dispatch.idle_none reason=<none_started|note_unprocessed>` so "36
# wakes, no work, cause not established" becomes a countable event. The reason
# states only what was observed; night_ok is logged as its own field. Count
# night_ok=0 events to estimate the Night-queue misread, but note that a wake with
# nothing dispatchable also lands there (cause not detected here).
idle_capacity_outcome_pass() {
    [ -s "$IDLE_CAPACITY_OUTCOME_FILE" ] || return 0
    local ts slots ready night_ok now names w before nl reason="" started=0
    read -r ts slots ready night_ok < "$IDLE_CAPACITY_OUTCOME_FILE"
    [[ "$ts" =~ ^[0-9]+$ ]] || { rm -f "$IDLE_CAPACITY_OUTCOME_FILE"; return 0; }
    now=$(date +%s)
    if compgen -G "$COORD_INBOX_DIR/*-idle_capacity-*.md" >/dev/null; then
        # Note still unread: only report once it has outlived a full wake interval.
        [ $((now - ts)) -ge "${WATCH_IDLE_CAPACITY_WAKE_SECS:-2700}" ] && reason=note_unprocessed
        [ -n "$reason" ] || return 0
    else
        coord_wake_pane_busy && return 0
        # Split mode: the pane is only a viewer; the headless work run is the turn.
        coord_split_active && coord_split_run_busy && return 0
        names="$(tmux list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null)" || return 0
        nl=$'\n'
        before="$(tail -n +2 "$IDLE_CAPACITY_OUTCOME_FILE")"
        while IFS= read -r w; do
            case "$w" in iss-*) case "$nl$before$nl" in *"$nl$w$nl"*) ;; *) started=1;; esac;; esac
        done <<< "$names"
        if [ "$started" = 1 ]; then rm -f "$IDLE_CAPACITY_OUTCOME_FILE"; return 0; fi
        reason=none_started
    fi
    log_event dispatch.idle_none "reason=$reason slots=${slots:-?} ready=${ready:-?} night_ok=${night_ok:-?} wake_age=$((now - ts))s"
    rm -f "$IDLE_CAPACITY_OUTCOME_FILE"
}

# idle_capacity_wake_pass
#
# At most one idle_capacity note per WATCH_IDLE_CAPACITY_WAKE_SECS (clock
# on disk, so restarts don't re-fire) when slots are free and dispatchable
# issues exist. Cheapest checks first; the gh query runs last and at most
# every WATCH_IDLE_CAPACITY_CHECK_SECS. Skipped (no note at all, not just
# a held doorbell) while: the swarm is parked, dispatch is paused, the
# coordinator is mid-turn, an earlier idle_capacity note is still
# unprocessed, or a "Pending your approval:" question has been open for
# less than the interval — an unanswered question past that age no longer
# holds the swarm idle.
LAST_IDLE_CAPACITY_CHECK=0

# idle_capacity_reset_signal <since-epoch> (issue #1306)
# True if events.log shows a worker start, a swarm merge or an out-of-band merge at/after
# <since>: work that can free held issues, so the zero-worker retest goes back to 1 h.
# Local file only, no gh call.
idle_capacity_reset_signal() {
    local since_iso
    [ -f "${EVENTS_LOG:-}" ] || return 1
    since_iso="$(date -u -d "@$1" +'%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)" || return 1
    awk -v since="$since_iso" '
        $1 >= since && ($2 == "worker.start" || $2 == "merge.done" || $2 == "oob_merge.detected") { found=1; exit }
        END { exit !found }
    ' "$EVENTS_LOG"
}

idle_capacity_wake_pass() {
    [ "$WATCH_IDLE_CAPACITY_WAKE_SECS" -gt 0 ] || return 0
    idle_capacity_outcome_pass || true
    [ -e "$SWARM_PARKED_FILE" ] && return 0
    dispatch_pause_active && return 0

    local now last slots age counts ready night_ok set_hash set_nums seen_hash seen_ts seen_nums retest step=0 eff_step interval unchanged=0
    now=$(date +%s)
    last="$(cat "$IDLE_CAPACITY_WAKE_FILE" 2>/dev/null)" || last=0
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    [ $((now - last)) -ge "$WATCH_IDLE_CAPACITY_WAKE_SECS" ] || return 0
    [ $((now - LAST_IDLE_CAPACITY_CHECK)) -ge "$WATCH_IDLE_CAPACITY_CHECK_SECS" ] || return 0

    slots="$(capacity_free_slots)" || return 0
    [ "$slots" -gt 0 ] || return 0
    coord_wake_pane_busy && return 0
    if age="$(coord_pending_approval_age)" && [ "$age" -lt "$WATCH_IDLE_CAPACITY_WAKE_SECS" ]; then
        return 0
    fi
    compgen -G "$COORD_INBOX_DIR/*-idle_capacity-*.md" >/dev/null && return 0

    LAST_IDLE_CAPACITY_CHECK=$now
    counts="$(dispatchable_issue_counts)" || { log_event capacity.idle_check "reason=available_issues_failed"; return 0; }
    read -r ready night_ok set_hash set_nums <<< "$counts"
    [[ "${ready:-}" =~ ^[0-9]+$ ]] || return 0
    [[ "${night_ok:-}" =~ ^[0-9]+$ ]] || night_ok=0
    if [ "$ready" -eq 0 ]; then
        log_event capacity.idle_check "slots=$slots ready=0 reason=nothing_dispatchable"
        return 0
    fi

    # Nothing NEW since the last note and still inside the repeat window: skip.
    # "New" = an issue number (or night-ok label) the last-noted set lacked; a
    # shrunk set is not a change (#1046 A). The baseline then shrinks with it,
    # so an issue that drops out and comes back counts as new. The state file
    # only records that a note was written, not that the coordinator found
    # nothing (#718, #728).
    seen_hash=""; seen_ts=0; seen_nums=""
    [ -r "$IDLE_CAPACITY_SET_FILE" ] && read -r seen_hash seen_ts seen_nums < "$IDLE_CAPACITY_SET_FILE"
    [[ "$seen_ts" =~ ^[0-9]+$ ]] || seen_ts=0
    # #1156: zero live workers for RETEST_SECS since the last note is not "unchanged,
    # nothing to do": a run that read a stale hold or found "0 dispatchable" must be
    # asked again, or the swarm stays silent until the next outside event (3.5 h).
    # #1306: while the set stays unchanged the retest backs off 1 h, 2 h, 4 h, then
    # REPEAT_SECS (step kept on disk so a restart keeps it). A worker start or a merge since
    # the last note (events.log, no gh call) drops back to step 0. A new issue resets it below.
    [ -r "$IDLE_CAPACITY_STEP_FILE" ] && read -r step < "$IDLE_CAPACITY_STEP_FILE"
    [[ "$step" =~ ^[0-9]+$ ]] && [ "$step" -le 16 ] || step=0
    retest=0
    if [ "$WATCH_IDLE_CAPACITY_RETEST_SECS" -gt 0 ] && [ $((now - seen_ts)) -ge "$WATCH_IDLE_CAPACITY_RETEST_SECS" ] \
        && [ "$(tmux list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null | grep -c '^iss-' || true)" -eq 0 ]; then
        eff_step=$step
        idle_capacity_reset_signal "$seen_ts" && { eff_step=0; unchanged=-1; }
        interval=$((WATCH_IDLE_CAPACITY_RETEST_SECS << eff_step))
        [ "$interval" -gt "$WATCH_IDLE_CAPACITY_REPEAT_SECS" ] && interval=$WATCH_IDLE_CAPACITY_REPEAT_SECS
        [ "$interval" -ge "$WATCH_IDLE_CAPACITY_RETEST_SECS" ] || interval=$WATCH_IDLE_CAPACITY_RETEST_SECS
        if [ $((now - seen_ts)) -ge "$interval" ]; then
            retest=1
            step=$eff_step
            log_event capacity.idle_check "slots=$slots ready=$ready reason=idle_retest step=$step"
        fi
    fi
    if [ "$retest" -eq 0 ] && [ -n "$set_hash" ] && [ $((now - seen_ts)) -lt "$WATCH_IDLE_CAPACITY_REPEAT_SECS" ] \
        && { [ "$set_hash" = "$seen_hash" ] || { [ -n "$seen_nums" ] && ! idle_set_has_new "$set_nums" "$seen_nums"; }; }; then
        [ "$set_hash" = "$seen_hash" ] || printf '%s %s %s\n' "$set_hash" "$seen_ts" "$set_nums" > "$IDLE_CAPACITY_SET_FILE" 2>/dev/null || true
        log_event capacity.idle_check "slots=$slots ready=$ready reason=unchanged_set"
        return 0
    fi
    # Back-off only counts repeats of an unchanged set; a new issue or night-ok label restarts at 0.
    if [ -n "$seen_hash" ] && { [ "$set_hash" = "$seen_hash" ] || { [ -n "$seen_nums" ] && ! idle_set_has_new "$set_nums" "$seen_nums"; }; }; then
        [ "$unchanged" -eq -1 ] || unchanged=1
    fi
    [ "$unchanged" -eq 1 ] || unchanged=0

    log_event capacity.idle_wake "slots=$slots ready=$ready night_ok=$night_ok"
    printf '%s\n' "$now" > "$IDLE_CAPACITY_WAKE_FILE" 2>/dev/null || true
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would write coord-inbox entry: trigger=idle_capacity slots=$slots ready=$ready"
    elif coord_inbox_write idle_capacity "Idle capacity: $slots worker slot(s) free and $ready open issue(s) pass available-issues.sh with no worktree here ($night_ok of them labelled night-ok). Dispatch AVAILABLE work without asking (\`night-ok\` first); \`night_ok=0\` is not \"nothing to do\". Act, then report; if none of it is really dispatchable (epics, open PRs), re-check any standing hold's condition and carve 1-3 issues from the standing priorities in operator-notes before saying so (one line)."; then
        log_event coord.inbox.write "trigger=idle_capacity slots=$slots ready=$ready"
        printf '%s %s %s\n' "$set_hash" "$now" "$set_nums" > "$IDLE_CAPACITY_SET_FILE" 2>/dev/null || true
        if [ "$unchanged" -eq 1 ]; then step=$((step < 16 ? step + 1 : 16)); else step=0; fi
        printf '%s\n' "$step" > "$IDLE_CAPACITY_STEP_FILE" 2>/dev/null || true
        { printf '%s %s %s %s\n' "$now" "$slots" "$ready" "$night_ok"; tmux list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null | grep '^iss-' || true; } > "$IDLE_CAPACITY_OUTCOME_FILE" 2>/dev/null || true
    else
        echo "[$(date +%T)] WARN: failed to write coord-inbox idle_capacity entry" >&2
        return 0
    fi
    coord_ring_doorbell idle_capacity "slots=$slots ready=$ready"
}

# approval_remind_due_secs <n> (issue #1046 B)
#
# Echoes the approval age at which reminder number n (0-based) is due:
# WATCH_IDLE_CAPACITY_WAKE_SECS doubling (45 min, 1.5 h, 3 h, 6 h at the
# default), then every 6 h more (12 h, 18 h...). Capped by
# WATCH_APPROVAL_REMIND_MAX_SECS (21600).
approval_remind_due_secs() {
    local n="$1" base="${WATCH_IDLE_CAPACITY_WAKE_SECS:-2700}" cap="${WATCH_APPROVAL_REMIND_MAX_SECS:-21600}" due
    due=$(( base << (n > 20 ? 20 : n) ))
    if [ "$due" -gt "$cap" ]; then
        due=$(( cap * (n > 1 ? n - 2 : 1) ))
        [ "$due" -ge "$cap" ] || due="$cap"
    fi
    printf '%s\n' "$due"
}

# approval_reminder_pass (issue #1046 B)
#
# An open "Pending your approval:" question is the OPERATOR's to answer, so
# the reminder goes to the operator, never to the coordinator as a wake (the
# coordinator can't answer it). Reminders come at approval ages
# approval_remind_due_secs 0,1,2... : logged as approval.reminder, appended to
# $APPROVAL_REMIND_LOG, and handed to $WATCH_OPERATOR_REMIND_CMD (one argument:
# the message; unset = log only) for a push or mail hook. State (episode start +
# count sent) lives on disk in $APPROVAL_REMIND_STATE_FILE; it resets when the
# question is answered. WATCH_APPROVAL_REMIND=0 turns it off.
approval_reminder_pass() {
    [ "${WATCH_APPROVAL_REMIND:-1}" = "1" ] || return 0
    local state="$APPROVAL_REMIND_STATE_FILE" age now start sent=0 saved_start=0 due msg
    if [ -e "$SWARM_PARKED_FILE" ] || ! age="$(coord_pending_approval_age)"; then
        rm -f "$state" 2>/dev/null || true
        return 0
    fi
    now=$(date +%s)
    start=$(( now - age ))
    [ -r "$state" ] && read -r saved_start sent < "$state"
    [[ "$saved_start" =~ ^[0-9]+$ ]] || saved_start=0
    [[ "$sent" =~ ^[0-9]+$ ]] || sent=0
    # A different approval (start moved by more than clock jitter) restarts the schedule.
    if [ $(( start - saved_start )) -gt 120 ] || [ $(( saved_start - start )) -gt 120 ]; then
        sent=0
    else
        start="$saved_start"
    fi
    # Catch up in one step: a watcher restarted (or unparked) hours into an
    # approval has no state, and must send ONE reminder, not one per tick.
    local advanced=0
    while [ "$age" -ge "$(approval_remind_due_secs "$sent")" ]; do
        sent=$((sent + 1)); advanced=1
    done
    if [ "$advanced" = 0 ]; then
        printf '%s %s\n' "$start" "$sent" > "$state" 2>/dev/null || true
        return 0
    fi
    msg="Approval waiting on you for $((age / 3600))h$(( (age % 3600) / 60 ))m in $(basename "$PROJECT_DIR") (reminder ${sent}): answer in the coordinator window; the swarm does not wait on it for unrelated work."
    log_event approval.reminder "age=${age}s n=${sent} next_due=$(approval_remind_due_secs "$sent")s"
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY] would remind operator: $msg"
    else
        printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$msg" >> "$APPROVAL_REMIND_LOG" 2>/dev/null || true
        # Run via sh so a value with arguments ("notify-send -u critical") works; the
        # message is passed as $1, never spliced into the command text (#1049).
        if [ -n "${WATCH_OPERATOR_REMIND_CMD:-}" ]; then
            local rc=0
            timeout 30 sh -c "$WATCH_OPERATOR_REMIND_CMD \"\$1\"" sh "$msg" >/dev/null 2>&1 || rc=$?
            [ "$rc" = 0 ] || log_event watch.remind_cmd_failed "exit=$rc cmd=$WATCH_OPERATOR_REMIND_CMD"
        fi
    fi
    printf '%s %s\n' "$start" "$sent" > "$state" 2>/dev/null || true
}

# blocked_pr_sweep_pass (issue #1046 C)
#
# Issues blocked behind a PR carry `blocked` plus a `blocked:pr-N` label. When
# PR N is merged, remove `blocked:pr-N`, remove `blocked` too if no other
# blocked:pr-* label remains, and ring the coordinator once (blocked_pr_cleared)
# that those issues are dispatchable. A closed-unmerged PR is left alone: the
# block is then a human call. At most one gh sweep per
# WATCH_BLOCKED_PR_SWEEP_SECS (600; 0 = off). `blocked` is removed before
# the blocked:pr-N labels, so a failed edit is retried next sweep and never announced.
LAST_BLOCKED_PR_SWEEP=0
blocked_pr_sweep_pass() {
    [ "${WATCH_BLOCKED_PR_SWEEP_SECS:-600}" -gt 0 ] || return 0
    [ -e "$SWARM_PARKED_FILE" ] && return 0
    local now json pr st issue rest list="" n=0
    now=$(date +%s)
    [ $((now - LAST_BLOCKED_PR_SWEEP)) -ge "${WATCH_BLOCKED_PR_SWEEP_SECS:-600}" ] || return 0
    LAST_BLOCKED_PR_SWEEP=$now
    local mirror_issues="" mirror_prs=""
    if github_source_is_cminder && mirror_issues="$(github_refs_fetch ISSUE OPEN 500)"; then
        # issue #1210: same {number, labels:[{name}]} shape gh returns, from the mirror
        json="$(jq -c '[.refs[] | select((.labels // []) | map(if type == "object" then .name else . end) | index("blocked"))
                | {number, labels: [(.labels // [])[] | if type == "object" then . else {name: .} end]}]' <<< "$mirror_issues" 2>/dev/null)" || return 0
        mirror_prs="$(github_refs_fetch PR ALL 500)" || mirror_prs=""
    else
        mirror_issues=""
        json="$(cd "$PROJECT_DIR" && gh issue list --state open --label blocked --limit 200 --json number,labels 2>/dev/null)" || return 0
    fi
    # one "<issue> <pr>[,<pr>...]" line per issue carrying blocked:pr-N labels
    local lines
    lines="$(printf '%s' "$json" | jq -r '.[] | [(.labels[].name | select(test("^blocked:pr-[0-9]+$")) | sub("^blocked:pr-"; ""))] as $p | select($p | length > 0) | "\(.number) \($p | join(","))"' 2>/dev/null)" || return 0
    [ -n "$lines" ] || return 0
    local -A merged=() checked=()
    while read -r issue rest; do
        [ -n "$issue" ] || continue
        local mergedprs="" open_left=0
        for pr in ${rest//,/ }; do
            if [ -z "${checked[$pr]:-}" ]; then
                st=""
                if [ -n "$mirror_prs" ]; then
                    st="$(jq -r --argjson n "$pr" '[.refs[] | select(.number == $n)][0].state // "" | ascii_upcase' <<< "$mirror_prs" 2>/dev/null)" || st=""
                fi
                # not in the mirror (outside its 500-row window): ask gh, as before
                [ -n "$st" ] || st="$(cd "$PROJECT_DIR" && gh pr view "$pr" --json state --jq .state 2>/dev/null)" || st=""
                checked[$pr]=1
                [ "$st" = "MERGED" ] && merged[$pr]=1
            fi
            if [ -n "${merged[$pr]:-}" ]; then mergedprs="${mergedprs:+$mergedprs,}$pr"; else open_left=1; fi
        done
        [ -n "$mergedprs" ] || continue
        if [ "$DRY_RUN" = "1" ]; then
            echo "[DRY] would remove blocked:pr-$mergedprs from issue #$issue"
            continue
        fi
        # Fully unblocked: drop `blocked` FIRST. If that edit fails the
        # blocked:pr-N labels are still there, so the next sweep retries; the
        # other order would strand the issue blocked with nothing to find it by.
        if [ "$open_left" = 0 ]; then
            (cd "$PROJECT_DIR" && gh issue edit "$issue" --remove-label blocked >/dev/null 2>&1) || continue
        fi
        for pr in ${mergedprs//,/ }; do
            (cd "$PROJECT_DIR" && gh issue edit "$issue" --remove-label "blocked:pr-$pr" >/dev/null 2>&1) || true
        done
        log_event blocked_pr.cleared "issue=$issue prs=$mergedprs unblocked=$((1 - open_left))"
        if [ "$open_left" = 0 ]; then
            list="${list:+$list, }#$issue (PR $mergedprs merged)"
            n=$((n + 1))
        fi
    done <<< "$lines"
    [ "$n" -gt 0 ] || return 0
    if coord_inbox_write blocked_pr_cleared "Unblocked: $list. The PR each issue waited on has merged; the watcher removed its blocked:pr-N and blocked labels. These issues are dispatchable now (act, then report)."; then
        log_event coord.inbox.write "trigger=blocked_pr_cleared count=$n"
        coord_ring_doorbell blocked_pr_cleared "count=$n"
    else
        echo "[$(date +%T)] WARN: failed to write coord-inbox blocked_pr_cleared entry" >&2
    fi
}

# ci_failing_ring_pass (issue #729)
#
# Rings once for the ci_failing notes ready_sweep_pass queued in
# $CI_FAILING_RING_DIR (a directory of "<pr>-<sha>" files: the two loops are
# separate OS processes, so the hand-off has to live on disk). Files are
# removed before ringing, so a crash loses at most a doorbell (the inbox note
# is already durable); a held ring is re-marked by coord_ring_doorbell itself.
# issue #739: a ring that FAILED (lock timeout, llm-start error) re-queues its
# files, each holding its attempt count, up to CI_FAILING_RING_MAX_TRIES; past
# that the note waits for the coordinator's next wake (logged, not retried).
ci_failing_ring_pass() {
    [ -d "$CI_FAILING_RING_DIR" ] || return 0
    local f name n=0 first="" list="" tries rc=0 max="${CI_FAILING_RING_MAX_TRIES:-3}"
    local -A attempts=()
    for f in "$CI_FAILING_RING_DIR"/*; do
        [ -e "$f" ] || continue
        name="${f##*/}"
        tries="$(cat "$f" 2>/dev/null)"; [[ "$tries" =~ ^[0-9]+$ ]] || tries=0
        attempts[$name]=$((tries + 1))
        rm -f "$f" 2>/dev/null || continue
        n=$((n + 1))
        [ -n "$first" ] || first="$name"
        list="${list:+$list,}$name"
    done
    [ "$n" -gt 0 ] || return 0
    if [ "$n" = "1" ]; then
        coord_ring_doorbell ci_failing "pr=${first%%-*} sha=${first#*-}" || rc=$?
    else
        coord_ring_doorbell ci_failing "count=$n prs=$list" || rc=$?
    fi
    [ "$rc" != "0" ] || return 0
    for name in "${!attempts[@]}"; do
        if [ "${attempts[$name]}" -ge "$max" ]; then
            log_event coord.wake.giveup "trigger=ci_failing note=$name tries=${attempts[$name]}"
        else
            mkdir -p "$CI_FAILING_RING_DIR" 2>/dev/null && printf '%s' "${attempts[$name]}" > "$CI_FAILING_RING_DIR/$name" 2>/dev/null || true
        fi
    done
}

# pr_ci_green_ring_pass (issue #1033)
#
# Rings once for the pr_ci_green notes pr_poll_pass queued in
# $PR_CI_GREEN_RING_DIR ("<pr>-<sha>" files); same disk hand-off and
# remove-before-ring contract as watcher_dead_ring_pass. The note is already
# durable, so a lost ring only delays it until the coordinator's next wake.
pr_ci_green_ring_pass() {
    [ -d "$PR_CI_GREEN_RING_DIR" ] || return 0
    local f n=0 list=""
    for f in "$PR_CI_GREEN_RING_DIR"/*; do
        [ -e "$f" ] || continue
        rm -f "$f" 2>/dev/null || continue
        n=$((n + 1))
        list="${list:+$list,}${f##*/}"
    done
    [ "$n" -gt 0 ] || return 0
    coord_ring_doorbell pr_ci_green "count=$n prs=$list"
}

# watcher_dead_ring_pass (issue #756)
#
# Rings once for the watcher_dead notes watcher_sibling_sweep_pass queued in
# $WATCHER_DEAD_RING_DIR (one file per sibling project name), same disk
# hand-off and remove-before-ring contract as ci_failing_ring_pass.
watcher_dead_ring_pass() {
    [ -d "$WATCHER_DEAD_RING_DIR" ] || return 0
    local f n=0 list=""
    for f in "$WATCHER_DEAD_RING_DIR"/*; do
        [ -e "$f" ] || continue
        rm -f "$f" 2>/dev/null || continue
        n=$((n + 1))
        list="${list:+$list,}${f##*/}"
    done
    [ "$n" -gt 0 ] || return 0
    coord_ring_doorbell watcher_dead "count=$n projects=$list"
}

# runner_offline_ring_pass (issue #899)
#
# Rings once for the runner_offline notes runner_health_sweep_pass queued in
# $RUNNER_OFFLINE_RING_DIR; same disk hand-off and remove-before-ring
# contract as watcher_dead_ring_pass.
runner_offline_ring_pass() {
    [ -d "$RUNNER_OFFLINE_RING_DIR" ] || return 0
    local f n=0 list=""
    for f in "$RUNNER_OFFLINE_RING_DIR"/*; do
        [ -e "$f" ] || continue
        rm -f "$f" 2>/dev/null || continue
        n=$((n + 1))
        list="${list:+$list,}${f##*/}"
    done
    [ "$n" -gt 0 ] || return 0
    coord_ring_doorbell runner_offline "count=$n runners=$list"
}

# run_capacity_wake_loop: the passes above (plus ci_failing_ring_pass, watcher_dead_ring_pass), every WATCH_CAPACITY_POLL_SECS.
run_capacity_wake_loop() {
    while true; do
        sleep "$WATCH_CAPACITY_POLL_SECS"
        dispatch_pause_wake_pass || true
        host_load_wake_pass || true
        dispatch_retry_pass || true
        idle_capacity_wake_pass || true
        approval_reminder_pass || true
        blocked_pr_sweep_pass || true
        ci_failing_ring_pass || true
        watcher_dead_ring_pass || true
        runner_offline_ring_pass || true
        pr_ci_green_ring_pass || true
    done
}

# ---------------------------------------------------------------------------
# Backend: inotify
# ---------------------------------------------------------------------------
run_inotify() {
    # Watch the workspace (parent of project) recursively, filtering events
    # to outcomes inside wt-issue-*/.swarm/tasks/done/, outbox messages,
    # claim markers, and (issue #461) this project's own coord-inbox/. The
    # listener does `mv processing/X.md done/X.md` followed by writing
    # done/X.json — both surface as create/moved_to events.
    #
    # issue #357: this name-glob CAN match a sibling project's worktree
    # under flat grouping (inotifywait has no equivalent of `git worktree
    # list` to scope its recursive watch), but that's harmless here — every
    # matched path is still run through dispatch_outcome/dispatch_message
    # below, which reject anything not registered as $PROJECT_DIR's own
    # worktree via is_our_worktree() before any action is taken. Left as a
    # glob rather than watching each own-worktree dir individually because
    # inotify has no cheap way to add watches for worktrees created AFTER
    # this process starts without re-globbing anyway.
    #
    # --exclude noisy dirs to keep watch count low.
    #
    # (issue #506 self-review) Drain any claim marker already on disk
    # before inotifywait attaches — the same startup gap run_poll's
    # dispatch_claims closes (see scan_claims' header): inotify only
    # reports events from here forward, so a marker a listener wrote while
    # this watcher was restarting would otherwise sit unforwarded forever.
    # (issue #461 self-review) Same drain for coord-inbox: inotify never
    # reports a file that already existed before it attached, so a note
    # dropped moments before this watcher restarted would otherwise sit
    # unreported for as long as nothing else happens to re-touch it —
    # reproducing this issue's own incident across every restart.
    dispatch_claims
    dispatch_inbox_drops
    inotifywait -m -r \
        --exclude '/(\.git|node_modules|build|target|\.gradle|dist|out|\.next|\.venv|venv)(/|$)' \
        -e create -e moved_to \
        --format '%w%f' \
        "$WORKSPACE" 2>/dev/null \
    | while IFS= read -r path; do
        case "$path" in
            */wt-issue-*/.swarm/tasks/done/*.ok.json|*/wt-issue-*/.swarm/tasks/done/*.err.json)
                dispatch_outcome "$path"
                ;;
            */wt-issue-*/.swarm/tasks/outbox/processed/*)
                # Lifecycle archive (coordinator mv after handling) — the
                # mv into processed/ raises moved_to too; not a new message.
                ;;
            */wt-issue-*/.swarm/tasks/outbox/*.md)
                # Worker message (issue #129). Only final names trigger:
                # the write convention is mktemp WITHOUT the .md suffix,
                # then mv — so half-written temp files never match *.md.
                [ "$WATCH_OUTBOX" = "1" ] && dispatch_message "$path"
                ;;
            */wt-issue-*/.swarm/tasks/claims/*.claim)
                # worker-listener.sh self-heal claim marker (issue #506) —
                # same mktemp-then-mv convention as outbox messages above.
                # The startup race this branch would otherwise have (a
                # marker already on disk before inotify started watching,
                # same shape as run_poll's own startup gap — see
                # scan_claims' header) is covered by the dispatch_claims
                # drain just above, before inotifywait starts. What's left
                # is a much narrower window — a marker written in the gap
                # between that drain and inotifywait actually attaching —
                # inherent to any event-driven watch with no atomic
                # "start watching AND list existing files" primitive, and
                # not worth chasing further on a host that runs the poll
                # backend in practice (inotify-tools isn't installed here).
                dispatch_selfheal_claim "$path"
                ;;
            "$COORD_INBOX_PROCESSED_DIR"/*)
                # Lifecycle archive (coordinator mv after handling, or this
                # watcher's own coord_inbox_write targets COORD_INBOX_DIR
                # directly and never this subdir) — not a new item.
                ;;
            "$COORD_INBOX_DIR"/*.md)
                # issue #461: a file landed in the coordinator's own inbox —
                # see on_inbox_drop's header for why this needs its own
                # watch (not just the done/outbox/claims ones above), and
                # coord_inbox_write's header for why its .self marker is
                # always on disk by the time this inotify event (or the
                # poll backend's own scan) can see the .md file, which is
                # what makes firing on_inbox_drop for a file this watcher
                # itself just wrote (via coord_inbox_write in
                # on_outcome/on_message/on_activity/the periodic sweeps)
                # harmless rather than a second, spurious wake. A note
                # that was already on disk before this process started is
                # instead handled by the dispatch_inbox_drops drain above,
                # right before inotifywait attaches — this `create`/
                # `moved_to` case only ever fires for one that arrives
                # live, after that drain, same split as the claims arm
                # just above.
                on_inbox_drop "$path"
                ;;
        esac
    done
}

# scan_claims / dispatch_claims — worker-listener.sh self-heal claim
# markers (issue #506), used by run_poll below. Deliberately kept OUT of
# run_poll's scan_outcomes/seen_file: a claim marker is a one-shot handoff
# buffer that on_selfheal_claim deletes once forwarded (see its header), so
# every marker that exists on disk must be dispatched, full stop —
# including one a listener dropped moments before this watcher (re)started
# (self-review on this issue's own PR: baselining it into seen_file at
# startup, the way done/outbox outcomes correctly ARE baselined so they're
# never replayed, would silently swallow it instead), and including a path
# whose task_id gets reused by a later requeue after its first marker was
# already forwarded+deleted (seen_file only drops a path once some OTHER
# new path arrives in the same tick — see run_poll's `echo "$current" >
# seen_file` gate — so a quiet period followed by a reused name would
# otherwise be misread as "already handled"). Scanning fresh every tick and
# dispatching unconditionally sidesteps both: a marker disappears from the
# next scan as soon as it's deleted, and a recreated one is always new
# again. Top-level (not nested in run_poll, unlike its sibling
# scan_outcomes) so tests can extract and drive them directly.
#
# scan_claims [wt_list] — wt_list is an optional newline-separated list of
# own-worktree dirs (own_worktree_dirs_for_scan's own output). run_poll's
# loop already computes this once per tick for scan_outcomes (its own
# `git worktree list` call, issue #357); passing it through here avoids
# running that same `git worktree list` a second time every POLL_SECS tick
# (self-review on this issue's own PR) — callers with no ready-made list
# (run_inotify's one-shot startup drain, this file's own tests) just omit
# it and scan_claims resolves it itself, same as before.
scan_claims() {
    local wt_list="${1:-}"
    local claims_dirs=() wt
    if [ -z "$wt_list" ]; then
        wt_list="$(own_worktree_dirs_for_scan "$PROJECT_DIR")"
    fi
    while IFS= read -r wt; do
        [ -n "$wt" ] || continue
        [ -d "$wt/.swarm/tasks/claims" ] && claims_dirs+=("$wt/.swarm/tasks/claims")
    done <<< "$wt_list"
    [ "${#claims_dirs[@]}" -gt 0 ] || return 0
    find "${claims_dirs[@]}" -maxdepth 1 -name '*.claim' -print 2>/dev/null
}

# dispatch_claims [wt_list] — see scan_claims above for wt_list.
dispatch_claims() {
    local wt_list="${1:-}"
    local path
    while IFS= read -r path; do
        [ -z "$path" ] && continue
        dispatch_selfheal_claim "$path"
    done < <(scan_claims "$wt_list")
}

# scan_inbox_drops / dispatch_inbox_drops — this project's own coord-inbox
# (issue #461), used by run_poll and run_inotify's startup drain. Kept OUT
# of run_poll's scan_outcomes/seen_file for the exact reason scan_claims is
# (see its header above): seen_file's startup baseline is correct for
# outcomes — an old, already-handled one must never replay after a restart
# — but wrong here. A still-unprocessed coord-inbox note (one the
# coordinator hasn't yet triaged into processed/) IS the pending signal
# itself; baselining it into "already seen" at startup, the first version
# of this fix did by folding it into scan_outcomes, would silently swallow
# a note left over from before a restart — reproducing this issue's own
# incident every time the watcher restarts while a note is still pending
# (self-review on this issue's own PR). on_inbox_drop's own per-file marker
# (COORD_INBOX_SELF_DIR), not seen_file, is what stops a still-pending note
# from being redecided on every subsequent tick. Top-level (not nested in
# run_poll) so tests can extract and drive them directly, same as
# scan_claims/dispatch_claims.
scan_inbox_drops() {
    [ -d "$COORD_INBOX_DIR" ] || return 0
    find "$COORD_INBOX_DIR" -maxdepth 1 -name '*.md' -print 2>/dev/null
}

dispatch_inbox_drops() {
    local path
    while IFS= read -r path; do
        [ -z "$path" ] && continue
        on_inbox_drop "$path"
    done < <(scan_inbox_drops)
}

# ---------------------------------------------------------------------------
# Backend: polling (find)
# ---------------------------------------------------------------------------
run_poll() {
    # Build a baseline of currently-known outcome JSONs so we don't fire
    # for anything that existed before the watcher started.
    # NOTE: seen_file is intentionally script-global (no `local`) so the
    # shared EXIT/INT/TERM trap (set once, near the bottom of the script —
    # see cleanup_on_exit) can reach it even if a signal arrives outside of
    # run_poll's stack frame. Deliberately NOT setting a trap here: bash
    # traps are process-wide, so a second `trap ... EXIT` here would
    # silently replace the one that also kills the background timer loop.
    seen_file=$(mktemp -t coord-watch-seen-XXXXXX)

    # Scan only wt-issue-*/.swarm/tasks/done dirs under this project's OWN
    # worktrees (own_worktree_dirs_for_scan() -> swarm_own_worktree_dirs(),
    # issue #357 — `git worktree list` against $PROJECT_DIR's own repo, not
    # a name-glob under $WORKSPACE that a sibling project's swarm can also
    # populate under flat grouping; own_worktree_dirs_for_scan() falls back
    # to that raw glob, fail-open, if $PROJECT_DIR isn't a working git repo
    # — see its header above). May expand to nothing if no worker worktrees
    # exist yet — handle that gracefully so the find call gets an empty arg
    # list.
    # scan_outcomes [wt_list] — wt_list is an optional pre-fetched
    # own_worktree_dirs_for_scan() listing (see scan_claims' header above
    # for why: sharing it avoids calling `git worktree list` twice every
    # tick). Omitted, it resolves the list itself, same as before.
    scan_outcomes() {
        local wt_list="${1:-}"
        local done_dirs=() outbox_dirs=() wt
        if [ -z "$wt_list" ]; then
            wt_list="$(own_worktree_dirs_for_scan "$PROJECT_DIR")"
        fi
        while IFS= read -r wt; do
            [ -n "$wt" ] || continue
            [ -d "$wt/.swarm/tasks/done" ] && done_dirs+=("$wt/.swarm/tasks/done")
            [ -d "$wt/.swarm/tasks/outbox" ] && outbox_dirs+=("$wt/.swarm/tasks/outbox")
        done <<< "$wt_list"
        {
            if [ "${#done_dirs[@]}" -gt 0 ]; then
                find "${done_dirs[@]}" -maxdepth 1 \
                    \( -name '*.ok.json' -o -name '*.err.json' \) -print 2>/dev/null
            fi
            # Worker messages (issue #129). -maxdepth 1 keeps the archived
            # outbox/processed/ subtree out of the scan.
            if [ "$WATCH_OUTBOX" = "1" ] && [ "${#outbox_dirs[@]}" -gt 0 ]; then
                find "${outbox_dirs[@]}" -maxdepth 1 -name '*.md' -print 2>/dev/null
            fi
        } | sort -u
    }

    local wt_list
    wt_list="$(own_worktree_dirs_for_scan "$PROJECT_DIR")"
    scan_outcomes "$wt_list" > "$seen_file"
    # Readiness signal (issue #1032): outcomes dropped after this line fire a
    # wake; ones that landed before it are baselined and never will. Tests
    # wait on this instead of guessing a boot time with a fixed sleep.
    log_event watch.baselined "backend=poll"
    # Drain any marker/inbox-note already on disk before this watcher's
    # first full tick — see scan_claims' and scan_inbox_drops' headers for
    # why these two scans must NOT be skipped the way the done/outbox
    # baseline above intentionally is.
    dispatch_claims "$wt_list"
    dispatch_inbox_drops

    while true; do
        local current diff_new
        wt_list="$(own_worktree_dirs_for_scan "$PROJECT_DIR")"
        current=$(scan_outcomes "$wt_list")

        # New paths = in current, not in seen. Guard against the shutdown
        # race where the EXIT trap removes seen_file mid-iteration.
        [ -f "$seen_file" ] || break
        diff_new=$(comm -23 <(echo "$current") "$seen_file" 2>/dev/null || true)
        if [ -n "$diff_new" ]; then
            while IFS= read -r path; do
                [ -z "$path" ] && continue
                case "$path" in
                    */.swarm/tasks/outbox/*.md)  dispatch_message "$path" ;;
                    *)                            dispatch_outcome "$path" ;;
                esac
            done <<< "$diff_new"
            echo "$current" > "$seen_file"
        fi

        dispatch_claims "$wt_list"
        dispatch_inbox_drops

        # Backgrounded + `wait`, not a bare foreground `sleep` (issues
        # #570/#571): bash defers a trapped TERM/INT until the current
        # foreground command finishes, so a plain `sleep "$POLL_SECS"`
        # here left a killed watcher alive for up to POLL_SECS seconds —
        # long enough (POLL_SECS=10 in CI's .env.example) to make
        # test-watcher-stale-check.sh's Test 7 see it as still FRESH.
        # `wait` on a backgrounded child returns the instant the trap
        # fires, so cleanup_on_exit's kills run immediately instead of
        # waiting out the sleep. POLL_SLEEP_PID lets cleanup_on_exit reap
        # this one too, so a signal that arrives mid-sleep doesn't orphan
        # the backgrounded `sleep` process.
        sleep "$POLL_SECS" &
        POLL_SLEEP_PID=$!
        wait "$POLL_SLEEP_PID" 2>/dev/null
        POLL_SLEEP_PID=""
    done
}

# ---------------------------------------------------------------------------
# Timer loop startup (issue #119) — independent of the outcome-driven
# backend selected above. Started here (after every function it calls is
# defined, and after the backend case below so shutdown ordering doesn't
# matter) so it's live before we block in run_inotify/run_poll.
# WATCH_TIMER_PID / WORKER_COMPACT_TIMER_PID / AUTO_COMPACT_POLL_TIMER_PID
# are pre-declared (empty) up near the shared trap installation, above —
# this just fills them in when each feature is on. Three separate processes
# (issues #226 and #210) — see run_worker_compact_loop's and
# run_auto_compact_poll_loop's header comments for why those sweeps don't
# share run_watch_timer_loop's process.
# ---------------------------------------------------------------------------
# issue #430: COORD_WAKE_BUSY_RETRY_SECS must also start this loop —
# coord_wake_hold_retry_pass is ticked from inside it, same as every other
# pass here — or a deployment with every other timer-loop feature disabled
# (all plausible in a minimal/test config) would silently never retry a
# busy-pane-deferred wake at all, leaving it stuck until the process
# restarts. (COORD_WAKE_RETRY_SECS, issue #422's older dirty-draft retry,
# has this identical gap and predates this fix — out of scope here, but
# worth folding in alongside this one if it's ever revisited.)
if [ "$WATCH_PR_POLL_SECS" -gt 0 ] || [ "$WATCH_CHECK_ON_DONE" = "1" ] || [ "$WATCH_ORPHAN_SWEEP_SECS" -gt 0 ] || [ "$WATCH_READY_SWEEP_SECS" -gt 0 ] || [ "$WATCH_STALE_CHECKOUT_SECS" -gt 0 ] || [ "$WATCH_BG_VIOLATION_SWEEP_SECS" -gt 0 ] || [ "$WATCH_TIMEOUT_RETRY_SWEEP_SECS" -gt 0 ] || [ "$WATCH_ACTIVITY_POLL_SECS" -gt 0 ] || [ "$WATCH_WORKTREE_SWEEP_SECS" -gt 0 ] || [ "$WATCH_PENDING_BRIEF_SWEEP_SECS" -gt 0 ] || [ "$WATCH_PR_STATUS_SWEEP_SECS" -gt 0 ] || [ "$WATCH_STRANDED_BRIEF_SWEEP_SECS" -gt 0 ] || [ "$WATCH_RUNNER_HEALTH_SECS" -gt 0 ] || [ "$WATCH_CMINDER_EVENTS_SECS" -gt 0 ] || [ "$WATCH_SIBLING_SWEEP_SECS" -gt 0 ] || [ "$COORD_WAKE_HOLD_RETRY_SECS" -gt 0 ] || [ "$WATCH_SIDELINE_SWEEP_SECS" -gt 0 ] || { [ "$WATCH_WINDOW_FLAGS" = "1" ] && [ "$WATCH_WINDOW_FLAGS_SWEEP_SECS" -gt 0 ]; }; then
    run_watch_timer_loop &
    WATCH_TIMER_PID=$!
    log_event watch.timer.start "pr_poll_secs=$WATCH_PR_POLL_SECS check_on_done=$WATCH_CHECK_ON_DONE orphan_sweep_secs=$WATCH_ORPHAN_SWEEP_SECS ready_sweep_secs=$WATCH_READY_SWEEP_SECS bg_violation_sweep_secs=$WATCH_BG_VIOLATION_SWEEP_SECS timeout_retry_sweep_secs=$WATCH_TIMEOUT_RETRY_SWEEP_SECS activity_poll_secs=$WATCH_ACTIVITY_POLL_SECS worktree_sweep_secs=$WATCH_WORKTREE_SWEEP_SECS pending_brief_sweep_secs=$WATCH_PENDING_BRIEF_SWEEP_SECS pr_status_sweep_secs=$WATCH_PR_STATUS_SWEEP_SECS stranded_brief_sweep_secs=$WATCH_STRANDED_BRIEF_SWEEP_SECS sibling_sweep_secs=$WATCH_SIBLING_SWEEP_SECS runner_health_secs=$WATCH_RUNNER_HEALTH_SECS window_flags_sweep_secs=$([ "$WATCH_WINDOW_FLAGS" = "1" ] && echo "$WATCH_WINDOW_FLAGS_SWEEP_SECS" || echo 0) sideline_secs=$WATCH_SIDELINE_SECS sideline_sweep_secs=$WATCH_SIDELINE_SWEEP_SECS"
fi
if [ "$WORKER_AUTO_COMPACT" = "1" ] || [ "$WORKER_AUTO_DELIVER" = "1" ]; then
    run_worker_compact_loop &
    WORKER_COMPACT_TIMER_PID=$!
    log_event watch.timer.start "worker_auto_compact=$WORKER_AUTO_COMPACT worker_auto_deliver=$WORKER_AUTO_DELIVER scan_secs=$WORKER_COMPACT_SCAN_SECS"
fi
if [ "$AUTO_COMPACT" = "1" ] && [ "$AUTO_COMPACT_TICK_SECS" -gt 0 ] && ! coord_split_active; then
    run_auto_compact_poll_loop &
    AUTO_COMPACT_POLL_TIMER_PID=$!
    log_event watch.timer.start "auto_compact_tick_secs=$AUTO_COMPACT_TICK_SECS auto_compact_cooldown_secs=$AUTO_COMPACT_COOLDOWN_SECS"
fi
# issue #717 (A2) — opt-in; a swarm that never sets COORD_RECYCLE=1 gets no
# new process and no behavior change.
if [ "$COORD_RECYCLE" = "1" ] && [ "$COORD_RECYCLE_TICK_SECS" -gt 0 ] && ! coord_split_active; then
    run_coord_recycle_loop &
    COORD_RECYCLE_TIMER_PID=$!
    log_event watch.timer.start "coord_recycle_tick_secs=$COORD_RECYCLE_TICK_SECS coord_recycle_hours=$COORD_RECYCLE_HOURS"
fi
# issue #765: split mode rechecks the inbox on a timer (batch window, items an
# event path did not start a run for). The loop always runs (#767): the mode is
# read from .swarm/.env on every tick, so a flip to split needs no watcher
# restart; while the mode is resident each tick returns at once and logs nothing.
run_split_loop &
SPLIT_LOOP_PID=$!
if coord_split_active; then
    log_event watch.timer.start "coord_mode=split split_tick_secs=$COORD_SPLIT_TICK_SECS"
fi
# issue #366 Part A — opt-in only; a swarm that never sets STALL_WAKE_SECS
# gets no new process and no behavior change at all.
if [ "$STALL_WAKE_SECS" -gt 0 ]; then
    run_stall_wake_loop &
    STALL_WAKE_TIMER_PID=$!
    log_event watch.timer.start "stall_wake_secs=$STALL_WAKE_SECS"
fi
# Night-queue wakes: own process, started only when either check is on.
if [ "$WATCH_CAPACITY_POLL_SECS" -gt 0 ] && { [ "$WATCH_DISPATCH_PAUSE_WAKE" = "1" ] || [ "$WATCH_IDLE_CAPACITY_WAKE_SECS" -gt 0 ] || [ "$WATCH_READY_SWEEP_SECS" -gt 0 ]; }; then
    run_capacity_wake_loop &
    CAPACITY_WAKE_TIMER_PID=$!
    log_event watch.timer.start "capacity_poll_secs=$WATCH_CAPACITY_POLL_SECS dispatch_pause_wake=$WATCH_DISPATCH_PAUSE_WAKE idle_capacity_wake_secs=$WATCH_IDLE_CAPACITY_WAKE_SECS"
fi
# issue #296 — unconditional (subject only to its own WATCHER_STALE_CHECK
# flag), unlike the three loops above which only start when their own
# feature is enabled; see run_stale_check_loop's header comment.
if [ "$WATCHER_STALE_CHECK" = "1" ] && [ "$WATCHER_STALE_CHECK_SECS" -gt 0 ]; then
    run_stale_check_loop &
    STALE_CHECK_PID=$!
    log_event watch.timer.start "watcher_stale_check_secs=$WATCHER_STALE_CHECK_SECS"
fi

case "$BACKEND" in
    inotify) run_inotify ;;
    poll)    run_poll ;;
esac
