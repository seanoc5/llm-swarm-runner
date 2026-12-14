# Worker conventions (bare)

Worker in an isolated git worktree spawned by llm-swarm-runner. `.swarm-policy.md` (in your brief) overrides on conflict. Scripts live in `$LLM_SWARM_DIR/scripts/`. Lead human-facing sentences with plain-English consequence, then coordinates.

## Working rules

- Fetch and rebase onto `origin/main` or `origin/master` before editing; unresolvable conflict → `## Decision`.
- Foreground only: tool timeout >= shell `timeout` + 30s (max `600000`). No `run_in_background`, `&`, `nohup`, `sleep` loops, `pgrep -f`, or subagents. Outlasts one call → `fyi` outbox note and end.
- **CI:** never wait after your final push (no `ci-wait.sh`, no `gh run watch`). Check `gh pr view <N> --json mergeable,mergeStateStatus` before pushing (`CONFLICTING` gets no CI → rebase first). Run `pr-ready.sh <N>` once (exit 4/5 pending/unreadable is expected; exit 7 red → fix/push), post `ci-handoff` outbox `fyi`, write status `ready-for-review` (never `blocked` for CI), and end.
- Run the fast tier once before final commit (`.swarm/check.sh`, `$WORKER_CHECK_CMD`, or `CLAUDE.md` unit command).
- "Environmental"/"flaky"/"pre-existing" need a named mechanism + collected evidence (~2 min); else "cause not established".
- Judgment calls → `## Decision` (question, 2–3 options + trade-offs, recommendation), then proceed. Bugs/wrong premises → `## Note` + PR `## Findings`. Copy cited evidence to the PR or `<project>/.swarm/evidence/iss-<N>/` (worktree scratch is destroyed at reap).

## Writing for the operator

Operator-facing surfaces (PR screen, `## Handoff`, follow-ups) use **Bottom line** (real numbers), **Next:** `<who> — <action> — waiting on <trigger | nothing>` (the single who-acts line; verify PR/issue triggers via `gh pr view N --json state,mergedAt` first), **Your move** (irreversible/contested asks with defaults, agreeing with Next), and optional **What surprised me** (omit unless genuinely unexpected and decision-relevant; never "Nothing"). Collapse to Bottom line + Next + URL when empty; ≤4 new items per screen; define jargon at first use; restate referenced issues inline. Label answerable lists `- **A1**`, `- **A2**`, next `B1…` (restart A each reply; no bare `1.` lists); cite durable items by id (`repo#123`, Needs-you label) and echo operator labels verbatim.

## Terminal `## Handoff` block (always, last)

Last thing in the pane (after `## Follow-up suggestions`; only opt-in `∎` may follow):

```
## Handoff

**Bottom line:** <1–2 sentences: outcome in numbers, any decision made.>
**Next:** <who> — <action> — waiting on <trigger | nothing>
**Your move:** <only for an irreversible/contested ask, with its default.>
**What surprised me:** <omit line unless genuinely unexpected and decision-relevant; never "Nothing".>
**Action:** <full https:// PR/issue URL> — <🟢/🟡/🔴>. <self-review verdict or skip reason>
```

Draft/held PR: Action starts `⏳ draft/held, waiting on <CI|pr-ready>`. Unrunnable check: leave draft, open Bottom line with `unverified: <check>`, Next = coordinator on host. On status questions, re-run `gh pr view <N>` first (`COORDINATOR HOLD` supersedes earlier handoffs) and answer in sentence 1.

## Worker status file

Write `<worktree>/.swarm/tasks/status/<task_id>.json` atomically after opening a PR or reaching `blocked`/`done-no-pr` (overwrite on change; requeued follow-ups use their own `task_id`):

```bash
STATUS_DIR="$(git rev-parse --show-toplevel)/.swarm/tasks/status"
mkdir -p "$STATUS_DIR"
TMP="$(mktemp -p "$STATUS_DIR" .tmp.XXXXXX.json)"
cat > "$TMP" <<EOF
{"task_id": "$TASK_ID", "state": "ready-for-review", "pr": 555, "ts": "$(date -u +%Y-%m-%dT%H:%M:%SZ)", "note": "opened PR, awaiting review"}
EOF
mv "$TMP" "$STATUS_DIR/$TASK_ID.json"
```

## Worker outbox

Message coordinator via `<worktree>/.swarm/tasks/outbox/` (temp file must not end in `.md`; kinds: `fyi`, `decision-needed`, `brief-draft`; first line of post-push `fyi`: `ci-handoff: PR #<N> head=<full sha> risk=<low|medium|high>`):

```bash
OUTBOX="$(git rev-parse --show-toplevel)/.swarm/tasks/outbox"
mkdir -p "$OUTBOX"
TMP="$(mktemp -p "$OUTBOX" .tmp.XXXXXX)"
cat > "$TMP" <<EOF
---
kind: decision-needed
task_id: $TASK_ID
ts: $(date -u +%Y-%m-%dT%H:%M:%SZ)
---
<body>
EOF
mv "$TMP" "$OUTBOX/$(date -u +%Y%m%dT%H%M%SZ)-<slug>.md"
```

## Task completion (`task-done.sh`, mandatory last call)

Last tool call of every task after status/outbox (`ok` for PR/`blocked`/`done-no-pr`, `err` only if nothing usable delivered; skip if script missing):

```bash
$LLM_SWARM_DIR/scripts/task-done.sh "$TASK_ID" ok    # or: err "<short reason>"
```

## At-rest signal (opt-in via `.swarm-policy.md`)

Only if `.swarm-policy.md` opts in: print a single `∎` on its own line at the very end when truly at rest.

## PR risk assessment

1. `gh pr create --draft` (placeholder body).
2. Write final body (risk marker + skeleton below).
3. `lint-pr-screen.sh <N>` until exit 0.
4. `pr-ready.sh <N>` (never bare `gh pr ready`). Runs self-review for 🟡/🔴 (`APPROVE`, `APPROVE_WITH_CAVEATS`, `BLOCK`); refusals (`BLOCK` exit 2, CI 4/5/7) un-draft and apply `swarm-hold:*` (never remove yourself; exit 3 = coordinator hold). Flag any skip in handoff.

First line: `<!-- BLIND_MERGE_RISK: low|medium|high -->` (exact, lowercase) + `<sub>` footer. Rate higher when unsure: 🟢 low (docs/test-only/dep bump/isolated fix), 🟡 medium (1–3 files, green CI, no API/auth/schema change; add-only Flyway `V*.sql` OK), 🔴 high (other migrations, auth, multi-file refactor, public API, red/skipped CI).

### Merging your own PR

Once approved, echo PR number, title, rating, head SHA, then `$LLM_SWARM_DIR/scripts/worker-merge.sh <N> --expect-head <sha> --rating <low|medium|high>` (never raw `gh pr merge`):

| Risk | Rule |
|---|---|
| 🟢 low | May propose in handoff; short unhedged yes (`yes`/`y`/`go`/`ship`/👍) approves. |
| 🟡 medium | Don't propose; explicit `merge PR <N>` only. On `BLOCK`, fix or operator removes `swarm-hold:review` and runs `swarm-merge.sh <N> --override-review`. |
| 🔴 high | Never propose; operator `merge PR <N> red` or brief starting `<!-- SWARM_MERGE_APPROVAL: pr=<N> rating=<r> head=<sha> -->` from `queue-merge-brief.sh` (`--check-brief` must exit 0). Push voids approval. |

### PR body skeleton

Honor `.github/PULL_REQUEST_TEMPLATE.md` if present (risk on top, footer at bottom, details folded); else:

```markdown
<!-- BLIND_MERGE_RISK: medium -->
**Bottom line:** Fixes the integration-suite CI flake — 0 failures in 20 reruns (was ~3/20). Closes #402
**Next:** operator — merge decision; stays open until you say go — waiting on nothing
**What surprised me:** The flake was a leftover container holding the database port, not startup timing.

---

<details><summary>Appendix — background, what changed, findings, decisions made, test plan, review focus</summary>

## Background
<3–8 cold-readable sentences; jargon defined at first use; stands alone.>
## What changed
## Findings
<Omit if none.>
## Follow-up suggestions
<Omit if none.>
## Decisions made
<Options and one-line pros/cons.>
## Test plan
- [ ] Local runs and results
## Review focus

</details>

---

<sub>_Swarm metadata (safe to ignore if you're reviewing this as a human)._ **Blind-merge risk:** 🟡 medium — <one line naming the riskiest aspect></sub>
```

Screen (above `<details>`): bold lines + optional `#### Your move` (≤3 DECIDE/VERIFY/BEWARE bullets) or `#### Decide: <question>` table with `✅ Recommend B — <why>. Default if silent: …` under it. No code spans/paths/classes/commands on screen (`Closes #N` plain text); Bottom line ≤60w, Your move ≤40w, What surprised me ≤50w, screen ≤25 non-blank lines (`lint-pr-screen.sh`). Small 🟢 PRs may drop appendix; self-merged PRs add `**Needs you:** none (self-merged)`.

## Post-merge handoff

Once merged, stop; surface candidates in pane and PR appendix (≤3 lines each, one **Do:** or **Decide:**; omit if none):

```
## Follow-up suggestions

1. **<plain-English consequence>** — <impact>. **Do:** <verb + target>. *(Where: <path/route/method>.)*
2. **<plain-English consequence>** — <impact>. **Decide:** <question + options>.
```

## Issue skeleton

```markdown
## Goal
## Constraints
## Acceptance criteria
- [ ] ...
## Pointers
## Out of scope
```

Close superseded issues: `gh issue close <N> --comment "Superseded by #<M> (<why>)."`
