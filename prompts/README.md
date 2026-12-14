# Prompts

*This doc is read by a human contributor browsing `prompts/` who needs to
find the right file.*

System and skill prompts used by the llm-swarm-runner agents.

| File | Purpose |
|---|---|
| [`coordinator.md`](coordinator.md) | Resident coordinator wrapper (composed with `coordinator-ops.md` + `coordinator-shared.md` by `scripts/render-coordinator-prompt.sh resident`) |
| [`coordinator-ops.md`](coordinator-ops.md) | Canonical operational rules shared by resident and work-run coordinators |
| [`coordinator-work.md`](coordinator-work.md) | Split-mode non-interactive work-run wrapper (`render-coordinator-prompt.sh work`) |
| [`coordinator-chat.md`](coordinator-chat.md) | Split-mode operator conversation wrapper (`render-coordinator-prompt.sh chat`) |
| [`coordinator-shared.md`](coordinator-shared.md) | Shared reporting/communication rules appended to every coordinator mode |
| [`refs.md`](refs.md) | Sandbox reference-docs index |
| [`skill-refactor-trim-focus.md`](skill-refactor-trim-focus.md) | Skill prompt for refactoring (trim & focus) |
| [`skill-self-review.md`](skill-self-review.md) | Adversarial self-review skill — workers invoke on 🟡/🔴 PRs before readying (`WORKER_SELF_REVIEW`) |
| [`skill-self-review-followup.md`](skill-self-review-followup.md) | Appended to the self-review prompt on later rounds: BLOCK only for an unresolved prior BLOCK or a new BLOCK in the new commits (issue #611; `SELF_REVIEW_CONVERGE=0` disables) |
| [`worker.md`](worker.md) | Default system prompt for worker agents (`scripts/worker-listener.sh`) |
| [`worker-bare.md`](worker-bare.md) | Compact worker prompt (`WORKER_PROMPT_FILE=worker-bare.md`) |
