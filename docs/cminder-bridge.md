# Corpusminder backend for needs-you items (issue #801)

Opt-in. A swarm with the default `NEEDS_YOU_BACKEND=file` behaves exactly as
before and never contacts corpusminder.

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

- `scripts/score-wake-report.sh <file>` prints JSON: five equal pass/fail checks
  (bottom-line-first, one-do-now, lettered-lists, full-urls, no-back-references) built on
  the #811 reply checks (`docs/checks.md`), plus `score` 0-100. Offline and repeatable.
- `scripts/compare-wake-reports.sh --shadow-dir DIR [--claude-dir DIR] [--since 7] [--json]`
  pairs reports by trigger name across the two directories and prints per-pair scores,
  the average and the shadow's recorded `cost_usd` (from `<trigger>.meta.json`). The
  shadow's reports are read from a directory; fetching them from the forum waits on
  corpusminder-spring #2221's endpoint.

Tests: `tests/test-wake-report-score.sh` (fixtures in `tests/fixtures/wake-report/`).

Tests: `tests/test-cminder-backend.sh` (curl is stubbed; no network).

## Forum visibility and ownership (issue #1055)

Forums a swarm creates through the API belong to the account that owns the API key (for
example a POWER_USER service account), and they start PRIVATE. The operator can read them
because corpusminder lets an ADMIN see every forum; that rule is tracked in
seanoc5/corpusminder-spring#2919. Until it merges, an admin who is not a member sees the
forum list instead of the forum. Do not work around it by adding the operator as a member
of each forum: the product rule is that admins see everything, and the fix belongs there.
Only `needs-you.sh add` files items in a forum; a hand-written `.swarm/needs-you.md` never
reaches it (`needs-you.sh check` exits 3 and the coordinator hook says so).
