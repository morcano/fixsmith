# Kickoff prompt for Claude Code

Usage: drop the four starter files (SPEC.md, CLAUDE.md, IMPLEMENTATION_PLAN.md, this
file) into an empty git repo, run `claude` in its root, and paste everything below the
line as the first message. **Start a fresh session for each phase.**

---

You are building **fixsmith** in this repository.

Read, in this order, before writing any code:
1. `SPEC.md` — architecture and JSON contracts. It is the source of truth.
2. `CLAUDE.md` — engineering conventions for this repo.
3. `IMPLEMENTATION_PLAN.md` — the phased plan with acceptance criteria.

Your task: execute **only the first phase that still has unchecked items** in
IMPLEMENTATION_PLAN.md, then stop.

Rules:
- Before coding, output a short plan: the files you will create or modify in this
  phase. Then proceed without waiting.
- Follow the phase's acceptance criteria literally. Run `shellcheck` on all shell
  files and `bats test/` and iterate until both are green.
- Tick the phase's checkboxes in IMPLEMENTATION_PLAN.md as you complete items.
- If the spec is ambiguous or appears wrong, do not silently deviate: append an entry
  to `SPEC.md §12 Open questions` and take the most conservative interpretation.
- Contracts are law: if you touch a JSON contract, update SPEC §6, the prompt file,
  the jq validation, and the bats fixtures in the same commit.
- Commit in small conventional-commit increments as you go.
- Do not start the next phase.

Finish with: a summary of what was built, how to verify it manually in one or two
commands, and any Open-questions entries you added.
