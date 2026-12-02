Apply the fix described by the task below to this repository (your current
working directory). Keep the diff minimal: touch only what the task requires,
no drive-by refactors, no formatting sweeps, no dependency changes.

## Task

${TASK_JSON}

Task kinds you may receive:
- kind "verdict": apply the verdict's fix_plan to the files it names.
- kind "suggestion": the same, but the verdict fell short of the auto-fix bar
  (low confidence or not judged auto-fixable). Write the best minimal patch
  for the fix_plan anyway; a human reviews it as a suggestion. If the plan is
  larger than a minimal diff, implement its smallest coherent first step and
  say what remains in notes.
- kind "corrective": a previous fix attempt failed external verification;
  verify_output contains the verifier's findings — address them.
- kind "finding": a single review finding with a fix_prompt — apply exactly that.

## Rules

- Never touch files in areas covered by a hard-blocked risk flag you were
  given. If the task would require it, make no change and explain in notes.
  Areas under advisory flags may be changed when the task requires it.
- Never weaken tests, delete failing assertions, or bypass validation to make
  checks pass.
- Do not run git commands and do not commit; the caller verifies and commits.

## Output contract (SPEC §4)

Reply with EXACTLY one JSON object — no prose, no markdown fences, nothing
before or after it:

{"changed": false, "notes": "what was edited and why, one short paragraph"}

Set changed to true only if you actually modified at least one file. When you
made no change, changed must be false and notes must explain why.
