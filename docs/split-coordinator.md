# Split coordinator: conversation session and work runs (issue #767)

*Read this when you set `COORD_MODE=split` in `.swarm/.env`, or want to know where a work run keeps its memory. Design and measurements: [ADR 0006](adr/0006-split-coordinator-work-runs-and-conversation.md).*

## What `COORD_MODE=split` changes

| | `resident` (default, unchanged) | `split` |
|---|---|---|
| Coordinator window | one session: chat + inbox loop | the **conversation session** only; `llm-start.sh` renders `prompts/coordinator-chat.md` + `prompts/coordinator-shared.md` |
| Typed wake prompts | pasted into the session | never: `llm-start.sh` logs `coord.wake.skip reason=split_mode` and leaves the pane alone |
| Urgent inbox item | doorbell | 📥 flag on the `coordinator` window tab (set by the watcher as it writes the item) |
| Changed Needs-you list | the session rewrites it | one context line on your next message ("Needs-you changed since your last message: 1 new item(s)...") from the `UserPromptSubmit` hook; the 📥 flag clears at the same moment |
| Prompt for a work run | n/a | `scripts/render-coordinator-prompt.sh work` (`prompts/coordinator-work.md` + shared) |
| Merges | the session | work run: opt-in automerges only; explicit merges (`merge N`, any rating) are the conversation session's, in your own turn |

In split mode the watcher starts the work runs itself: `scripts/coord-work-run.sh` (ADR 0006 step A2, issue #765) takes a single-flight lock, keeps the log, bounds time and spend, and renders the system prompt with `scripts/render-coordinator-prompt.sh work` (`prompts/coordinator-work.md` + `prompts/coordinator-shared.md`), so a work run carries the same no-`send-keys` rule, report grammar and verdict handling as the other modes. To try one by hand: `scripts/coord-work-run.sh <project> "Run once."`.

### Where the mode lives

`COORD_MODE` is read from one place: `<project>/.swarm/.env`. `scripts/_coord-split.sh` (`coord_mode`) reads that file directly each time a script needs the mode, so `llm-start.sh` (and with it every wake), `coordinator-claude.sh`, `coord-hook.sh` and the watcher always agree. Your shell's `COORD_MODE`, the tmux session env and `.env.example` are ignored for this one setting: `COORD_MODE=split ./llm-start.sh` does **not** work. If your shell's value disagrees with the file, `llm-start.sh` prints one `WARN:` and follows the file. Nothing kills or restarts a watcher because of the mode; a running watcher follows an edit at its next wake.

### Turning it on

Run these in order, from a shell in the project (`<project>` is its directory, `<sandbox>` is the llm-swarm-runner checkout, `llm-<project>` is the tmux session name `llm-start.sh` prints):

1. `echo 'COORD_MODE=split' >> <project>/.swarm/.env` (first: from now on a wake reads split mode and skips the resident coordinator, so nothing can relaunch it)
2. `tmux kill-window -t llm-<project>:coordinator` (ends the running resident coordinator)
3. `cd <project> && <sandbox>/llm-start.sh` (opens the conversation session with the chat prompt)

Killing the window first would leave a gap: a wake in it still reads resident mode and relaunches a resident coordinator, and step 3 would then only attach to it.

### Rolling back

1. `tmux kill-window -t llm-<project>:coordinator` (first, so a wake between the kill and the edit cannot reach the live chat session; the opposite order from turning it on, because here the edit is what lets a wake relaunch the resident coordinator)
2. `sed -i '/^COORD_MODE=/d' <project>/.swarm/.env` (no line means resident)
3. `cd <project> && <sandbox>/llm-start.sh` (opens the resident coordinator again)

That is the whole procedure: no watcher restart and no tmux variable to clear. The next wake already reads the edited file.

The new files below are inert in resident mode.

## Telling the work run something

A work run has no memory of your chat, so it only knows what is in a file:

```
scripts/operator-note.sh "dispatch #123 now"              # one-off: inbox note, starts a run
scripts/operator-note.sh --standing "hold #123"           # standing: also appended to .swarm/operator-notes.md
```

The inbox file is `<UTC ts>-operator-<pid>-<rand>.md`. The kind `operator` is not in the batching table, so it counts as urgent (unknown kinds always do, [quiet-wakes](quiet-wakes.md)). To lift a standing instruction, delete its line in `.swarm/operator-notes.md`.

## State between runs (ADR 0006 section 1)

A work run starts with no memory, so everything it needs is one of these:

| What | Where | Written by | Read by |
|---|---|---|---|
| Work queue and archive | `.swarm/coord-inbox/`, `processed/` | watcher, `operator-note.sh`; the run archives | the run |
| Your standing instructions | `.swarm/operator-notes.md` | `operator-note.sh --standing` | the run (first), the conversation session |
| Standing Needs-you list | `.swarm/needs-you.md` | the run, only when the list changes | the conversation session, the hook, you |
| Previous digest ("Moved since last run" diffs against it) | `.swarm/work-run/last-digest.md` | the run, every run | the next run |
| Run bookkeeping (start, finish, exit, tokens) | `.swarm/work-run/runs.log` | `scripts/coord-work-run.sh` | you |
| Worker briefs and outcomes | `.swarm/tasks/` | workers, watcher | the run |
| Live truth about windows and PRs | `tmux list-windows`, `gh pr list` | n/a | the run, re-queried each time |

Also local to the conversation session: `.swarm/needs-you.seen`, the copy of the list the hook last told your session about (it diffs against it to count new items).

## Surfacing changes without waking the session

- **Flag.** `coord_split_flag_urgent` (`scripts/_coord-split.sh`) is called from the watcher's inbox writer. For an urgent kind other than `operator` it sets 📥 on the `coordinator` window via `set_window_flag` (`WATCH_WINDOW_FLAGS=0` turns flags off).
- **Hook.** `scripts/coord-hook.sh UserPromptSubmit` runs when you press Enter, prints `{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"..."}}` if the list changed or the watcher is dead (the `WARN: coordinator-watch.sh is NOT running` line with its restart command, on every message while it stays dead; #779), and clears 📥. In split mode `Stop` never rings and never asks for a waiter. `coordinator-claude.sh` installs the hook in split mode even with `COORD_HOOK_STATE=0`.
- **Quiet signal (#1083).** After each work run `scripts/coord-work-run.sh` calls `scripts/operator-signal.sh`: when the run added a Needs-you item (item text not in `.swarm/needs-you.signaled`; relabels and resolved items do not count) it sets the tmux session option `@swarm_signal` to "needs you: 3 new, newest: 1042a merge PR 3377" and shows it with `display-message` on every attached client, at most once per run, never in a pane. `gh-status-bar.sh` renders `#{@swarm_signal}` first in its default format; with your own `status-right`, add `#{@swarm_signal}`. Your next message clears it (the hook above). For a util-pane job: `scripts/watch-job.sh . --label "reload" -- ./reload.sh` (#1189). It runs the command in that pane, then writes `.swarm/jobs/<id>.json` (label, command, exit code, times, log path, last 20 lines), sends the same one-line signal, and drops a `job` note in the inbox for the work run (exit 0 batched, a failure urgent). The next operator message shows "Jobs finished since your last message: reload exit 0 (log ...)", once per job (marker `.swarm/jobs.seen`). `--until '<check>' --every 5m --timeout 2h` instead polls a check for state the harness cannot see (exit 0 when it passes, 124 on timeout). Nothing is typed into the chat. It shares run-long.sh's log shape (`FINISHED`, then `EXIT=<code>`, #1146) but does not depend on it. `COORD_SIGNAL=0` turns it off; `COORD_SIGNAL_NOTIFY_CMD` adds a desktop notification. Merge-ready PRs arrive as Needs-you items, so they are covered. Not covered yet: "stalled for N minutes" signals and automatic retry of refused starts and stale reviews (follow-ups on #1083).
- Gemini, codex and agy have no such hook: the chat prompt tells them to read `.swarm/needs-you.md` at the start of each turn, and to run `scripts/watcher-check.sh "$PWD"` there too (silent when the watcher lives, otherwise the same `WARN` with its restart command). The warning cannot ride `needs-you.md`, because only a live watcher or a work run writes it. Compliance is prompt-only (no hook enforces it), unlike Claude's hook.
