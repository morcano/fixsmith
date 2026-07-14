# IMPLEMENTATION_PLAN — sentry-autopilot

One phase per Claude Code session. A phase is done when: all its boxes are ticked,
`shellcheck` + `bats` are green, and SPEC.md was amended if any contract changed.
Do not start the next phase in the same session.

## Phase 0 — Scaffold

- [x] Create the repository tree exactly per SPEC §4 (empty files where content comes later)
- [x] `.gitignore`: `state/`, `.env`, `*.log`
- [x] `.env.example` per SPEC §9; `profiles/generic.env` and `profiles/laravel.env`
      (`TEST_CMD`, `LINT_CMD`)
- [x] `LICENSE` (MIT), `README.md` stub: what/why, status badge "pre-alpha", link to SPEC
- [x] CI (GitHub Actions): shellcheck + shfmt check + `bats test/` (empty suite passes)
- [x] `install.sh` doctor: verify bash≥4, git, jq, curl, gh auth, envsubst, claude; print fix hints

**Accept:** fresh clone → `./install.sh` reports OK/misses correctly; CI green.

## Phase 1 — lib.sh core

- [x] `cc()` wrapper per SPEC §7: envsubst prompt resolution, timeout, 3× retry with
      30/60/90 s backoff on transport errors, envelope parsing (`.is_error` → hard fail,
      `.result` echoed), `jq -e` contract validation hook
- [x] Budget accounting: accumulate `.total_cost_usd` into run.json; abort when
      `budget.usd_spent > BUDGET_USD_PER_RUN`
- [x] Run-record helpers: `rr_init`, `rr_get <jq-path>`, `rr_set <jq-path> <value>`,
      `rr_append_round` (atomic write via temp file + mv)
- [x] `fingerprint()` = `path:line:sha1(normalized body)`; `digest()` = sha256 of sorted fingerprints
- [x] `log`/`die`/`escalate` helpers (escalate: ticket note + PR comment + status, DRY_RUN-aware)
- [x] Fake `claude`/`gh`/`curl` shims in `test/bin/` + fixtures
- [x] bats: retry path, is_error path, budget abort, rr_* round-trip, fingerprint stability

**Accept:** `bats test/` green including all of the above; `source bin/lib.sh` has no side effects.

## Phase 2 — Source & tracker adapters

- [x] Source adapter interface + ref auto-detection (`PROJ-123` → sentry; ClickUp task
      URL/ID → clickup; `--source` override); `KEY` slug helper per SPEC §6.0
- [x] `adapters/source/sentry.sh` → incident.json (short-ID lookup + latest event with
      stack trace). Verify endpoint paths against current Sentry API docs before
      implementing; record them in a comment
- [x] `adapters/source/clickup.sh` → incident.json (task + description + comments;
      extract embedded Sentry links and enrich via the sentry adapter). Verify current
      ClickUp API paths the same way
- [x] Tracker adapter interface: `tracker::create_ticket`, `tracker::update_ticket`,
      `tracker::comment`, `tracker::attach_file`, `tracker::find_by_tag <KEY>`
- [x] `adapters/tracker/none.sh` (log-only) and `adapters/tracker/clickup.sh` (curl,
      token header); `github_issues.sh` may stay a stub
- [x] bats with curl fixtures: both sources happy path, 404, Sentry-link enrichment,
      ref auto-detection table, adapter dispatch by `$TRACKER`

**Accept:** `DRY_RUN=1 ./bin/pipeline.sh status <ref>` works for a sentry ref and a
clickup ref against fixture incident.json files.

## Phase 3 — Phase A

- [x] Subcommand routing in `pipeline.sh` (`run`, `phase-a`, `phase-b`, `report`, `status`)
- [x] Idempotency gate per SPEC §5 Phase A step 1 (run.json status, branch, open PR,
      ticket tag — all keyed by `<KEY>`)
- [x] Worktree create/cleanup helpers (`${BRANCH_PREFIX}<KEY>` from `origin/${BASE_BRANCH}`)
- [x] `prompts/investigate.md` (verdict contract §6.1; input: incident.json path; must
      handle both trace-rich and prose-only inputs, incl. `insufficient_info` path) +
      `config/risk-flags.md`
- [x] Deterministic gate (`jq -e` per SPEC §5 step 5); fail branch → ticket + `escalated`
- [x] Ensure-ticket step (bind when `incident.source == TRACKER`, else create); verdict
      + fix plan posted to the ticket either way
- [x] `prompts/resolve_finding.md` (edit-only); then `$LINT_CMD` + `$TEST_CMD`; fail → escalate
- [x] Optional `VERIFY_CMD` hook: run after checks; on failure, one corrective resolve
      pass + re-run checks; second failure → escalate
- [x] bash commit (conventional message with `<KEY>`), push, `gh pr create --draft`
      (base `${BASE_BRANCH}`, title `${PR_TITLE_PREFIX}…`; body: what broke / what was
      done / incident + ticket links), save PR to run.json
- [x] Post `@coderabbitai review`; status → `awaiting_review`
- [x] bats: idempotent re-run exits 0; gate fail path; lint-fail escalation; DRY_RUN e2e
      to `awaiting_review`

**Accept:** `DRY_RUN=1 ./bin/pipeline.sh phase-a <ref>` produces a complete run.json
for both a sentry and a clickup fixture ref (the clickup path exercises ensure-ticket
binding); manual real-mode checklist documented in README (test repo, throwaway issue).

## Phase 4 — Phase B loop

- [x] `wait_for_coderabbit` per SPEC §5: poll interval/timeout, newer-than-last-push
      filter, "Review skipped / Bot user detected" → post `@coderabbitai review` once
- [x] Findings collection: REST inline comments (coderabbitai[bot] filter) + GraphQL
      `reviewThreads` (`isResolved == false`) + summary comment; merged input for triage
- [x] `prompts/triage_review.md` → lanes contract §6.2 (security/risk → escalate lane,
      nitpick/low-value → ack lane)
- [x] Loop with all guards per SPEC §5 pseudocode: MAX_ROUNDS, oscillation digest,
      no-op diff, empty fix_now exit, tests/lint after fixes, budget backstop
- [x] Ack replies via `gh api` (idempotent per fingerprint — skip if already replied);
      `@coderabbitai resolve` only on clean exit
- [x] Round records appended to run.json; status transitions per SPEC §6.3
- [x] bats: one fixture set per guard; multi-round DRY_RUN simulation

**Accept:** every guard has a red/green test; simulated 2-round run ends `reporting`;
simulated oscillation ends `escalated` with a PR comment logged.

## Phase 5 — Report

- [x] `templates/report.html`: clean standalone page, `${PLACEHOLDER}` substitution
      (problem, Sentry/ticket/PR links, root cause, fix summary, per-round findings
      table, cost). No external assets
- [x] `prompts/write_report.md` fills narrative fields from run.json; bash renders and
      writes `state/<ID>/report.html`
- [x] Delivery: `tracker::attach_file` + PR comment with a one-paragraph summary
- [x] Golden-file bats test for rendering

**Accept:** `DRY_RUN=1 ./bin/pipeline.sh report TEST-1` produces the golden HTML.

## Phase 6 — Hardening & OSS polish

- [x] README full: quickstart (5 steps), safety model summary (from SPEC §8), FAQ
      (WSL2, gh auth, why REST-not-MCP, CodeRabbit bot-skip), demo GIF/asciinema
      (shipped as examples/demo.sh + README transcript; asciinema cast still TODO)
- [x] `templates/settings.hooks.json` PreToolUse deny-hook for `PROTECTED_PATHS` +
      install.sh flag to copy it into the target repo
- [x] CONTRIBUTING.md (contracts-are-law rule, test requirements), issue templates
- [x] End-to-end dry-run walkthrough script `examples/demo.sh`
- [x] Version tag v0.1.0, CHANGELOG

**Accept:** a newcomer on a clean machine reaches a successful DRY_RUN demo from
README alone.

## Phase 7 — Scan mode (v1.1, added by explicit spec amendment)

- [x] `adapters/source/sentry.sh --list [query] [limit]` → JSON array of short IDs
      (project issues endpoint verified against current docs 2026-07-15; client-side
      cap on top of the request limit)
- [x] `pipeline.sh scan`: bounded phase-a sweep — child-process isolation per ref,
      outcome accounting (ok/escalated/failed), pending phase-b listing for
      schedulers; exit 1 only on hard failures
- [x] Config: `SCAN_QUERY` (default `is:unresolved`), `SCAN_MAX_PER_SWEEP` (default 5)
- [x] SPEC amendments: §5 subcommand, §9 config, §11 non-goal lifted, §12 decisions
- [x] bats: sweep + idempotent skip, cap, query encoding, escalation continues,
      hard failure continues + exit 1, empty sweep, ref/source rejection

**Accept:** `DRY_RUN=1 ./bin/pipeline.sh scan` against fixtures processes new
issues, skips handled ones, and survives per-issue failures.
