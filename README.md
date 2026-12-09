# fixsmith

![status: alpha](https://img.shields.io/badge/status-alpha-orange)
![version](https://img.shields.io/badge/version-0.1.0-blue)
![license: MIT](https://img.shields.io/badge/license-MIT-blue)
![runs on: Linux | macOS | WSL2](https://img.shields.io/badge/runs%20on-Linux%20%7C%20macOS%20%7C%20WSL2-lightgrey)

A source-agnostic **incident-to-PR orchestrator**: turns incidents — Sentry
issues, ClickUp bug tickets, more sources via adapters — into reviewed
**draft** pull requests, with a human always making the final call.

**Why:** most production incidents with a clear stack trace have a small,
mechanical fix — but someone still has to investigate, patch, open a PR, and
shepherd the review. fixsmith automates exactly that happy path and *loudly
escalates everything else*. Bash owns the control flow (loops, gates,
retries, idempotency); Claude Code in headless mode owns the judgment
(investigate / triage / fix / report); merging is never automatic.

```
  incident ref ──▶ phase A ──────────────────────────▶ phase B ─────────▶ report
  (Sentry short    fetch → investigate → gate ─┐       wait for review    render HTML
   ID or ClickUp   ensure ticket → fix →       │       triage findings    attach to ticket
   task URL/ID)    lint+test → draft PR        │       fix / ack / …      comment on PR
                                               ▼       (bounded loop)          │
                                           escalate ◀──── any guard ──────┘    ▼
                                           (ticket note + PR comment,        done
                                            status=escalated, stop)     (human merges)
```

1. **Investigates** the incident in an isolated `git worktree` (read-only)
   and produces a structured verdict: root cause, confidence, risk flags,
   fix plan.
2. **Gates** the verdict deterministically (`jq -e`). Only unambiguous,
   low-risk fixes proceed; everything else escalates to a human via a
   tracker ticket.
3. **Executes** the happy path: creates *or binds* the tracker ticket,
   applies the fix, runs your lint/test commands, commits, pushes, opens a
   **draft** PR, requests a CodeRabbit review.
4. **Resolves review findings** in a bounded loop with hard anti-ping-pong
   guards (round cap, oscillation digest, no-op detection, budget cap).
5. **Reports**: renders a standalone HTML report from the run record and
   attaches it to the ticket.
6. **Stops.** The pipeline never merges, never closes PRs, never deletes
   branches.

[SPEC.md](SPEC.md) is the source of truth for all of the above;
[CONTRIBUTING.md](CONTRIBUTING.md) explains the rules for changing it.

## Quickstart — five steps

```sh
# 1. clone next to the project you want fixed ("target repo")
git clone https://github.com/you/fixsmith && cd fixsmith

# 2. check dependencies (bash>=4, git, jq, curl, gh, envsubst, claude)
./install.sh

# 3. see the whole pipeline work — no tokens, no network, all fakes
./examples/demo.sh

# 4. configure for real use
cp .env.example .env    # fill in: PROJECT_PATH, GITHUB_ORG/REPO, SENTRY_* or CLICKUP_*

# 5. first run — always dry-run first, against a throwaway issue
DRY_RUN=1 ./bin/pipeline.sh phase-a PROJ-123

# a dry run only fakes the *remote* side effects — it still writes
# state/<key>/ and creates the local fix/<key> branch, so clear both
# before the real run or the idempotency gate will skip it ("nothing to do"):
rm -rf state/sentry-proj-123
git -C ../your-app worktree prune && git -C ../your-app branch -D fix/sentry-proj-123

./bin/pipeline.sh run PROJ-123
```

`<ref>` is a Sentry short ID (`PROJ-123`) or a ClickUp task URL/ID; the
source is auto-detected by shape (`--source sentry|clickup` overrides, e.g.
for ClickUp custom task IDs that look like Sentry short IDs).

## The demo

`./examples/demo.sh` runs phase A → phase B → report end to end in a
disposable sandbox. The `claude`/`gh`/`curl` binaries are PATH-shimmed fakes
serving canned fixtures, and `DRY_RUN=1` logs every side effect as the exact
command it *would* run:

```text
== phase A: fetch → investigate → gate → ticket → fix → draft PR ==
[…] phase-a: gate passed for sentry-shop-4f2
[…] tracker[none]: create_ticket title='[autopilot] TypeError: …'
[…] DRY_RUN: git -C /tmp/…/wt push -u origin fix/sentry-shop-4f2
[…] DRY_RUN: gh pr create --draft --base main --head fix/sentry-shop-4f2 …

== final status ==
key:      sentry-shop-4f2
status:   done
pr:       #42 https://github.com/acme/shop/pull/42
rounds:   1
budget:   $0.26 over 6 call(s)
```

(An asciinema recording of this is on the roadmap — run it locally
meanwhile; it finishes in seconds.)

## Commands

| Command                        | What it does                                             |
|--------------------------------|----------------------------------------------------------|
| `pipeline.sh run <ref>`        | phase A → phase B → report (local convenience)           |
| `pipeline.sh phase-a <ref>`    | fetch → investigate → gate → ticket → fix → draft PR     |
| `pipeline.sh phase-b <ref>`    | resumable review loop (start it any time after phase A)  |
| `pipeline.sh report <ref>`     | render + deliver the HTML report                         |
| `pipeline.sh status <ref>`     | print the run-record summary                             |
| `pipeline.sh reset <ref>`      | unstick a run stranded mid-flight by a crash: mark it escalated so phase A can retry it (refuses `awaiting_review`/`done`) |
| `pipeline.sh phase-b <ref> --no-wait` | check for a review once instead of polling (for schedulers) |
| `pipeline.sh scan`             | discovery sweep: Sentry query or a Slack triage post → phase A each (bounded) |
| `pipeline.sh tick`             | one scheduled pass: scan → `phase-b --no-wait` for open reviews → report finished ones |

`phase-a` and `phase-b` are split on purpose: CodeRabbit reviews
asynchronously in CI, so phase B can be started later — manually or from a
scheduler — keyed entirely by `state/<KEY>/run.json`.

**Exit codes:** `0` success or nothing-to-do (idempotent skip) · `1` hard
error (`die`) · `2` controlled escalation · `64` usage error.

## Configuration (`.env`)

| Variable | Default | Meaning |
|---|---|---|
| `PROJECT_PATH` | `../your-app` | target repo (sibling clone; needs `origin/$BASE_BRANCH` fetched) |
| `GITHUB_ORG` / `GITHUB_REPO` | — | where PRs go (`gh` must be authenticated) |
| `SENTRY_ORG` / `SENTRY_PROJECT` / `SENTRY_AUTH_TOKEN` | — | Sentry source adapter (scope `event:read`); `SENTRY_PROJECT` is required by `scan` |
| `TRACKER` | `none` | `clickup` \| `github` \| `none` (log-only, great for demos) |
| `CLICKUP_TOKEN` / `CLICKUP_LIST_ID` | — | ClickUp source + tracker adapter |
| `TICKET_WHEN` | `always` | `always` = a ticket for every investigated incident, escalated ones included; `pr` = only for incidents that get a PR |
| `TICKET_TAGS` | — | extra tags on created tickets, comma-separated (the incident key is always a tag) |
| `CLICKUP_ASSIGNEES` | — | numeric ClickUp user ids assigned to created tickets, comma-separated |
| `CLICKUP_SPRINT_FOLDER_ID` | — | id of the Sprints folder: tickets are created in the sprint that spans today, `CLICKUP_LIST_ID` otherwise. Needs `CLICKUP_TEAM_ID` |
| `TICKET_TITLE_PREFIX` | `[autopilot] ` | prefix of the tickets fixsmith creates |
| `TICKET_NOTIFY` / `TICKET_NOTIFY_TEXT` | `0` / `Please review/approve` | `1` = after the PR is linked, comment on the ticket and mention the tracker's group |
| `CLICKUP_TEAM_ID` / `CLICKUP_NOTIFY_GROUP_ID` | — | workspace id and user-group id (not the `@handle`) for that mention; each member of the group is mentioned, since ClickUp's API has no group mention |
| `PROFILE` | `profiles/generic.env` | provides `TEST_CMD` / `LINT_CMD` (see `profiles/laravel.env`) |
| `BASE_BRANCH` / `BRANCH_PREFIX` | `main` / `fix/` | branch `fix/<key>` is created from `origin/main` |
| `CONF_THRESHOLD` | `0.8` | investigate confidence needed to auto-fix |
| `HARD_BLOCK_FLAGS` | `payments migration secrets` | risk flags that always escalate; the other flags are advisory (fix proceeds, PR labelled). Empty = none blocked |
| `SUGGEST_MODE` / `SUGGEST_THRESHOLD` | `pr` / `0.4` | below the auto-fix bar but located and at least this confident → draft PR with a suggested patch, no review loop. `off` = strict two-way gate |
| `REVIEW_LABEL` / `SUGGEST_LABEL` | `fixsmith:careful-review` / `fixsmith:suggestion` | PR labels for advisory flags / suggestions (created if missing; empty = no label) |
| `PR_REVIEWERS` | — | GitHub logins and/or `org/team` to request review from on every PR fixsmith opens, comma-separated (e.g. `alice,bob,acme/backend`). Each is requested separately; a failure (PR author, no access) only warns. Empty = none |
| `MAX_ROUNDS` | `3` | review-loop round cap |
| `REVIEW_TIMEOUT_MIN` / `POLL_INTERVAL_SEC` | `30` / `60` | CodeRabbit polling |
| `BUDGET_USD_PER_CALL` / `BUDGET_USD_PER_RUN` | `0` / `0` | hard spend caps; `0` = uncapped — set real caps on API-key auth only |
| `CALL_TIMEOUT` / `MODEL` | `15m` / `sonnet` | per-judgment-call limits |
| `VERIFY_CMD` | — | optional second-opinion hook (local reviewer CLI); one corrective pass on failure |
| `PROTECTED_PATHS` | billing/migrations/auth globs | never auto-edited; see the hook below |
| `DRY_RUN` | `0` | `1` = log every side effect instead of executing it |

The environment always wins over `.env`, so `DRY_RUN=1 ./bin/pipeline.sh …`
beats a `DRY_RUN=0` line in the file.

## Safety model

Summary of [SPEC §8](SPEC.md) — the full spec is normative:

| Judgment call | allowedTools | max turns |
|---|---|---|
| investigate | `Read,Grep,Glob` | 20 |
| triage_review | `Read,Bash(gh api *),Bash(gh pr view *)` | 10 |
| resolve_finding | `Read,Grep,Glob,Edit,Write` | 20 |
| write_report | `Read,Write` | 8 |

- Every `claude -p` call gets the narrowest tool set that can do its job,
  a per-call turn limit and timeout, and (opt-in) spend caps; when set, the
  per-run budget cap aborts loudly.
  `--dangerously-skip-permissions` never appears in core paths.
- **Draft PRs only.** No merging, no closing PRs, no deleting branches.
- The **risk flags** (`config/risk-flags.md`: auth, payments, migration,
  secrets, external_api) and this project's hard-block/advisory split are
  injected into every judgment call. Code under a hard-blocked flag
  (`HARD_BLOCK_FLAGS`) is never auto-fixed; advisory flags let the fix proceed
  as a draft PR labelled for careful review. Security findings always escalate.
- Every guard failure is a **loud escalation**: ticket note + PR comment
  (`⚠ autopilot escalated: <reason>`) + `status: escalated` — never silent.
- `DRY_RUN=1` exercises the entire pipeline while logging the exact
  `git push` / `gh` / tracker commands instead of running them. Tokens never
  reach the logs.
- Optional hard backstop, independent of model judgment — a `PreToolUse`
  deny-hook in the target repo that rejects edits to `PROTECTED_PATHS`:

  ```sh
  ./install.sh --hooks ../your-app   # writes .claude/settings.local.json (refuses to overwrite)
  ```

## State, idempotency, re-runs

All state lives in `state/<KEY>/` where `KEY = <source>-<external_id>`
(lowercased) — e.g. `sentry-shop-4f2`:

```
state/sentry-shop-4f2/
├── run.json        # the run record (SPEC §6.3) — single source of state
├── incident.json   # normalized incident (SPEC §6.0)
├── report.html     # rendered report (after the report phase)
├── wt/             # git worktree of the target repo on fix/<key>
└── logs/           # lint/test/verify output, per-round findings
```

Re-running any phase is safe: phase A exits 0 if the run record, branch,
open PR, or a ticket tagged `<KEY>` already exists (an `escalated` run may be
retried after you fix the surroundings: a leftover branch without commits is
cleared for the retry, one that holds commits is yours to publish or remove);
phase B resumes at the recorded
round; the report is idempotent once `done`. Nothing is ever created twice.

A run stranded at an in-flight status by a crash (`phase_a`, `resolving`,
`reporting`) is unstuck with `./bin/pipeline.sh reset <ref>`: it marks the
run escalated so phase A can retry it, and never deletes state.

## Continuous operation — tick + a scheduler

`pipeline.sh tick` is one complete pass, built for schedulers:

1. **scan** — discover incidents (see sources below) and run phase A for each;
2. **phase-b --no-wait** for every run waiting on review — it checks
   CodeRabbit once and, when no review has landed yet, leaves the run for the
   next tick (`REVIEW_TIMEOUT_MIN` is then counted from the last push);
3. **report** for every run whose review loop finished.

Every step is a child process, so one escalation or crash never stops the
pass. A per-incident lock (`state/<key>/.lock`) makes overlapping ticks
harmless: a key already being worked on is skipped, and a lock left by a
killed process is taken over. Runs that already escalated are not retried by
the sweep (set `SCAN_RETRY_ESCALATED=1`, or run `phase-a <ref>` by hand).
An incident linked to another incident's PR as a duplicate stays linked while
that PR is open or merged, and is investigated again if the PR is closed
without merging. If `gh` cannot list the repo's open PRs (signed out, GitHub
down), phase A fails loudly instead of skipping, so the tick exits 1.

### Scan sources (`SCAN_SOURCE`)

- `sentry` (default) — Sentry issues matching `SCAN_QUERY` in
  `SENTRY_PROJECT`, newest first.
- `slack` — optional: the incident links in the newest **triage post** in a
  Slack channel, in the order the post lists them. Use it when your team
  already writes a daily "what's broken" post (by hand, a bot, or a scheduled
  Claude task). The adapter only harvests links — Sentry issue links in
  short-ID form (`…/issues/PROJ-4F2`) and ClickUp task links — so it works
  with any post format. Configure it entirely in `.env`:

  | Variable | Meaning |
  |---|---|
  | `SLACK_BOT_TOKEN` | token with `channels:history` (`groups:history` for private channels) |
  | `SLACK_TRIAGE_CHANNEL` | channel id, e.g. `C0123ABCD` |
  | `SLACK_TRIAGE_LOOKBACK_HOURS` | only posts this recent count (default 24) |
  | `SLACK_TRIAGE_MATCH` | optional regex the post must match, e.g. `daily triage` |
  | `SLACK_TRIAGE_STOP_AT` | optional regex: ignore links after it, e.g. `Low items\|Held back` |
  | `SLACK_TRIAGE_REPLY` | `1` = reply in the triage post's thread (needs `chat:write`) |

  With `SLACK_TRIAGE_REPLY=1`, each sweep replies in the triage post's thread
  with one card per incident whose outcome changed: a draft PR opened, an
  incident skipped (with the escalation reason), a duplicate of another PR, or
  a review loop finished. Every card has the same shape:

  ```
  SHOP-4F2 — TypeError: Cannot read properties of undefined
  ────────────────────────────────────────
  Sentry: SHOP-4F2
  ClickUp: [autopilot] TypeError: Cannot read properties…
  GitHub PR: acme/shop#42
  ────────────────────────────────────────
  🔧 Draft PR opened — in review
  ```

  The link labels follow the incident's source and the configured `TRACKER`
  (no ticket line with `TRACKER=none`); a link the run does not have shows as
  `—`. Each incident is announced once per outcome, and nothing is posted
  when nothing changed. Outcomes reached later in a tick (a review finishing)
  are posted by the next sweep that still sees the post within the lookback.
  More than 10 cards are split over several replies.

Each sweep lists up to `SCAN_LIST_LIMIT` incidents (default 100) and works on
at most `SCAN_MAX_PER_SWEEP` of them. Incidents that need nothing (already
handled, escalated, linked as duplicates) are passed over without using up the
cap, so a small cap still reaches new incidents further down the list.

### Running it from the Claude desktop app (scheduled task)

On the machine that will run it: clone fixsmith and the target repo side by
side, fill in `.env`, and check `./install.sh` is green — `claude` and `gh`
must be signed in, and macOS needs Homebrew `bash` (≥ 4) and `coreutils`.
Then create a scheduled task in the Claude app, with this folder as its
working folder, using the prompt in
[`examples/scheduled-task.md`](examples/scheduled-task.md). A model call can
take up to `CALL_TIMEOUT`, so keep `SCAN_MAX_PER_SWEEP` small (1–2) for
frequent ticks; the prompt starts `tick` in the background and waits for it.

### Running it from cron

No Claude session is needed — the pipeline invokes `claude -p` itself:

```
*/30 * * * * cd /path/to/fixsmith && ./bin/pipeline.sh tick >> state/tick.log 2>&1
```

**Before scheduling anything:** run one pass as `DRY_RUN=1 ./bin/pipeline.sh
tick` with a small `SCAN_MAX_PER_SWEEP` and read the output. Every new
incident can spend up to `BUDGET_USD_PER_RUN`, and every gate-fail files a
tracker ticket — the first sweep is the expensive and chatty one. A dry run
still writes `state/<key>/` and a local `fix/<key>` branch (see Quickstart
step 5), so remove `state/<key>/`, `git worktree prune` the target repo and
only then delete the branch, before the first real tick — otherwise those incidents are skipped as already handled.

The Slack source trusts the channel: whoever can post a matching message
there chooses which incidents get investigated. Point it at a channel whose
posters you trust, and narrow it with `SLACK_TRIAGE_MATCH`.

## Manual real-mode checklist — phase A

Everything under `DRY_RUN=1` is covered by `bats test/`. To validate against
real services, use a **throwaway target repo and a throwaway issue** — never
a production project:

1. Create a small test repository on GitHub with a deliberate bug on `main`;
   clone it as a sibling directory of this repo.
2. Point a Sentry project at it and trigger the bug once (or create a ClickUp
   bug ticket describing it, ideally embedding the Sentry issue link).
3. `cp .env.example .env` and fill in: `PROJECT_PATH`, `GITHUB_ORG/REPO`,
   `SENTRY_ORG/AUTH_TOKEN` (and/or `CLICKUP_TOKEN/LIST_ID` with
   `TRACKER=clickup`), keep `TRACKER=none` for the first attempt.
4. Make sure the target clone has `origin/main` fetched and `gh auth status`
   is green.
5. Dry-run first: `DRY_RUN=1 ./bin/pipeline.sh phase-a <SHORT-ID>` — inspect
   `state/<key>/run.json` and the `DRY_RUN:` log lines (exact commands).
6. Real run: `./bin/pipeline.sh phase-a <SHORT-ID>`. Expected artifacts:
   branch `fix/<key>` pushed, a **draft** PR with the what-broke/what-was-done
   body, an `@coderabbitai review` comment, `status: awaiting_review`.
7. Then `./bin/pipeline.sh phase-b <SHORT-ID>` once CodeRabbit reviews, and
   `./bin/pipeline.sh report <SHORT-ID>` after a clean loop exit.
8. Cleanup between attempts: close the draft PR and delete the remote branch
   yourself (the pipeline never does either), remove `state/<key>/`, and
   `git -C ../your-app worktree prune`.

## FAQ

**Windows?** Native Windows is unsupported — run everything under WSL2
(`./install.sh` will tell you what's missing inside the distro). Keep line
endings LF (the repo's `.gitattributes` enforces this).

**`gh` says I'm not authenticated.** Run `gh auth login` (the doctor checks
`gh auth status`). The token needs push access to `GITHUB_ORG/GITHUB_REPO`.

**Why REST + tokens instead of MCP?** MCP OAuth is interactive and awkward
for headless/CI runs; tokens in `.env` make the quickstart one step
(SPEC §3). Sentry MCP (Seer analysis etc.) is a planned optional enhancement.

**CodeRabbit never reviews my PR.** CodeRabbit skips auto-review for
bot-authored PRs ("Review skipped / Bot user detected"). fixsmith posts
`@coderabbitai review` explicitly after opening the PR, and once more if it
sees the skip message while polling. If reviews still don't arrive, check
that CodeRabbit is installed on the repo.

**Why did my run escalate?** `./bin/pipeline.sh status <ref>` shows the
reason (gate fail, oscillation, max rounds, budget cap, review timeout,
failing tests, …). Escalations are terminal by design: fix the surroundings,
then re-run — an `escalated` record does not block a retry, but an existing
branch/PR/tagged ticket does (idempotency gate).

**What does a run cost?** Spend is accumulated in `run.json.budget` and shown by
`status` and in the report. Optionally, each judgment call can be capped by
`BUDGET_USD_PER_CALL` and the run by `BUDGET_USD_PER_RUN`; both default to `0`
(uncapped). These are only meaningful on API-key auth — on a Pro/Max
subscription `claude` still reports a notional API-equivalent cost, so a cap
aborts runs that cost you nothing.

## Repository layout

```
bin/pipeline.sh        entry point — all control flow and side effects
bin/lib.sh             helpers: cc() wrapper, run-record IO, worktrees, gh
prompts/               judgment prompts (JSON-only output contracts)
adapters/source/       sentry.sh, clickup.sh → incident.json (SPEC §6.0);
                       slack.sh → refs from a triage post (scan only)
adapters/tracker/      clickup.sh, github_issues.sh (stub), none.sh
config/risk-flags.md   stop list injected into every judgment call
templates/             report.html, settings.hooks.json (deny-hook)
profiles/              TEST_CMD/LINT_CMD presets (generic, laravel)
examples/demo.sh       zero-config DRY_RUN walkthrough
examples/scheduled-task.md  prompt for a Claude desktop scheduled task
test/                  bats suite + fake claude/gh/curl shims + fixtures
```

## Roadmap

Shipped since v0.1.0: issue discovery (`pipeline.sh scan`). Still ahead:
parallel issue processing · GitHub issues as an incident source · optional
MCP integrations (Sentry Seer) · a real GitHub Issues tracker adapter ·
webhook-driven phase B (instead of polling) · ClickUp custom task IDs.
Non-goals live in [SPEC §11](SPEC.md); auto-merge is one in every version.

## License

[MIT](LICENSE)
