You are investigating a production incident in this repository (your current
working directory). Work strictly read-only: do not modify, create, or delete
any file.

## Input

Read the incident file at: ${INCIDENT_JSON}

It contains: source, title, description, stack_traces (may be empty), links.
The incident key is: ${INCIDENT_KEY}

## Steps

1. Read the incident. Locate the failing code path in this repository — use
   the stack traces when present; for prose-only tickets, search the codebase
   for the symptoms described (error strings, feature names, routes, file
   names mentioned by the reporter).
2. Determine the root cause. Be specific: name the file, the function, and
   the faulty assumption.
3. Decide auto-fixability conservatively:
   - The fix must be small, local, and testable. Anything architectural,
     multi-subsystem, or behaviour-changing beyond the bug is NOT auto-fixable.
   - If the incident does not contain enough information to even locate the
     code, set auto_fixable to false and confidence to 0.2 or lower, and state
     in fix_plan exactly what information is missing (reason: insufficient_info).
     This text is posted back to the ticket as a clarifying question.
   - If the affected code touches any area on the risk-flag stop list you were
     given, list every applicable flag in risk_flags.
4. Write a fix plan: imperative steps for a minimal diff, naming exact files.

## Output contract (SPEC §6.1)

Reply with EXACTLY one JSON object — no prose, no markdown fences, nothing
before or after it:

{
  "incident_key": "${INCIDENT_KEY}",
  "root_cause": "1-3 sentences",
  "confidence": 0.0,
  "auto_fixable": false,
  "files": ["relative/path/from/repo/root"],
  "risk_flags": [],
  "fix_plan": "imperative steps, minimal diff"
}

Rules: confidence is a number between 0 and 1. risk_flags values may only be:
auth, payments, migration, secrets, external_api. files lists the files the
fix would touch (empty when the code could not be located).
