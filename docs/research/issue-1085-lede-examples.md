# Lede ranking: examples and what the first fix covers (issue #1085)

## Bottom line

The operator asked for 20-50 real examples of a reply whose first line answers
the context question instead of the one they will act on. A scan of the
operator-correction markers ("did you answer", "buried", "lede", "not
grokkable", "first line") in the newest 40 transcripts of seven coordinator
projects found 21 corrections. Exactly **one** is this failure (E1). The other 20 are a
different one: the reply was not understandable at all ("not grokkable"), which
the carry-over, label and lede-identifier lint rules already target. So the
20-50 corpus does not exist yet; this PR ships the first example, the rule edit
and one deterministic check, and leaves the corpus-building to follow-up.

## Examples

| ID | Operator asked | Reply opened with | Should have opened with |
|---|---|---|---|
| E1 (fand-etl, 2026-12-02) | Where to start the data load, and is there heavy analysis worth starting before leaving for an hour? | "Start with stage 1. John's numbers are loaded on both hosts ... Nine rule checks block that publish. Seven of the nine ... I've just started workers on the other two, so those run while you're out." | "I've started two workers; they run while you're out, on the test database only. Nothing else is worth starting, and you don't need to do anything before you leave." |

Operator's words on E1: "did you answer the 'anything we can/should start'
type question I posed above?", then "you sort of buried that at the end ...
it should be the first/most-important bit, not what looks like an
insignificant addon".

## What changed

- BLUF rule 1 (`prompts/coordinator.md`, `prompts/coordinator-shared.md`) now
  says line 1 answers the question the operator will act on, an action
  already taken is never a trailing clause, and several questions get one
  short lead line each.
- `lint-coordinator-reply.sh` rule `lede-action-trailing` flags E1's shape:
  first-person action verb ("I've just started ...") in the first paragraph
  but not in its first sentence. Warn-only in the Stop hook
  (`COORD_REPLY_LINT_ACTION=warn|block|off`).

## Not covered (follow-ups)

- Whether line 1 answers the *actionable* question is a judgment call; a regex
  sees only first-person action verbs. An LLM-judge check was suggested in the
  issue and is not built.
- "Each question gets its own lead line" is prompt text only; no check.
- Worker debriefs (`prompts/worker.md` Debrief schema) are untouched; the
  Bottom line there already leads with the outcome, and no worker example was found.
- Next step for the corpus: when the operator corrects a reply with "did you
  answer" or "buried", append the pair here. Re-measure after ~10.
