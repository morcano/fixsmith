# Changelog

All notable changes to fixsmith are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[SemVer](https://semver.org/).

## [Unreleased]

### Changed

- **Slack triage-thread replies are one card per incident.** Title, a
  divider, labelled links (incident source, ticket, GitHub PR; `—` when
  absent), a divider, then the status (skipped and why, duplicate, suggested
  patch, draft PR opened, review finished). Replaces the inline one-line
  format; long replies are split at 10 cards per message.

### Added

- **Tickets and PRs link both ways.** Once the draft PR opens, its URL is put
  at the top of the ticket's description (a comment on tickets a human wrote).
  `TICKET_WHEN=pr` creates tickets only for incidents that get a PR.
- **Ticket lines in the Slack triage thread.** With a tracker that returns
  ticket links, incidents with a PR are listed as
  `<incident id> - <ticket title>`, linked to the ticket, instead of by PR.
- **Optional group ping on the ticket** (`TICKET_NOTIFY=1`). ClickUp: every
  member of `CLICKUP_NOTIFY_GROUP_ID` is mentioned in a comment
  (`TICKET_NOTIFY_TEXT`, default "Please review/approve").
- **Tags, assignees and sprint for ClickUp tickets.** `TICKET_TAGS` adds tags,
  `CLICKUP_ASSIGNEES` assigns users, and `CLICKUP_SPRINT_FOLDER_ID` creates the
  ticket in the sprint that spans today.
- `TICKET_TITLE_PREFIX` replaces the fixed `[autopilot] ` ticket prefix.

### Fixed

- **A small `SCAN_MAX_PER_SWEEP` starved the queue.** The cap limited the
  list, so already-handled incidents at its head hid everything behind them.
  It now limits the incidents a sweep works on; the list size is
  `SCAN_LIST_LIMIT` (100).
- **Escalated runs that could not be retried.** A run that escalated after the
  fix step (failed checks, no-op fix) left an empty branch that blocked every
  retry. A retry now clears it and keeps the rejected diff as
  `logs/previous-attempt.patch`. Branches with commits are never touched.
- **A failed GitHub lookup looked like success.** When `gh` could not list
  open PRs, phase A logged "an open PR already exists" and exited 0. It now
  fails before writing any state.
- **Duplicates were permanent and skipped the gate.** A linked incident is
  investigated again when its covering PR is closed unmerged, and is no longer
  re-investigated (and re-commented) every sweep under
  `SCAN_RETRY_ESCALATED=1`. A link needs confidence ≥ `SUGGEST_THRESHOLD`, and
  an incident that passes the auto-fix bar gets its own fix instead of being
  parked behind a suggestion or an escalated run's PR.
- **Open-PR list:** one GitHub read per incident instead of one per past run,
  and a failed read is no longer taken as "not open".

- **Duplicate PRs for one bug.** Separate incidents with the same root cause
  (e.g. several Sentry groups in one triage item) each got their own PR.
  Investigate now sees fixsmith's open PRs; an incident whose defect one of
  them already fixes is linked to it (PR comment, status `duplicate`) instead
  of opening another. Phase B stops on a PR a human closed or merged.

### Changed

- **Three-tier phase-A gate.** Risk flags are now hard-blocked
  (`HARD_BLOCK_FLAGS`, default payments, migration, secrets) or advisory;
  advisory flags (auth, external_api by default) no longer veto a fix, they
  label the draft PR `fixsmith:careful-review`. Incidents below the auto-fix
  bar whose code was located, at confidence ≥ `SUGGEST_THRESHOLD` (0.4), get
  a `[suggestion]` draft PR with the patch, labelled `fixsmith:suggestion`,
  outside the review loop (new terminal status `suggested`). Investigate no
  longer marks an incident not auto-fixable just because a flag applies.
  `SUGGEST_MODE=off` and all five flags in `HARD_BLOCK_FLAGS` restore the old gate.

### Added

- **`PR_REVIEWERS`**: request human reviewers (GitHub logins and/or
  `org/team`) on every draft PR fixsmith opens, fix and suggestion tiers
  alike. Each name is requested on its own, so a name GitHub refuses (the PR
  author, no repo access) only logs a warning. Empty (the default) changes
  nothing.
- **`pipeline.sh tick`** — one scheduler pass: scan, `phase-b --no-wait` for
  runs in review, report for finished ones. Built for a Claude desktop
  scheduled task (prompt in `examples/scheduled-task.md`) or cron.
- **`phase-b --no-wait`** — check for a CodeRabbit review once instead of
  blocking for `REVIEW_TIMEOUT_MIN`; the deadline counts from the last push.
- **Optional Slack triage source** — `SCAN_SOURCE=slack` scans the incident
  links in the newest triage post in `SLACK_TRIAGE_CHANNEL`, in post order
  (`adapters/source/slack.sh`, all settings in `.env`).
- **Per-incident run lock** (`state/<key>/.lock`) so overlapping runs skip
  instead of colliding; stale locks are taken over.
- `scan` skips runs that already escalated unless `SCAN_RETRY_ESCALATED=1`.

- **`pipeline.sh scan` (v1.1)** — bounded discovery sweep: lists Sentry
  issues matching `SCAN_QUERY` (default `is:unresolved`, newest first,
  capped by `SCAN_MAX_PER_SWEEP`) and runs phase A for each; escalations
  don't stop a sweep, hard failures continue but flip the exit code, and the
  sweep ends by listing runs pending phase B for schedulers (cron / a
  Claude Code loop). `adapters/source/sentry.sh --list` provides the issue
  listing (endpoint verified 2026-07-15).

- **Triage-thread replies** — with `SLACK_TRIAGE_REPLY=1`, each Slack sweep
  replies in the triage post's thread with the incidents that got a draft PR,
  were skipped (and why), or finished review; each outcome is posted once.

### Fixed

- **macOS schedulers:** `pipeline.sh` adds Homebrew's bin directories to a
  minimal scheduler PATH and re-executes itself under bash ≥ 4 when started
  by the system bash 3.2 (which lacks `mapfile`); with no newer bash it stops
  with an install hint instead of failing mid-run.
- **`cc` retried non-transient errors:** an `is_error` envelope that exits
  non-zero (bad model name, expired login, no credits — subtype `success`) was
  retried three times and logged as "transient failure — success". It now
  fails at once with the CLI's message; only overload, rate-limit, 5xx and
  network errors are retried, and the retry log names the error.

- Sentry short IDs whose project slug contains hyphens
  (`WEB-PRODUCTION-5DT`) are auto-detected; they previously needed
  `--source sentry`.
- Sentry issue links in short-ID form (`…sentry.io/issues/PROJ-4F2`, as the
  daily triage posts write them) are accepted as refs, by the sentry adapter,
  and by the clickup adapter's link enrichment. Numeric-id links are still
  rejected as refs.
- Phase B no longer treats CodeRabbit's "Review triggered" ack, its "review in
  progress" placeholder or a rate-limit notice as a finished review.
- Phase B triage no longer sees inline comments whose review thread is already
  resolved, which re-queued fixed findings into the next round.
- `cc` reads `.structured_output` when `--json-schema` is in effect, falling
  back to `.result`.

## [0.1.0] — 2026-07-15

First working end-to-end alpha: incident in, reviewed draft PR + HTML report
out — fully exercisable offline via `DRY_RUN=1` and bundled fixtures.

### Added

- **Pipeline** (`bin/pipeline.sh`): `run | phase-a | phase-b | report |
  status` with ref auto-detection (Sentry short ID / ClickUp URL-ID,
  `--source` override) and a global idempotency key per incident.
- **Phase A**: four-way idempotency gate (run record, branch, open PR,
  tagged ticket), isolated git worktree per run, read-only investigation to
  a §6.1 verdict, deterministic `jq -e` gate, ticket bind-or-create,
  edit-only fix step with lint/test checks and an optional `VERIFY_CMD`
  corrective pass, bash-owned commit/push, draft PR, explicit
  `@coderabbitai review` request.
- **Phase B**: resumable bounded review loop — CodeRabbit polling with
  newer-than-last-push filtering and a one-shot bot-skip re-trigger;
  findings merged from REST inline comments, GraphQL unresolved threads and
  the summary comment; triage into §6.2 lanes; guards for oscillation,
  no-op fixes, failing checks, `MAX_ROUNDS`, and the per-run budget cap;
  idempotent ack replies; `@coderabbitai resolve` only on clean exit.
- **Report**: §6.4 narrative contract, deterministic bash rendering of a
  standalone HTML report (golden-file tested), delivery via ticket
  attachment + PR comment, terminal `done` state.
- **Adapters**: Sentry and ClickUp incident sources (endpoint paths verified
  against current API docs; ClickUp tickets are enriched from embedded
  Sentry links best-effort); ClickUp, GitHub-stub and log-only trackers
  behind a validated `tracker::*` interface.
- **Safety**: per-call `--allowedTools`/turn/budget limits (SPEC §8),
  per-run budget cap, `DRY_RUN=1` logging of every side effect, risk-flag
  stop list injected into all judgment calls, loud terminal escalations
  (exit code 2), and an optional `PreToolUse` deny-hook for
  `PROTECTED_PATHS` installable into the target repo
  (`./install.sh --hooks`).
- **Tooling & docs**: dependency doctor (`./install.sh`), zero-config
  demo (`examples/demo.sh`), 94-test bats suite with fake `claude`/`gh`/
  `curl` shims, shellcheck/shfmt/bats CI, full README, CONTRIBUTING, issue
  templates.
