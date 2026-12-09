# fixsmith — Technical Specification

> Working name — rename freely. A source-agnostic incident-to-PR orchestrator: turns
> incidents (Sentry issues, ClickUp bug tickets — more sources via adapters) into
> reviewed, ready-to-merge pull requests, with a human always making the final call.
> Built on Claude Code headless mode. This document is the **source of truth**:
> when code and spec disagree, the spec wins or must be explicitly amended.

## 1. What it does

Given an **incident reference** — a Sentry issue short ID or a ClickUp bug-ticket
URL/ID — the pipeline:

1. **Investigates** the issue in an isolated `git worktree` (read-only research step)
   and produces a structured verdict: root cause, confidence, risk flags, fix plan.
2. **Gates** the verdict deterministically into three tiers: confident, small fixes
   proceed automatically; located but uncertain ones become a **suggested patch**
   (a labelled draft PR outside the review loop); the rest escalate to a human via
   a tracker ticket (§5 step 5).
3. **Executes** the happy path: creates **or binds** the tracker ticket (an incident
   that arrived as a ClickUp bug ticket reuses it), applies the fix, commits, pushes,
   opens a **draft** PR, requests a CodeRabbit review.
4. **Resolves review findings** in a bounded loop: fetch CodeRabbit comments → triage
   into lanes → fix actionable items → push → wait for re-review. Hard guards prevent
   infinite ping-pong.
5. **Reports**: renders an HTML report from the run-record (problem, root cause, fix,
   findings addressed) and attaches it to the ticket.
6. **Stops.** Merging is always a human decision. The pipeline never merges.

## 2. Design philosophy (non-negotiable)

These five principles resolve all design disputes in this codebase:

1. **Bash owns control flow; Claude owns judgment.** Loops, counters, gates, retries,
   polling and idempotency live in shell. Claude Code is invoked headless (`claude -p`)
   only for judgment steps (investigate / triage / fix / report) and must return
   machine-parseable JSON per the contracts in §6.
2. **Claude edits, bash commits.** No judgment step ever runs `git commit`, `git push`,
   `gh pr create`, or posts a comment. Every irreversible side effect happens in
   `pipeline.sh`, after a `jq`-verifiable condition.
3. **Conservative by default.** Draft PRs only. Never auto-merge. Code under a
   *hard-blocked* risk flag (`HARD_BLOCK_FLAGS`, default payments, migration,
   secrets) is never auto-fixed; the remaining flags are advisory and label the PR
   for careful review (§5 step 5). When any guard fires, escalate loudly — never
   fail silently.
4. **Resumable and idempotent.** All state is keyed by the incident key (§6.0) in
   `state/<KEY>/run.json`. Re-running any phase must not create duplicate tickets,
   branches, PRs, or comments.
5. **Minimal permissions per call.** Each `claude -p` invocation gets the narrowest
   `--allowedTools` set that can do its job (§8). `--dangerously-skip-permissions` is
   forbidden in core paths; a containerized CI profile may relax this, documented
   separately.

## 3. Deployment model

The tool lives in its **own repository, sibling to the target project**
(`PROJECT_PATH=../your-app`). Zero footprint in the target repo:

- Judgment prompts are versioned `.md` files in this repo (`prompts/`), resolved with
  `envsubst`, and piped to `claude -p`. They are **not** installed as skills into the
  target repo. (Users who prefer in-repo skills can copy them to
  `.claude/skills/<name>/SKILL.md` — the prompt text is compatible.)
- The risk-flag definitions are injected per call via `--append-system-prompt` from
  `config/risk-flags.md`, followed by this run's hard-block/advisory split
  (`risk_policy_text` in lib.sh), so prompts and the bash gate always agree and the
  policy is present regardless of the target repo's setup.
- Judgment calls run with the **worktree as cwd** (`(cd "$WT" && claude -p ...)`),
  so the target repo's own `CLAUDE.md` (if any) loads naturally and project
  conventions apply. `--bare` is never used (it would skip that discovery).
- Optionally, `install.sh` can copy `templates/settings.hooks.json` (a `PreToolUse`
  deny-hook for protected paths) into the target repo as a hard backstop.

External services are accessed via **REST + tokens, not MCP, in v1**: Sentry via
`SENTRY_AUTH_TOKEN`, ClickUp via `CLICKUP_TOKEN`, GitHub via authenticated `gh`.
Rationale: MCP OAuth is interactive and awkward for headless/CI runs; tokens in `.env`
make the OSS quickstart one step. Sentry MCP (Seer analysis etc.) is a v1.1 optional
enhancement.

## 4. Repository layout

```
sentry-autopilot/
├── bin/
│   ├── pipeline.sh            # entry point (see §5 subcommands)
│   └── lib.sh                 # helpers; sourcing must have zero side effects
├── prompts/
│   ├── investigate.md         # → verdict JSON (contract §6.1)
│   ├── triage_review.md       # → lanes JSON   (contract §6.2)
│   ├── resolve_finding.md     # applies edits; outputs {"changed": bool, "notes": ""}
│   └── write_report.md        # fills templates/report.html from run.json
├── adapters/source/
│   ├── sentry.sh              # issue + latest event by short ID → incident.json
│   ├── clickup.sh             # task + comments; extracts embedded Sentry links
│   └── slack.sh               # optional, scan only: links in a triage post
├── adapters/tracker/
│   ├── clickup.sh             # create_ticket / update_ticket / attach_file / link_pr / notify (curl)
│   ├── github_issues.sh       # optional alternative
│   └── none.sh                # log-only (default for demos)
├── config/
│   └── risk-flags.md          # stop list injected via --append-system-prompt
├── templates/
│   ├── report.html            # placeholder-based report template
│   └── settings.hooks.json    # optional PreToolUse backstop for target repo
├── profiles/
│   ├── generic.env            # TEST_CMD / LINT_CMD for arbitrary repos
│   └── laravel.env            # php artisan test, pint, phpstan
├── state/                     # gitignored: state/<KEY>/{run.json,incident.json,logs/}
├── test/                      # bats tests + test/bin/ PATH shims (fake claude/gh/curl)
├── .env.example
├── install.sh                 # dependency doctor + optional hooks install
├── SPEC.md  CLAUDE.md  README.md  CONTRIBUTING.md  CHANGELOG.md
└── LICENSE                    # MIT
```

## 5. Pipeline

### Subcommands

```
./bin/pipeline.sh run     <ref>   # A → wait → B → report (local convenience)
./bin/pipeline.sh phase-a <ref>   # sync part; exits after review is requested
./bin/pipeline.sh phase-b <ref>   # resumable: wait/triage/fix loop
                                  # (--no-wait: check for a review once; §12)
./bin/pipeline.sh report  <ref>   # render + deliver report
./bin/pipeline.sh status  <ref>   # print run.json summary
./bin/pipeline.sh scan            # v1.1: list matching Sentry issues
                                  # (SCAN_QUERY; works on at most
                                  # SCAN_MAX_PER_SWEEP of them, passing over
                                  # incidents that need nothing — §12)
                                  # → phase-a each; prints pending phase-b refs
                                  # SCAN_SOURCE=slack: links in a triage post
./bin/pipeline.sh tick            # scheduler pass: scan → phase-b --no-wait
                                  # → report (§12)
```

`<ref>` is a Sentry short ID (`PROJ-123`) or a ClickUp task URL/ID; the source is
auto-detected by shape (`--source sentry|clickup` overrides).

`phase-a` and `phase-b` are separated on purpose: CodeRabbit runs asynchronously in CI,
so `phase-b` must be startable later, manually or from a scheduler, keyed by state.

### Incident sources

The core is source-agnostic: a source adapter fetches raw material and writes a
normalized `state/<KEY>/incident.json` (contract §6.0), where
`KEY = "<source>-<external_id>"` (lowercased) is the global idempotency key — it names
the state dir, the branch suffix, the ticket tag, and the PR marker.

- `sentry`: short-ID lookup, then the latest event with the full stack trace.
- `clickup`: task + description + comments. If the text embeds Sentry links, the
  adapter also pulls those events via the sentry adapter — a bug ticket with a Sentry
  link yields the richest input (human context + trace). Human-written tickets without
  traces will naturally produce lower investigate confidence and more escalations —
  that is the gate working as intended. If a ticket lacks enough information to even
  locate the code, the verdict must say so (`auto_fixable = false`), and the
  escalation posts a clarifying question back to the ticket (reason
  `insufficient_info`).

### Phase A (synchronous)

1. **Idempotency check**: if `state/<KEY>/run.json` exists with status ≠ `escalated`,
   or branch `${BRANCH_PREFIX}<KEY>` / an open PR / a ticket tagged `<KEY>` already
   exists → exit 0 with a log line. (Ticket lookup goes through the tracker adapter.)
   The open-PR check is one read of the repo's open PRs (`gh_open_prs`), reused by
   step 4; when that read fails phase A dies (exit 1) before any state exists — a
   failed lookup is never read as "a PR is open". On a retry of an `escalated` run
   with no PR recorded, a leftover branch that has no commits beyond
   `origin/${BASE_BRANCH}` and its worktree are cleared first (the rejected diff
   is kept as `logs/previous-attempt.patch`); a branch that holds commits still
   stops the retry (§12).
   Because only `escalated` is re-enterable, every exit from the in-flight window
   below must land there: once step 1 passes and status becomes `phase_a`, phase A
   arms an EXIT trap that converts an abnormal exit (die/signal/kill) into a
   recorded escalation, preserving the original exit code. Ordinary guard failures
   already escalate. A run stranded at an in-flight status by a pre-trap crash is
   recovered with `pipeline.sh reset <ref>`, never by editing run.json (§2.4, §12).
2. **Fetch incident**: dispatch to the source adapter (see Incident sources) →
   `state/<KEY>/incident.json` (contract §6.0). (Implementer: verify Sentry short-ID
   lookup and ClickUp task/comment endpoint paths against current API docs.)
3. **Worktree**: `git -C $PROJECT_PATH worktree add -b ${BRANCH_PREFIX}<KEY> <WT>
   origin/${BASE_BRANCH}`.
4. **Investigate** (judgment): run `prompts/investigate.md` with cwd = worktree,
   read-only tools. Input: path to `incident.json` and to `open_prs.json`, the
   other runs whose fixsmith PR is still open (`rr_open_pr_runs`, filtered against
   step 1's open-PR list: key, status, title, root cause, files, PR). Output:
   verdict JSON → run.json.
4a. **Same root cause** (deterministic check of a judgment): when
   `verdict.duplicate_of` names a key from that open-PR list, record
   `run.json.duplicate_of = {key, pr}`, note the ticket, comment on that PR that it
   should also resolve this incident, clean up the worktree, set status
   `duplicate`, exit 0. A key not on the list is ignored with a warning.
   The link answers to the gate (step 5 is decided first): a verdict with
   `confidence < SUGGEST_THRESHOLD` is not linked, and an incident in the **fix**
   tier is not linked to a PR whose run is `suggested` or `escalated` — it
   continues to its own fix, and the two PRs are cross-referenced (a "Same root
   cause as" link in the new PR body, a comment on the older PR).
   `duplicate` is re-enterable by an explicit `phase-a` (step 1). `scan` follows
   the covering PR instead of `SCAN_RETRY_ESCALATED`: open or merged → still
   linked, skipped; closed without merging → investigated again; state unreadable
   → skipped with a warning. The covering PR is re-checked as open right before
   recording, since investigate takes minutes. On a retry of an `escalated` or
   `duplicate` run, step 1's tracker-tag check accepts the run's own recorded
   ticket instead of treating it as someone else's.
5. **Gate** (deterministic, in bash: `gate_decide`, recorded as `run.json.gate`).
   Risk flags split into *hard-blocked* (`HARD_BLOCK_FLAGS`) and *advisory* (the
   rest). Tiers, first match wins:
    - **escalate** — any hard-blocked flag is present.
    - **fix** — `auto_fixable and confidence >= CONF_THRESHOLD`.
    - **suggest** — `SUGGEST_MODE=pr`, `files` is non-empty (the code was located) and
      `confidence >= SUGGEST_THRESHOLD` (default 0.4).
    - **escalate** — everything else.

   Escalate → tracker ticket with the verdict, status `escalated`, cleanup worktree,
   exit. Fix and suggest → continue. Advisory flags never change the tier; they add a
   "Needs careful review" section to the PR body and the `REVIEW_LABEL` label.
   **Suggest** runs step 7's fix call with `kind: "suggestion"`; lint/test results are
   reported in the PR body instead of gating (no `VERIFY_CMD` pass), a no-op still
   escalates. Steps 8-9 run with a `[suggestion] ` title prefix and the
   `SUGGEST_LABEL` label; step 10 sets status `suggested` (terminal: no review
   request, phase B and `reset` leave it alone).
6. **Ensure ticket**: if the incident already lives in the configured tracker
   (`incident.source == TRACKER`, e.g. a ClickUp bug ticket with `TRACKER=clickup`),
   bind to it and post the verdict + fix plan as a comment; otherwise
   `tracker::create_ticket` with incident link + root cause + fix plan. Either way,
   `run.json.ticket` points at the canonical ticket. Created tickets are titled
   `${TICKET_TITLE_PREFIX}` + incident title (default prefix `[autopilot] `).
   `TICKET_WHEN=always` (default) ensures the ticket here and on the escalate and
   duplicate paths; `TICKET_WHEN=pr` creates (or reuses by tag) a ticket only right
   before step 9, after the push, so incidents that escalate or are linked as
   duplicates get none. Binding to the incident's own ticket ignores `TICKET_WHEN`.
7. **Fix** (judgment): `prompts/resolve_finding.md` with edit tools, input = verdict.
   Then bash runs `$LINT_CMD` and `$TEST_CMD` from the active profile; on failure →
   escalate (update ticket, status `escalated`, stop). If `VERIFY_CMD` is set (an
   optional second-opinion hook — e.g. a local Codex/CodeRabbit CLI pass), run it: on
   non-zero exit, feed its stdout **once** to `prompts/resolve_finding.md` for a
   corrective pass and re-run all checks; a second failure → escalate.
8. **Commit & push** (bash): conventional-commit message referencing `<KEY>`.
9. **Draft PR** (bash): `gh pr create --draft --base "$BASE_BRANCH"`; title =
   `${PR_TITLE_PREFIX}` + summary (e.g. `[Auto] Fix null guard in …`); body from a
   template: what broke (root cause), what was done (fix summary), incident + ticket
   links. Save PR number/URL to run.json.
   **9a. Ticket ↔ PR** (bash, best-effort — a tracker failure only warns):
   `tracker::link_pr` puts the PR URL at the top of the ticket's description; a
   ticket the incident arrived as gets a `Pull request: <url>` comment instead, so a
   human-written description is never rewritten. With `TICKET_NOTIFY=1`,
   `tracker::notify <id> "$TICKET_NOTIFY_TEXT"` then comments on the ticket,
   mentioning the group the adapter is configured with (ClickUp:
   `CLICKUP_NOTIFY_GROUP_ID`; see §12 for how the group is mentioned).
10. **Request review**: post `@coderabbitai review` as a PR comment — CodeRabbit skips
    auto-review for bot-authored PRs ("Bot user detected"), so the trigger is explicit
    and unconditional. Status → `awaiting_review`.
    In both the fix and suggest tiers, when `PR_REVIEWERS` is set, bash then (last,
    after the CodeRabbit trigger) requests a human review from each listed GitHub
    login or `org/team` (one REST `requested_reviewers` call per name, so one bad
    name cannot sink the rest; commas, spaces and line breaks all separate names). A
    failed request (the PR author, no repo access, a team outside `GITHUB_ORG`) only
    warns. Empty = no requests; a target repo's `CODEOWNERS` is the alternative, but
    GitHub requests code owners only once a draft is marked ready for review.

### Phase B (resumable, bounded loop)

```
round = run.json.rounds | length
while round < MAX_ROUNDS:
    wait_for_coderabbit(pr)              # poll; timeout → escalate("review timeout")
    lanes = triage(pr)                   # judgment → lanes JSON (§6.2)
    if lanes.escalate not empty:         # risk/security/heavy-lift findings
        escalate("review escalation")    # ticket note + stop; ack/fix others first is OK
    if lanes.fix_now is empty:
        reply to each lanes.ack item (bash, gh api, idempotent per fingerprint)
        post "@coderabbitai resolve"     # only now — it closes ALL threads
        break → status "reporting"
    digest = sha256(sorted fingerprints of fix_now)
    if digest == previous round digest:  escalate("oscillation")
    apply fixes (judgment, per fix_now item, in worktree)
    if git diff is empty:                escalate("no-op fix")
    run $LINT_CMD && $TEST_CMD           # fail → escalate("tests failed in round N")
    bash commits & pushes                # CodeRabbit re-reviews on push
    append round record to run.json
if round == MAX_ROUNDS: escalate("max rounds")
```

**`wait_for_coderabbit(pr)`**: poll `gh pr view --json reviews,comments` every
`POLL_INTERVAL_SEC`, up to `REVIEW_TIMEOUT_MIN`, for a `coderabbitai[bot]` review or
summary comment newer than the last pushed commit's timestamp. If a "Review skipped /
Bot user detected" message appears instead, post `@coderabbitai review` once and keep
polling.

**Triage data sources** (all three, merged by the triage prompt):
- REST inline review comments (`gh api repos/:o/:r/pulls/:n/comments`, filter
  `user.login == "coderabbitai[bot]"`) — carry type/severity badges, "Prompt for AI
  Agents" blocks, committable suggestions.
- GraphQL `reviewThreads` — only `isResolved == false` threads are in scope; this is
  the natural "what remains" key between rounds.
- The summary comment (`issues/:n/comments`) — "Actionable comments posted: N" plus
  the collapsed nitpick section.

**Lane policy**: security-flagged and risk-flag-touching findings are **never** fixed
automatically — always `escalate`, even at low severity. Nitpicks / low-value /
false-positive items go to `ack` with a short reasoned reply; the loop never chases
them with commits.

**Escalation** (single helper): update ticket with reason + run.json snapshot link,
set status `escalated`, post a PR comment `⚠ autopilot escalated: <reason>`, stop.
Escalation is a terminal, loud state — never silent.

### Report

Render `templates/report.html` by substituting placeholders from `run.json`
(problem, incident link, root cause, fix summary, per-round findings table, PR/ticket
links, cost). Deliver via `tracker::attach_file` + a PR comment with the summary.
Status → `done`.

## 6. JSON contracts

Contracts are law: any change requires updating this section and the bats fixtures in
the same commit. Judgment prompts must demand **JSON only, no prose, no code fences**.

### 6.0 incident (source adapters)

```json
{
  "source": "sentry|clickup",
  "external_id": "PROJ-4F2 | 86d3p8vyr",
  "key": "sentry-proj-4f2",
  "url": "https://…",
  "title": "",
  "description": "prose and/or event message",
  "stack_traces": [],
  "links": {"sentry": [], "other": []}
}
```
`key` = lowercase `"<source>-<external_id>"` — the global idempotency key.

### 6.1 verdict (investigate)

```json
{
  "incident_key": "sentry-proj-4f2",
  "pr_title": "Guard cart.total against an empty cart",
  "root_cause": "1–3 sentences",
  "confidence": 0.0,
  "auto_fixable": true,
  "files": ["relative/path.php"],
  "risk_flags": [],
  "fix_plan": "imperative steps, minimal diff",
  "duplicate_of": ""
}
```
`duplicate_of` is the key of another run whose open fixsmith PR fixes the same
defect (from the open-PR list investigate is given, §5 step 4a), or `""`.

`risk_flags` values: `auth`, `payments`, `migration`, `secrets`, `external_api`.

`pr_title` is the subject line for the commit and the draft PR: one line,
imperative, ≤72 chars, no trailing period, describing the *fix* rather than the
error text. It is authored here because investigate is the only step that has
both the incident and the root cause, and it must be a purpose-built field: the
title was previously salvaged from the resolve step's free-text `.notes` and
truncated with `cut -c1-72`, which shipped PR titles ending mid-word (§12).
Bash still sanitises defensively (first line, hard cap) — a bound the model is
asked to respect is not a bound the model is guaranteed to respect.

### 6.2 lanes (triage_review)

```json
{
  "fix_now":  [{"fingerprint": "path:line:sha1(body)", "path": "", "line": 0,
    "severity": "critical|major|minor", "fix_prompt": "from 'Prompt for AI Agents'"}],
  "ack":      [{"fingerprint": "", "comment_id": 0, "reply": "reasoned decline/ack"}],
  "escalate": [{"fingerprint": "", "reason": "security | risk_flag:<name> | heavy_lift"}]
}
```

### 6.3 run-record (`state/<ID>/run.json`)

```json
{
  "incident": {"source": "", "external_id": "", "key": "", "url": ""},
  "status": "phase_a|awaiting_review|resolving|reporting|done|escalated|suggested|duplicate",
  "verdict": {}, "ticket": {"id": "", "url": "", "title": ""}, "pr": {"number": 0, "url": ""},
  "rounds": [{"n": 1, "digest": "sha256", "fixed": 0, "acked": 0, "commit": ""}],
  "escalation": null,
  "gate": null,
  "duplicate_of": null,
  "report": {"path": "", "delivered": false},
  "budget": {"usd_spent": 0.0, "calls": 0}
}
```

`escalation` is `null` until a guard fires; afterwards it is
`{"reason": "", "at": "<ISO-8601 UTC>"}` (see §12).

`gate` is `null` until step 5 runs; afterwards it is
`{"tier": "fix|suggest|escalate", "reason": "", "blocked_flags": [], "advisory_flags": []}`.

Optional `notify.slack` (absent until first set) holds the notice id the run
was last announced with in the Slack triage thread (`escalated:<at>`,
`pr:<url>`, `suggested:<url>`, `duplicate:<url>`, `done:<url>`); a scan posts a card only when the id changes.
Each announced run is one Block Kit card of five blocks:

```
header   <incident id> — <incident title>        (plain text, 150 chars max)
divider
section  *<Source>:* <link to the incident>
         *<Tracker>:* <link to the ticket>       (line omitted when TRACKER=none)
         *GitHub PR:* <owner/repo#n link>        (the covering PR for a duplicate)
divider
section  <emoji> *<Status>* — <detail>
```

A link the run does not have is shown as `—`. `<Source>` and `<Tracker>` are
the display names of `incident.source` and `TRACKER`. Status is one of
Skipped (the escalation reason), Duplicate, Suggested patch (the gate reason),
Draft PR opened (advisory flags, if any) or Review finished. The title comes
from `incident.json`; `ticket.title` may be absent in run records written
before it existed (the link then reads "ticket"). A message carries at most
10 cards (Slack's 50-block limit); more go out as further replies, and each
message's `text` is a plain one-line-per-incident fallback.

### 6.4 report narrative (write_report)

```json
{
  "problem": "1-3 sentences: the user-visible impact, plain language",
  "fix_summary": "what changed and why it resolves the root cause",
  "review_summary": "how the review went (rounds, fixes, acks), or a no-rounds note"
}
```

The narrative trio is the only judgment output of the report step; every other
report field (links, cost, per-round table, root cause) is rendered
deterministically by bash from run.json (see §12). Values are plain text —
the renderer HTML-escapes them.

## 7. The `cc()` wrapper (lib.sh)

Single choke point for all judgment calls:

```
cc <allowed_tools> <max_turns> <prompt_file> [VAR=value ...]
```

- Resolves `${PLACEHOLDERS}` in the prompt file via `envsubst` (explicit var list).
- Runs `(cd "$WT" && timeout "$CALL_TIMEOUT" claude -p "$prompt" \
    --output-format json --allowedTools "$tools" --max-turns "$turns" \
    [--max-budget-usd "$BUDGET_USD_PER_CALL"] --model "$MODEL" \
    --append-system-prompt "$(cat config/risk-flags.md)")`.
- Budget rails are opt-in: `BUDGET_USD_PER_CALL=0` omits `--max-budget-usd`
  entirely, and `BUDGET_USD_PER_RUN=0` disables the per-run abort. Both must
  still be *set* (an explicit choice), and `.total_cost_usd` accounting into
  run.json happens regardless. `claude`'s cost figures are notional
  API-equivalent cost; under subscription auth they do not track real spend, so
  capping on them stops runs that cost nothing. Set caps only on API-key auth.
- Retries transient failures 3× with 30/60/90 s backoff (network/API errors only —
  not `is_error` results, and not a parseable envelope whose `.subtype` is a
  terminal limit breach — `error_max_turns`, `error_max_budget_usd` — which exits
  non-zero but reproduces exactly on retry: account its cost and `die`).
- Passes `--json-schema "$CC_JSON_SCHEMA"` when the caller sets it, constraining
  `.result` at the source. Prompts demanding JSON-only are a request the model can
  decline (observed: prose + a ```json fence, rejected by the `jq` gate *after* the
  call was billed). The schema checks shape; `CC_CONTRACT_JQ` remains the authority
  on semantic rules and still runs on every result. Schemas live beside their jq
  gates as `contract_schema_*` in lib.sh.
- Logs context sizing around each call: a pre-flight estimate of the prompt +
  appended system prompt (a floor — `claude -p` cannot report assembled context
  before a call, and the harness baseline of system prompt, tool schemas and any
  worktree `CLAUDE.md` dominates it), and the envelope's real `.usage` after.
- Parses the envelope: fail hard on `.is_error == true`; accumulate `.total_cost_usd`
  into run.json budget; abort the run when `budget.usd_spent > BUDGET_USD_PER_RUN`
  (unless that cap is 0); echo `.result` (which itself must parse as JSON per
  contract — validate with `jq -e`).

## 8. Safety model

Per-call tool scoping (prefix rules use a significant space before `*`):

| Call            | allowedTools                                   | max-turns |
|-----------------|------------------------------------------------|-----------|
| investigate     | `Read,Grep,Glob`                               | 20        |
| triage_review   | `Read,Bash(gh api *),Bash(gh pr view *)`       | 10        |
| resolve_finding | `Read,Grep,Glob,Edit,Write`                    | 20        |
| write_report    | `Read,Write`                                   | 8         |

Plus: per-call `--max-budget-usd` and `timeout`; per-run budget cap; `DRY_RUN=1` mode
where all side-effect helpers (git push, gh mutations, tracker curl) log instead of
executing — the full happy path must be exercisable in DRY_RUN. The optional
`PreToolUse` hook denies Edit/Write on `PROTECTED_PATHS` globs (billing, migrations,
auth) independently of model judgment.

## 9. Configuration (`.env.example`)

```
GITHUB_ORG= GITHUB_REPO= PROJECT_PATH=../your-app
SENTRY_ORG= SENTRY_PROJECT= SENTRY_AUTH_TOKEN=
TRACKER=none                # clickup | github | none
CLICKUP_TOKEN= CLICKUP_LIST_ID=
CLICKUP_ASSIGNEES=          # numeric user ids assigned to created tickets
CLICKUP_SPRINT_FOLDER_ID=   # create tickets in the folder's current sprint (needs CLICKUP_TEAM_ID)
TICKET_TAGS=                # extra tags on created tickets, comma-separated
TICKET_WHEN=always          # always | pr (ticket only for incidents that get a PR)
TICKET_TITLE_PREFIX="[autopilot] "
TICKET_NOTIFY=0  TICKET_NOTIFY_TEXT="Please review/approve"   # group ping on the ticket
CLICKUP_TEAM_ID= CLICKUP_NOTIFY_GROUP_ID=   # workspace id + user-group id to mention
PROFILE=profiles/generic.env
BASE_BRANCH=main  BRANCH_PREFIX=fix/  PR_TITLE_PREFIX=
VERIFY_CMD=                 # optional second-opinion hook (local reviewer CLI)
CONF_THRESHOLD=0.8  MAX_ROUNDS=3
HARD_BLOCK_FLAGS="payments migration secrets"   # rest of the §6.1 flags are advisory
SUGGEST_MODE=pr  SUGGEST_THRESHOLD=0.4          # suggestion tier (off = strict gate)
REVIEW_LABEL=fixsmith:careful-review  SUGGEST_LABEL=fixsmith:suggestion   # empty = no label
PR_REVIEWERS=               # logins and/or org/team, comma-separated; empty = none
SCAN_SOURCE=sentry  SCAN_QUERY="is:unresolved"  SCAN_MAX_PER_SWEEP=5   # scan (v1.1)
SCAN_LIST_LIMIT=100         # refs listed per sweep; the cap above bounds the ones worked on
SCAN_RETRY_ESCALATED=0
SLACK_BOT_TOKEN= SLACK_TRIAGE_CHANNEL= SLACK_TRIAGE_LOOKBACK_HOURS=24   # optional
SLACK_TRIAGE_MATCH= SLACK_TRIAGE_STOP_AT= SLACK_TRIAGE_REPLY=0
REVIEW_TIMEOUT_MIN=30  POLL_INTERVAL_SEC=60  CALL_TIMEOUT=15m
BUDGET_USD_PER_CALL=0     BUDGET_USD_PER_RUN=0     MODEL=sonnet   # 0 = no cap; see §7
PROTECTED_PATHS="app/Billing/** database/migrations/** app/Auth/**"
DRY_RUN=0
```

## 10. Dependencies & portability

`bash ≥ 4`, `git`, `jq`, `curl`, `gh` (authenticated), `envsubst` (gettext),
`claude` (Claude Code CLI, authenticated). Linux/macOS/WSL2; native Windows is
unsupported — Windows users run under WSL2. `install.sh` doctor-checks all of the
above and prints fix hints.

## 11. Non-goals (v1)

Auto-merge (never, any version). ~~Issue discovery/scan mode~~ (shipped as the
v1.1 `scan` subcommand, §5). Parallel issue processing (worktrees make it cheap
later; out of scope now). Multi-repo orchestration. Fixing anything under a hard-blocked
risk flag. MCP integrations (v1.1, optional). Incident sources beyond Sentry and ClickUp
(e.g. GitHub issues as input — v1.1).

## 12. Open questions

Append entries here instead of silently deviating from the spec. Format:
`- [date] question — chosen conservative interpretation`.

- [2026-07-14] §6.3 did not specify the shape of a non-null `escalation` —
  chose `{"reason": "", "at": "<ISO-8601 UTC>"}` and amended §6.3 accordingly;
  the run-record path goes into the ticket-note text, not the contract.
- [2026-07-14] §7 "retries transient failures 3× with 30/60/90 s backoff" is
  ambiguous between 3 total attempts and 3 retries — chose 1 initial attempt +
  up to 3 retries (max 4 invocations), sleeping 30/60/90 s before each retry.
  Delays are overridable via `CC_RETRY_DELAYS` so the test suite stays fast.
- [2026-07-14] §7 "abort the run" on a per-run budget breach does not name the
  mechanism — chose the loud path per §2.3: `escalate("budget cap exceeded…")`,
  which records the reason in run.json, notes ticket/PR when they exist, and
  exits 2 (controlled escalation), distinct from `die`'s exit 1 (crash).
- [2026-07-16] §2.4 promises "Resumable and idempotent", but §5 step 1 achieved
  idempotency by refusing to re-enter any status except `escalated` — so a run
  that died abnormally (die/signal/kill) between step 1 and step 10 was stranded
  at `phase_a` forever: phase-a skips it, phase-b rejects it, report dies on it,
  and no subcommand could reach it. Observed live: 10 of 13 runs stranded, one
  after spending $0.66, all still tallied as `ok` by the sweep. Ordinary guard
  failures were never affected — they route through `escalate`, which step 1
  re-enters. Chose to make crashes converge on `escalated` via an EXIT trap in
  phase A rather than add an in-flight/stale status: a new status would need a
  liveness rule (PID? lease? mtime?) to distinguish "running" from "died", and
  every consumer would have to learn it. The trap preserves the original exit
  code, so a crash still reports as `failed` to `scan` rather than being laundered
  into a clean escalation. Added `pipeline.sh reset <ref>` for records stranded
  before the trap existed; it refuses `done`/`awaiting_review` (which have a
  correct next step) and never deletes state.
- [2026-07-16] §8 set investigate's max-turns at 12, which produced
  `error_max_turns` against a ~19k-file target repo — the call cannot finish
  locating a root cause in 12 turns of Read/Grep/Glob. Raised to 20, matching
  resolve_finding. This is a ceiling for a pathological case, not a target; the
  observed successful run used fewer. Revisit if turns become the binding limit
  again rather than a backstop.
- [2026-07-16] §6 contracts were enforced only by a post-hoc `jq` gate, so a
  model that replied with prose + a fenced JSON block burned a full paid call
  before failing (observed on investigate at $0.66). Added `--json-schema` via
  `CC_JSON_SCHEMA` as structural enforcement. Chose to keep the jq gate rather
  than replace it: a JSON Schema cannot express our semantic rules, and the two
  now have to be updated together — recorded here as a known duplication cost,
  accepted because dropping either weakens the contract.
- [2026-07-16] §7 mandated `--max-budget-usd` unconditionally, which killed real
  runs under subscription auth (`error_max_budget_usd` on investigate at the
  $0.50 default). `claude` derives that figure from token usage as notional
  API-equivalent cost — on a subscription it is not money and capping on it is
  meaningless. Chose to make both caps opt-in via an explicit `0` rather than to
  auto-detect the auth mode: detection would be a guess about the user's billing,
  and silently dropping a spend rail for an API-key user is the worse failure.
  Both vars stay required so the choice is explicit; cost accounting is unchanged.
- [2026-07-14] Ref shapes (§5) are underspecified at the edges: Sentry issue
  URLs are rejected as refs (short IDs only, so one issue can't produce two
  keys and defeat idempotency), and ClickUp custom task IDs (`BUG-123`) are
  indistinguishable from Sentry short IDs — auto-detection prefers sentry and
  `--source clickup` is required for those; the ClickUp `custom_task_ids`/
  `team_id` API parameters stay unimplemented in v1.
- [2026-07-14] §5 doesn't say what happens when Sentry enrichment of a ClickUp
  ticket fails (stale link, missing SENTRY_* config) — chose best-effort:
  WARN and continue without traces rather than failing the fetch; the
  investigate gate then handles the reduced confidence as designed.
- [2026-07-14] Phase A step 5 says "cleanup worktree" on a gate fail, while
  CLAUDE.md forbids deleting branches — read the latter as protecting shared/
  remote branches. Without removing the run's own just-created branch, the
  step-1 branch check would permanently block the escalated-retry path that
  step 1 explicitly allows. Chosen middle ground: `wt_cleanup` deletes the
  branch only while its tip still equals `origin/$BASE_BRANCH` (zero unique
  commits); any branch with commits is never deleted.
- [2026-07-14] §5 defines the no-op-fix guard only in the Phase B loop — also
  applied it to Phase A step 7 (empty worktree diff after the resolve step →
  `escalate("no-op fix in phase A")`), since committing nothing would fail
  anyway; a loud escalation beats a confusing git error.
- [2026-07-14] §5 step 9's PR "summary" source is unspecified — chose the
  first line of the resolve step's `notes` (what was actually done), falling
  back to the incident title, truncated to 72 chars; used for both the
  conventional-commit subject and the PR title.
- [2026-07-14] §6.2 fingerprints could be read as model-produced — chose
  bash-owned: the pipeline computes fingerprints while collecting findings
  and the triage prompt copies them verbatim, so the oscillation digest never
  depends on the model reproducing a hash.
- [2026-07-14] §5 "ack replies idempotent per fingerprint" names no
  mechanism — chose an HTML marker (`<!-- fixsmith:ack:<fingerprint> -->`)
  appended to each reply; a reply is skipped when any existing PR comment
  already contains its marker.
- [2026-07-14] §5's escalate lane says "ack/fix others first is OK" — chose
  the conservative reading: escalate immediately, without fixing or acking
  the other lanes first, so no further commits land after a security/risk
  finding is on the table.
- [2026-07-14] The Report section defined no output contract for
  `write_report` — added §6.4: a minimal narrative trio (problem,
  fix_summary, review_summary). All other report content is substituted
  deterministically by bash from run.json, keeping the judgment surface (and
  the golden-file test) small.
- [2026-07-15] v1.1 `scan` added by explicit amendment (previously a §11
  non-goal). Decisions: (a) it uses the project-scoped issues endpoint
  (`GET /projects/{org}/{project}/issues/`) although docs mark it deprecated —
  the org-scoped replacement filters by numeric project id while our config
  carries slugs; revisit if Sentry removes it. (b) Each ref runs phase-a in a
  child process because phase-a exits on idempotent skips/escalations.
  (c) Escalations are controlled outcomes and never fail a sweep; hard
  failures continue the sweep but the sweep exits 1. (d) Phase B is
  deliberately NOT swept: `wait_for_coderabbit` blocks up to
  REVIEW_TIMEOUT_MIN and escalates quiet PRs, so sweeping it would
  mass-escalate slow reviews — scan prints pending phase-b refs instead and
  leaves the timing to the scheduler.
- [2026-12-01] The 2026-07-14 ref-shape entry rejected every Sentry URL, but the
  daily Sentry triage posts that feed this pipeline link issues as
  `…sentry.io/issues/<SHORT-ID>`, so a link pasted from a post failed at
  `src_detect`. The concern behind the rule was two keys for one issue; a URL
  whose `/issues/` segment *is* the short ID cannot produce one. Chose to accept
  short-ID URLs (reduced to the short ID before keying and before the adapter
  call) and keep rejecting numeric-id URLs.
- [2026-12-01] §5 `wait_for_coderabbit` counted any `coderabbitai` comment newer
  than the last commit as review arrival. CodeRabbit acknowledges our own
  `@coderabbitai review` request immediately ("Actions performed — Review
  triggered") and posts a "review in progress" placeholder, so triage could run
  before any finding existed and close the loop as clean. Chose to exclude
  command acks, in-progress placeholders and rate-limit notices from the arrival
  check, matched by CodeRabbit's own notice markers and only on issue comments:
  a submitted review always counts, so a finding that quotes one of those
  phrases cannot hide it. A review that never lands still ends in the
  review-timeout escalation.
- [2026-12-01] §5 triage data sources: the REST inline-comment list includes
  comments whose review thread is already resolved, so round N re-presented
  findings fixed in round N-1 and invited a no-op fix or a false oscillation.
  Chose to drop inline comments that root a resolved thread (by `databaseId`),
  keeping the three sources otherwise unchanged; when the thread query returns
  nothing, no inline comment is dropped.
- [2026-12-01] §7 says `cc` echoes `.result`. With `--json-schema`, `claude -p`
  returns the schema-validated object in `.structured_output`; `.result` is the
  final text (identical JSON on CLI 2.1.x, but not what the schema constrains).
  Chose to prefer `.structured_output` when it is an object and fall back to
  `.result`, so schema-less calls are unchanged.
- [2026-12-01] `src_detect` recognised a Sentry short ID only as
  `<slug>-<suffix>` with no hyphen inside the slug, but Sentry derives the
  prefix from the project slug, which may contain hyphens
  (`WEB-PRODUCTION-5DT`). Every ID from such a project therefore failed
  auto-detection and needed `--source sentry`. Widened the shape to allow
  hyphens in the prefix; the last hyphen still separates the suffix.
  The same short-ID link form is now accepted by the sentry adapter (resolved
  through the short-ID lookup) and recognised when the clickup adapter scans a
  ticket for Sentry links to enrich.
- [2026-12-01] Scheduled operation (a Claude app scheduled task, cron) runs
  each tick as one short-lived process, but §5's `wait_for_coderabbit` blocks
  for up to `REVIEW_TIMEOUT_MIN` inside a single call — longer than a scheduled
  session's command limit. Added `phase-b --no-wait`: check once, and when no
  review has landed before the deadline, log and exit 0 with the status left
  re-enterable. In that mode the deadline is measured from the last pushed
  commit, not process start, so a quiet PR still escalates on the first tick
  past it. The skip-notice retrigger is likewise derived from the PR (a
  `@coderabbitai review` comment after the notice) rather than a process flag,
  so ticks don't repeat it. Blocking mode is unchanged.
- [2026-12-01] Overlapping scheduled runs could put two processes on one key
  (worktree, branch, run.json). §2.4 idempotency checks are not atomic, so added
  a per-key lock `state/<KEY>/.lock` (mkdir — atomic on Linux/macOS, where
  flock(1) is missing — holding the PID) around phase-a/phase-b/report/reset/
  run. A held lock is a clean skip (exit 0); a lock whose PID is dead is taken
  over with a WARN. The lock is the one thing under `state/` the pipeline
  removes: it is coordination, not run history.
- [2026-12-01] Teams that already rank incidents in a daily Slack post wanted
  the pipeline to work from that ranking rather than a Sentry query. Added an
  optional `slack` scan source. Chosen shape, to stay org-agnostic and keep
  judgment out of discovery: it is discovery-only (refs, never incident.json),
  it harvests links rather than parsing any post format — Sentry short-ID
  issue URLs and ClickUp task URLs, deduped, in post order — and every
  org-specific choice (channel, which post, where to stop reading) is a
  `SLACK_TRIAGE_*` setting. Numeric-id Sentry links are skipped for the same
  two-keys reason as refs. REST + token, not MCP, per §3. It is not an
  incident source, so §6.0 and §11's source list are unchanged.
- [2026-12-01] A recurring sweep re-entered every `escalated` run on every
  tick (§5 step 1 allows it), paying for an investigate call that most likely
  fails the gate the same way — and a triage post lists the same open incidents
  daily. Chose to have `scan` skip escalated runs unless
  `SCAN_RETRY_ESCALATED=1`; an explicit `phase-a <ref>` still retries, so §5's
  re-entry rule holds for humans. Skips are counted in the sweep summary.
- [2026-12-01] Added `tick` so a scheduler needs one command and no judgment
  (§2.1): scan, then `phase-b --no-wait` for runs awaiting or in review, then
  `report` for runs in `reporting`, each in a child process so one exit never
  ends the pass; exit 1 only when a child crashed. Runs with no PR recorded
  (a DRY_RUN phase A) are skipped rather than failed.
- [2026-12-01] Review of the Slack/URL work: (a) source detection now reads
  the URL *host* (`app.clickup.com`, `sentry.io`/`*.sentry.io`), so a look-alike
  in a path or query string can't switch the source; (b) a Sentry link that
  names an organization (`<org>.sentry.io`, `/organizations/<org>/`) other
  than `SENTRY_ORG` is refused, since a short ID is unique only within its
  org; (c) the run lock treats a PID-less lock younger than a minute as held
  (its owner may be between mkdir and writing the PID) rather than stale.
- [2026-12-01] Field report from a macOS scheduled task: (a) schedulers start
  with a PATH that omits Homebrew, so `env bash` picked bash 3.2 and
  `timeout`/`gtimeout` was missing; `pipeline.sh` now prepends existing
  Homebrew bin directories (only when absent) and re-execs under bash ≥ 4, or
  dies with an install hint. (b) The CLI exits non-zero on `is_error`
  envelopes whose subtype is `success`; §7 already says `is_error` is not
  retried, so `cc` now stops on them, except API conditions that clear on
  their own (429, 5xx, overload, network), which stay on the retry path.
- [2026-12-01] Optional triage-thread replies (`SLACK_TRIAGE_REPLY=1`): after a
  Slack sweep, `scan` posts one `chat.postMessage` reply under the triage post
  listing new outcomes for the post's incidents (PR opened, skipped with the
  escalation reason, review finished). Deduplicated via `run.json`
  `notify.slack` (§6.3), recorded only after a successful post and never under
  DRY_RUN. A failed post warns and is retried by the next sweep; it never
  fails the sweep. Outcomes reached by phase-b/report later in the same tick
  are announced by the next sweep that still sees the post.
- [2026-12-09] Triage-thread replies were one inline line per incident and
  hard to read with a dozen incidents. Each incident is now a Block Kit card
  (§6.3): title, divider, labelled incident/ticket/PR links, divider, status.
  `adapters/source/slack.sh --reply` takes the blocks as an optional third
  argument and keeps stdin as the fallback text. Notice ids are unchanged, so
  already-announced runs are not announced again. Replies over 10 cards are
  split into several messages, each marked announced only after it posts.
- [2026-12-02] Field report: on a real triage feed the §5 step-5 gate passed
  almost nothing. Every verdict was `auto_fixable: false`, and most carried
  auth/external_api flags; each condition vetoed alone, so lowering
  `CONF_THRESHOLD` changed nothing. Cause of the `auto_fixable` collapse: the
  stop list told the model flagged areas were "off-limits for automated fixes",
  so it folded flags into fixability. Amended §2.3 and step 5 (owner-approved):
  (a) flags split into hard-blocked (`HARD_BLOCK_FLAGS`, default payments,
  migration, secrets) and advisory; advisory flags label the PR instead of
  vetoing; (b) a `suggest` tier between fix and escalate opens a labelled draft
  PR with a suggested patch and stops (status `suggested`); (c) investigate now
  judges `auto_fixable` on the fix alone and treats small code-side fixes to
  third-party failures (retry/backoff, throttling, graceful handling) as
  fixable. Triage lanes escalate `risk_flag:<name>` only for hard-blocked flags.
  `SUGGEST_MODE=off` plus `HARD_BLOCK_FLAGS` listing all five flags restores the
  previous gate exactly. Kept conservative: hard-blocked flags still veto
  everything, code that was not located never becomes a suggestion, and a
  suggestion never enters the automated review loop.
- [2026-12-03] Field report: one sweep opened three identical `[suggestion]`
  PRs and two PRs for one relation bug. Each was a different Sentry group
  (one triage item often lists several groups with one root cause), so every
  per-key idempotency check in step 1 passed correctly. Added step 4a:
  investigate receives the open fixsmith PRs and names a `duplicate_of`; bash
  only accepts a key from that list, links the incident to that PR and opens
  nothing (status `duplicate`). Chose judgment (same defect) over a file-overlap
  rule, which would merge unrelated bugs in one large file. Phase B now checks
  the PR state first: a PR a human closed is recorded as an escalation and the
  loop stops; a merged one is marked `done`. That is the cleanup path for the
  existing duplicates: close them on GitHub, and the next tick stops their runs.
- [2026-12-04] Audit of the gate/dedup/reviewer changes. (a) `SCAN_MAX_PER_SWEEP`
  capped the *list*, so with the recommended cap of 1–2 the same already-handled
  incidents headed every sweep and nothing behind them was reached. The cap now
  bounds the incidents a sweep works on (phase-a children); the adapter lists up
  to `SCAN_LIST_LIMIT` (100) and refs whose run record needs nothing are passed
  over, counted as "already handled". (b) An escalation after the fix step
  (failed lint/test/verify, a no-op fix) left the worktree and an empty branch,
  and step 1's branch check then refused every retry while `reset` and the docs
  said `escalated` was re-enterable. A retry now clears a commit-less leftover
  branch and its worktree; a branch with commits is still never deleted, so a
  run that crashed between commit and PR needs a human. (c) A failed
  `gh pr list` in step 1 read as "an open PR exists" and exited 0, so an expired
  gh login produced clean-looking sweeps that did nothing; it now dies before
  any state is written. (d) `duplicate` was permanent: `scan` now follows the
  covering PR (closed unmerged → investigate again) and no longer re-investigates
  linked duplicates under `SCAN_RETRY_ESCALATED=1`, which re-commented on the PR
  every sweep. A merged PR is taken as covering the incident; if the incident
  recurs, an explicit `phase-a` retries it. (e) The duplicate link bypassed the
  gate: it now needs `confidence >= SUGGEST_THRESHOLD`, and a fix-tier incident
  is not parked behind a suggestion or an escalated run's PR. This can leave two
  PRs for one cause on purpose — one vouched for, one not — cross-referenced.
  (f) `rr_open_pr_runs` made one `gh pr list` per past run on every incident and
  read a failed call as "not open"; it now filters against step 1's single read.
- [2026-12-07] Tickets linked to PRs, ticket lines in the Slack thread, group
  ping. (a) The tracker interface grew `tracker::link_pr` and `tracker::notify`;
  both return non-zero instead of dying, because they run after the PR exists
  and must not strand the run. (b) ClickUp's comment API documents mentions of
  single users only (`{"type": "tag", "user": {"id": n}}`); no format for a
  user-group mention is documented, and plain `@handle` text notifies nobody.
  Chose the documented path: read the group's members (`GET /group`) and mention
  each one, rather than ship an undocumented payload. The comment therefore
  shows the members' names, not one `@group` chip. (c) "Create a ticket when a
  PR is created" conflicts with step 5/6, which ticket every investigated
  incident — kept that as the default and added `TICKET_WHEN=pr`. (d) The Slack
  line drops the PR link only when the tracker returned a ticket URL, so
  `TRACKER=none` setups keep the PR lines; escalated and duplicate lines are
  unchanged.
- [2026-12-07] Tags, assignees, current sprint. `tracker::create_ticket` keeps
  its three arguments; the ClickUp adapter reads `TICKET_TAGS`,
  `CLICKUP_ASSIGNEES` and `CLICKUP_SPRINT_FOLDER_ID` itself, so nothing
  ClickUp-shaped reaches the core. ClickUp has no "current sprint" endpoint: a
  sprint is a list in a folder, so the adapter picks the list whose
  `start_date..due_date` spans now (the latest-started if several) and falls
  back to `CLICKUP_LIST_ID` when none does or the folder cannot be read. Because
  tickets then live in a different list every sprint, `tracker::find_by_tag`
  (the idempotency gate) also searches the whole folder through the workspace
  task filter, which needs `CLICKUP_TEAM_ID`.
- [2026-12-07] `TICKET_WHEN=pr` creates the ticket after the push, where a
  die would leave a committed branch that step 1 never retries. Chose: a
  failed ticket creation at that stage only warns and the PR opens without a
  ticket (PR body says `Ticket: none`, Slack keeps the PR line).
- [2026-12-07] `tracker::find_by_tag` conflated "no ticket" with "could not
  look" (both exit 1), so a failed lookup could end in a second ticket for one
  incident. It now exits 2 on a lookup error, and the core goes through
  `ticket_find_by_tag`, which dies on it: phase A stops before writing state,
  and at the `TICKET_WHEN=pr` stage the PR opens without a ticket.
