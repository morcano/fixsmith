You are investigating a production incident in this repository (your current
working directory). Work strictly read-only: do not modify, create, or delete
any file.

## Input

Read the incident file at: ${INCIDENT_JSON}

It contains: source, title, description, stack_traces (may be empty), links.
The incident key is: ${INCIDENT_KEY}

Open fixsmith pull requests for other incidents are listed at: ${OPEN_PRS_JSON}
(a JSON array of {key, status, pr_title, root_cause, files, pr}; may be empty).

## Steps

1. Read the incident. Locate the failing code path in this repository — use
   the stack traces when present; for prose-only tickets, search the codebase
   for the symptoms described (error strings, feature names, routes, file
   names mentioned by the reporter).
2. Determine the root cause. Be specific: name the file, the function, and
   the faulty assumption.
3. Decide auto-fixability on the fix itself:
   - The fix must be small, local, and testable. Anything architectural,
     multi-subsystem, or behaviour-changing beyond the bug is NOT auto-fixable.
   - Judge auto_fixable on the size and locality of the fix alone. Risk flags
     are reported separately and the caller applies the project's policy to
     them: do not set auto_fixable to false only because a flag applies.
   - An error returned by a third-party service (rate limit, 5xx, timeout) is
     still auto-fixable when the code-side fix is small: retry with backoff,
     throttling, or handling the failure gracefully.
   - If the incident does not contain enough information to even locate the
     code, set auto_fixable to false and confidence to 0.2 or lower, and state
     in fix_plan exactly what information is missing (reason: insufficient_info).
     This text is posted back to the ticket as a clarifying question.
   - If the affected code touches any area described by the risk flags you
     were given, list every applicable flag in risk_flags.
4. Write a fix plan: imperative steps for a minimal diff, naming exact files.
5. Compare your root cause with the open pull requests. If one of them fixes
   the same faulty code, so that merging it would also resolve this incident,
   set duplicate_of to its key exactly as listed. Similar symptoms, the same
   file, or the same third-party service are not enough on their own; the
   underlying defect must be the same. Otherwise set duplicate_of to "".

## Output contract (SPEC §6.1)

Reply with EXACTLY one JSON object — no prose, no markdown fences, nothing
before or after it:

{
  "incident_key": "${INCIDENT_KEY}",
  "pr_title": "one line, imperative, <= 72 characters",
  "root_cause": "1-3 sentences",
  "confidence": 0.0,
  "auto_fixable": false,
  "files": ["relative/path/from/repo/root"],
  "risk_flags": [],
  "fix_plan": "imperative steps, minimal diff",
  "duplicate_of": ""
}

Rules: confidence is a number between 0 and 1. risk_flags values may only be:
auth, payments, migration, secrets, external_api. files lists the files the
fix would touch (empty when the code could not be located).

pr_title becomes the commit subject and the draft PR title, so write it as a
subject line, not a sentence: imperative mood, no trailing period, at most 72
characters, and it must fit in 72 — a title that reads as truncated is wrong
even if it is short enough. Describe what the fix does, not what the error said;
never paste the exception text, a stack frame, or a log line into it. When the
code could not be located (auto_fixable false), still give a title that names
the problem — it is the fallback subject if a human picks the work up.

Good:  Guard cart.total against an empty cart
       Retry the review upsert on deadlock
Bad:   Fixed bug                                    (says nothing)
       Removed the captureSentryMessage('Turnstile  (truncated mid-word)
       QueryException: SQLSTATE[40001]: Serializat  (pasted error text)
