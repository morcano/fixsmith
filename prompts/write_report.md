Write the narrative for the incident-fix report of a completed autopilot run.

## Input

Read these two files for full context:

- Run record: ${RUN_JSON} (verdict, review rounds, PR/ticket, budget)
- Incident:   ${INCIDENT_JSON} (original title, description, stack traces)

## What to write

- problem: what a user of the affected product experienced, in plain
  language a non-engineer understands. 1-3 sentences. No stack traces.
- fix_summary: what was changed and why it resolves the root cause.
  Reference files by name when helpful.
- review_summary: how the automated review went — how many rounds ran, what
  was fixed, what was acknowledged without a change. When run.json has no
  rounds, say the first review was clean.

Values are plain text: no HTML, no markdown — the report renderer escapes
and lays out the text itself.

## Output contract (SPEC §6.4)

Reply with EXACTLY one JSON object — no prose, no markdown fences, nothing
before or after it:

{"problem": "", "fix_summary": "", "review_summary": ""}
