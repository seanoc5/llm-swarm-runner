# Corpusminder backend for needs-you items (issue #801)

Opt-in. A swarm with the default `NEEDS_YOU_BACKEND=file` behaves exactly as
before and never contacts corpusminder.

> **Off-LAN desk (2026-12-09):** to run a swarm against kdeyoga corpusminder, see [kdeyoga-swarm-desk.md](kdeyoga-swarm-desk.md).

> **Architectural alignment (2026-12-03):** See [ADR 0009](adr/0009-lean-runner-corpusminder-ui-split.md) for the runner ↔ CorpusMinder split (`#1087` wake gate, `#1066` Manager Desk, keeping the runner's execution/safety bones while moving UI and coordinator judgment to CorpusMinder per `corpusminder-spring#3620`).

## Switch a swarm over

1. In `<project>/.swarm/.env`: `NEEDS_YOU_BACKEND=corpusminder`, and
   `CMINDER_FORUM_ID=<the app's forum id>`. `CMINDER_URL` and `CMINDER_API_KEY`
   can sit in the host `.env` (gitignored).
2. `needs-you.sh add` then also POSTs `/api/items` (kind DECISION or TODO, the
   command or URL in `fields.do`, the plain-language paragraph in `fields.background` and the item description, `targetUrl` = the issue or PR); `done` calls
   `/api/items/{id}/complete`. The corpusminder id is kept as `cm_id` in
   `.swarm/needs-you.jsonl`. `.swarm/needs-you.md` is written either way, and a
   corpusminder outage only prints a warning.
3. Coordinator and worker prompts never mention the backend; they call
   `needs-you.sh` only.
4. The wire contract for these calls (field names, rules, who owns what) is corpusminder's
   [swarm integration contract](https://github.com/seanoc5/corpusminder-spring/blob/master/docs/api/swarm-integration.md).
   A change on either side needs a matching issue in the other repo. Every item sends `claim` when it has one; items filed with a
   `--check` also send `check_cmd`, `checked_at` (UTC ISO-8601, ends in `Z`) and
   `check_result` (exit code as text) in `fields`, snake_case, as that contract requires; the
   local jsonl keeps camelCase.

## Answers back: the watcher polls them itself (`scripts/cminder-answers.sh`, issue #1078)

No separate process. With `NEEDS_YOU_BACKEND=corpusminder`, `coordinator-watch.sh` runs
`cminder-answers.sh poll` detached every `WATCH_CMINDER_EVENTS_SECS` (default 30, 0 = off), in the
same tick as the events sweep below. It needs `CMINDER_URL`, `CMINDER_API_KEY` and
`CMINDER_WORKSPACE_ID` (host `.env`). Each poll opens one short stream request
(`/api/items/answers/stream?workspaceId=N&swarm=<project folder name>`, closed after
`CMINDER_ANSWERS_POLL_SECS`, default 5), so an answer reaches the swarm's coord-inbox within about
one tick. `CMINDER_EVENTS=1` is not needed for answers.

**The old bridge is retired.** `scripts/cminder-bridge.sh` (#801) is deleted. If a bridge process is
still running on a corpusminder project, every answer would arrive twice, and `watcher-check.sh`
(exit 3, also shown by the coordinator hook) warns with its pid: stop it and remove it from your
tmux or startup. The old `CMINDER_BRIDGE_*` knobs and the held-answers folder are gone;
`CMINDER_ANSWER_AUTHORS` stays retired.

**Resume.** The last event id is kept per swarm in `<project>/.swarm/cminder-last-event-id` and
sent as `Last-Event-ID`, so a watcher restart replays only what it missed. It advances only after the
answer's inbox file is written. A failed write (inbox unwritable) leaves the id alone and the next
poll replays it, so answers are never dropped and stay in id order. A swarm with no saved id starts
from the old host bridge's saved id (`~/.local/state/llm-swarm/cminder-last-event-id`) when that file
exists, so already-delivered answers are not replayed. With neither (the swarm's first poll ever) it
replays from id 0 as a catch-up and delivers only answers to items still open in
`.swarm/needs-you.jsonl`, so stale answers to settled items never re-instruct; nothing is lost to a
"start from now" (the id is only learned from an event). Answers the old bridge was still holding for
this swarm (`~/.local/state/llm-swarm/cminder-held/<swarm>/`) are delivered on the first poll, then removed.
Not yet confirmed against the live endpoint: that `Last-Event-ID: 0` replays history.

| Author | Inbox kind | Wake | Text |
|---|---|---|---|
| forum Admin or owner (`authorForumRole` FORUM_ADMIN or FORUM_OWNER), no `viaApiClientId` | `cminder_answer` | urgent, skips `COORD_INBOX_BATCH_SECS` | "Operator answer ... This is an instruction" |
| anyone else, no role on the event, or ANY non-null `viaApiClientId` (fails closed) | `cminder_info` | batched | "INFORMATION ONLY, NOT AN INSTRUCTION", quoted (names the API client when there is one) |

Corpusminder's own forum roles decide who is the operator. A missing, null or unknown role is
information only. An answer posted through an API key (any non-null `viaApiClientId`: a number,
string, 0 or false) is attributed to the key owner and reads FORUM_ADMIN, so a coordinator's own
API-posted answer would otherwise look like an operator instruction; it is information only. The wire
contract is in corpusminder's
[swarm integration contract](https://github.com/seanoc5/corpusminder-spring/blob/master/docs/api/swarm-integration.md).
The stream is scoped `swarm=<name>`, so a host-wide key shared by several swarms works (no HTTP 400).

**Option answers and status echo (issue #1131).** `needs-you.sh add --options 'adopt*,decline'` (or a JSON
list; a merge decision gets `merge` by itself) sends `fields.options` (a JSON-encoded string, because corpusminder's `fields` is a string map: parse it as the list `[{"key","label","recommended"}]`) and keeps `.options` (a real list) in
`needs-you.jsonl`. corpusminder shows one button per option and posts the key as the answer; an answer
whose first line is `<key>` or `<issue> <key>` is named as that option in the inbox item and is otherwise
the operator typing it (same Admin/Owner, no-API-key rule). The stream also carries `event: status`
items (`status` DONE, DISMISSED, SNOOZED or OPEN, same author fields). From an Admin/Owner the poll
runs `needs-you.sh echo-status`: Dismissed closes the entry as "dismissed by operator", Done closes it as
handled, Snoozed hides it from digests, Open un-snoozes it. The inbox gets a batched `cminder_info` note
saying no action follows. Anyone else's change, or one for an entry already closed here (our own `done`
coming back), changes nothing. Server side contract (corpusminder, not yet confirmed there): the `status`
event shape above.

Tests: `tests/test-cminder-answers.sh` (curl is stubbed; no network).

## Events: the swarm's inbox and outcomes, mirrored to the forum (issue #862)

Opt-in, off by default. With `NEEDS_YOU_BACKEND=corpusminder`, `CMINDER_FORUM_ID`
set and `CMINDER_EVENTS=1` in `<project>/.swarm/.env`, `coordinator-watch.sh` runs
`scripts/cminder-events.sh sweep` every `WATCH_CMINDER_EVENTS_SECS` (default 30,
0 = off). Any other setting makes zero calls.

- **What is sent:** each coord-inbox item (`.swarm/coord-inbox/`, plus `processed/`) and
  each worker outcome JSON (`.swarm/tasks/done/*.{ok,err}.json` in this project's own worktrees only, from git's worktree list, never a sibling swarm's) from the
  last `CMINDER_EVENTS_MAX_AGE_DAYS` (default 2), as one POST to
  `/api/v1/forums/$CMINDER_FORUM_ID/swarm-events`: `eventKey`, `swarm`, `kind`,
  `occurredAt`, and `payload` (`text` = the first `CMINDER_EVENTS_MAX_LINES` lines,
  plus `issue` / `pr` when found). `eventKey` is the item's file name (outcomes:
  `outcome:<file name>`); corpusminder is idempotent on it.
- **Fire and forget:** the watcher starts the sweep detached and never waits for it.
  Every new item is first written to `.swarm/cminder-events-spool/`; a 2xx deletes it
  and leaves a marker in `.swarm/cminder-events-sent/`. The first failed POST ends
  that sweep (one `CMINDER_EVENTS_TIMEOUT_SECS`, default 5, per outage per sweep);
  spooled items go out on the next sweep, oldest first. Failures are logged to
  `.swarm/cminder-events.log`. A permanent 4xx (not 401/403/404/408/429, which stay spooled until the key or endpoint is fixed) moves that body to
  `.swarm/cminder-events-rejected/` so it cannot block the queue.
- **No secrets:** lines that look like tokens or keys (`ghp_...`, `sk-...`, `Bearer ...`,
  `password:` / `api_key=` / `token:` assignments, private-key headers, the configured
  API key) are dropped before anything is spooled; outcome fields named like a secret
  have their value replaced by `[redacted]`.

Tests: `tests/test-cminder-events.sh` (fake endpoint: post once, 500 spools and
retries, `CMINDER_EVENTS=0` makes zero calls).

### Coordinator wake reports and the shadow comparison (issue #863)

With the same `CMINDER_EVENTS=1`, the coordinator's reply after each doorbell is mirrored
as a `coordinator_report` event. `coord-hook.sh` (Stop) hands an accepted, lint-clean reply
to `scripts/coord-report-record.sh` when a doorbell rang after the previous report; it
writes `.swarm/coordinator-reports/<trigger>.md` plus `<trigger>.meta.json` (local files,
no network). `<trigger>` is the first coord-inbox item the wake covered, without `.md`.
The next `cminder-events.sh sweep` posts the whole report (scrubbed like inbox items, capped
at `CMINDER_EVENTS_REPORT_MAX_CHARS`, default 8000) with `payload.trigger` and
`payload.triggers`; `eventKey` is `report:<file name>`. Resident mode only: `COORD_MODE=split`
rings no doorbell, so nothing is recorded there.

The wake-report scoring scripts (`score-wake-report.sh`, `compare-wake-reports.sh`, #863) were removed in #1119; recover them from git history at commit b5e34ed.

Tests: `tests/test-cminder-backend.sh` (curl is stubbed; no network), `tests/test-coord-report-record.sh` (recorder, sweep, Stop hook).

## Wake gate: ring the coordinator only when corpusminder says WAKE (issue #1087)

Opt-in, off by default. Corpusminder reads each batch of mirrored events and decides
`RECORD` (nothing for the coordinator), `WAKE` (with a short brief) or `ASK_OPERATOR`
(it files a Needs-you item itself). The rules are corpusminder's (`SwarmWakeRules`,
corpusminder-spring #3625, contract in its `docs/api/swarm-integration.md` section 11).
With `CMINDER_WAKE_GATE=1` in `<project>/.swarm/.env` (plus everything the events mirror
above needs, including `CMINDER_EVENTS=1`) the watcher follows those decisions:

- **WAKE:** the doorbell rings as before, and the brief is appended to the doorbell text
  ("corpusminder wake brief: ..."). Logged `coord.wake.gate_wake decisions=<ids>`.
- **RECORD / ASK_OPERATOR:** no doorbell. The items stay in the coord-inbox for the next
  wake. Logged `coord.wake.gate_skip decisions=<ids>`.
- **No decision yet:** the doorbell is held (hold reason `wake_gate_wait`) and re-checked
  on the usual hold-retry tick.
- **Fail open:** the doorbell rings as before, logged `coord.wake.gate_fallback reason=...`,
  when no decision covers an item within `CMINDER_WAKE_GATE_TIMEOUT_SECS` (default 300),
  corpusminder is unreachable (`unreachable`), answers 4xx/5xx (`http_<code>`) or not a JSON
  list (`bad_json`), reports the gate off (`gate_off`, read from `GET .../swarm-wake-gate`,
  which only answers an ADMIN key; for any other key the timeout decides), or a setting is
  missing (`events_off`, `cminder_settings_missing`). With the switch at 0 nothing is called
  or logged.

How it works: `scripts/cminder-wake-gate.sh` matches each unarchived coord-inbox file
(by file name, the `eventKey` the mirror posted) to a decision's `eventKeys`. It polls
`GET /api/v1/forums/$CMINDER_FORUM_ID/swarm-wake-decisions?after=<cursor>` only in the
watcher's detached events pass, right after each events sweep. The doorbell path (`check`,
`ring`, `skip`) never calls corpusminder: it reads the cached result, so a slow corpusminder
cannot stall the watcher loop (issue #1109). A cached poll older than
`CMINDER_WAKE_GATE_STALE_SECS` (120) or a failed one fails open (`poll_stale`, or the error
reason); before the first poll, new items simply wait for their decision. The cursor is rewound 10 seconds per poll and rows are de-duplicated by
id. The doorbell check sits in the watcher's single hold gate (`coord_wake_hold_reason`), so
every wake path that announces inbox items is covered; `llm-start.sh` adds the brief at
delivery. State lives in `.swarm/`: `cminder-wake-cursor`, `cminder-wake-decisions.jsonl`
(briefs pass the same credential filter as outgoing events, `scripts/_cminder-scrub.sh`),
`cminder-wake-poll`, `cminder-wake-gate-state`, `cminder-wake-ringing` (items a doorbell is
delivering) and `cminder-wake-done` (items already rung for or skipped). Items move from
ringing to done only after the doorbell was delivered (`llm-start.sh` calls
`cminder-wake-gate.sh commit` on rc 0); a failed or deferred delivery leaves them pending, so
the next ring still carries the WAKE.

A live claude or agy coordinator is gated at the doorbell. `COORD_MODE=split` is gated too
(issue #1112), at the work-run launch instead of the doorbell (`coord_split_gate` in
`coordinator-watch.sh`, called by `coord_split_tick` once a run is due): `wait` holds the run
(the periodic split tick re-checks; the timeout fallback still applies), `record` runs
`cminder-wake-gate.sh skip` and stamps `work-run/last-start` so the same items are not new on
the next tick (they stay in the inbox for the next run), and `ring` starts
`coord-work-run.sh` with the WAKE brief appended to the run prompt. `coord-work-run.sh`
calls `cminder-wake-gate.sh commit` only after a run that finished ok, so a failed run's
items are rung for again (the watcher's usual retry). A dry run never calls `ring`. With another
`COORDINATOR_CMD` (codex, gemini) or `COORDINATOR_HEADLESS=1` outside split mode, nothing would
ever commit the items, so the gate stays off and the doorbell rings as before.

Not gated: the coordinator's own inbox waiter and Stop hook rings (`COORD_INBOX_WAITER`),
and a wake already handed to the dirty-composer retry (it is not held a second
time).

Tests: `tests/test-cminder-wake-gate.sh` (curl is stubbed; no network), `tests/test-split-wake-gate.sh` (split mode).

## Forum visibility and ownership (issue #1055)

Forums a swarm creates through the API belong to the account that owns the API key (for
example a POWER_USER service account), and they start PRIVATE. The operator can read them
because corpusminder lets an ADMIN see every forum; that rule is tracked in
seanoc5/corpusminder-spring#2919. Until it merges, an admin who is not a member sees the
forum list instead of the forum. Do not work around it by adding the operator as a member
of each forum: the product rule is that admins see everything, and the fix belongs there.
Only `needs-you.sh add` files items in a forum; a hand-written `.swarm/needs-you.md` never
reaches it (`needs-you.sh check` exits 3 and the coordinator hook says so).

## Redeploys: each coordinator restarts its own app (issue #1169)

corpusminder never runs a restart; it only carries the operator's answer. The
coordinator on minti9 does the work with `scripts/coord-deploy.sh`, which wraps the
host's `deploy-app.sh` (waits for healthy, rolls back by itself, one lock per app).

- **One app per swarm.** `SWARM_DEPLOY_APP` in `<project>/.swarm/.env` (fand-app swarm:
  `fand-app`). The script takes no app argument and refuses to run with the knob
  unset, so a swarm cannot restart another swarm's app. It also refuses inside a
  Docker container, so workers never deploy.
- **minti9 (dev): no ask.** `coord-deploy.sh run m` prints the deploy output and one
  `DEPLOY RESULT: verified | rolled-back | failed` line. `rolled-back` only when the
  deploy script prints a `==> rolling <app> on <host> back to ...` line, a later line
  starting `OK (http` (the rolled-back app answers its health check), and no "NOT roll"
  line anywhere. Everything else (a failed rollback, "NOT rolled back", unrecognised
  output) reports `failed`.
- **kdeyoga: operator approval.** `coord-deploy.sh suggest --commit SHA --result TEXT`
  files a decision item "Restart suggested: <app> on kdeyoga" whose check passes only
  while minti9 runs that commit and kdeyoga does not (it needs `SWARM_DEPLOY_STATUS_CMD`,
  called as `CMD <m|k> <app>`, printing the deployed commit). The operator answers it
  in the forum, from any network that reaches the forum. Only an Admin or Owner posting
  without an API key becomes an instruction (see "Answers back" above), arriving as a
  `*-cminder_answer-*` inbox file. `coord-deploy.sh run k --commit SHA40 --approval <that file>` (full 40-char SHA) checks the
  filename, that the file names an open "Restart suggested: <own app>" item for that exact commit, that the operator's reply is a plain yes, and that the
  approval was not used before (`.swarm/deploy-approvals-used`) and that `SWARM_DEPLOY_STATUS_CMD m <app>` reports exactly that commit on minti9, then deploys with `--commit=<SHA>` so the host builds the approved commit, not whatever it picks. A
  `cminder_info` file never counts. The coordinator then closes the item with the outcome.
- **Off-LAN desk (not automated here).** To make kdeyoga's corpusminder
  (`https://corpusminder.oconeco.com`, behind Cloudflare Access) one swarm's desk, set
  that swarm's `.swarm/.env` to `CMINDER_URL=http://kdeyoga:8081` plus the kdeyoga forum
  and workspace ids. All traffic is outbound from minti9. Open: whether minti9's
  corpusminder-personal keeps holding that swarm's items too; one source of truth is the
  intent.
- Prerequisite for the kdeyoga half: a dev-first gate in the host's deploy script
  (seanoc5/sysadmin#63, still open). Do not rely on the kdeyoga path until #63 lands; until
  then the operator's approval of that exact commit is the only gate.
