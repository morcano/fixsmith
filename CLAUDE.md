# CLAUDE.md - engineering conventions for this repository

This repo is **fixsmith** (working name): a source-agnostic incident-to-PR
orchestrator. A bash-orchestrated, Claude-Code-headless pipeline that turns incidents —
Sentry issues, ClickUp bug tickets, more sources via `adapters/source/` — into reviewed
draft PRs. Read `SPEC.md` first — it is the
source of truth. If an implementation choice conflicts with the spec, do not silently
deviate: add an entry to `SPEC.md §12 Open questions` and take the most conservative
interpretation.

## Architecture rules (from SPEC §2 - enforce, don't re-litigate)

- Bash owns control flow; Claude owns judgment. Never move loops, gates, counters,
  or polling into a prompt.
- Claude edits, bash commits. Prompts must not instruct git/gh mutations; side
  effects live only in `bin/pipeline.sh` behind `jq -e` conditions.
- Every side-effect helper must respect `DRY_RUN=1` (log the exact command instead
  of executing).
- All state IO goes through run-record helpers in `lib.sh`; never edit
  `state/**/run.json` ad hoc.
- The core is service-agnostic: it reads `incident.json` and calls the adapter
  interfaces (`adapters/source/*`, `tracker::*`). Service-specific fields never leak
  past the adapters.

## Bash style

- `#!/usr/bin/env bash` + `set -euo pipefail` in every executable script.
- shellcheck-clean (CI enforces; no inline disables without a comment explaining why).
- `bin/lib.sh` must be side-effect-free on `source`; functions only, prefixed by
  domain (`rr_*` run-record, `gh_*`, `tracker::*`, `cc`).
- Quote everything; prefer `jq -e` and explicit exit-code handling over string greps.
- No GNU-only flags without a portability note (target: Linux/macOS/WSL2).

## Prompts (`prompts/*.md`)

- Must demand **JSON-only output** matching SPEC §6 contracts — no prose, no fences.
- Placeholders are `${UPPER_SNAKE}` and resolved via `envsubst` with an explicit
  variable list; never rely on ambient environment.
- Keep prompts declarative: inputs, steps, output contract. No branching logic that
  belongs in `pipeline.sh`.

## Contracts are law

Any change to a JSON contract updates, in the same commit: `SPEC.md §6`, the prompt,
the `jq` validation in `lib.sh`, and the bats fixtures.

## Testing

- bats-core in `test/`; fake `claude`, `gh`, `curl` binaries in `test/bin/` prepended
  to `PATH` (fixtures return canned JSON envelopes / API payloads).
- Every guard has a dedicated test: gate fail, oscillation, no-op fix, max rounds,
  budget cap, review timeout, `is_error` handling, retry/backoff path, idempotent re-run.
- The full happy path must pass end-to-end in `DRY_RUN=1` against fixtures.

## Never

- `--dangerously-skip-permissions` anywhere in core paths.
- Auto-merge, closing PRs, or deleting branches/state.
- Committing `.env` or `state/` (both are gitignored — keep them so).
- Broadening an `--allowedTools` set beyond SPEC §8 without a spec amendment.

## Workflow

- Conventional commits (`feat:`, `fix:`, `test:`, `docs:`); small, phase-scoped commits.
- Tick checkboxes in `IMPLEMENTATION_PLAN.md` as part of the change, not afterwards.
- After each phase: `shellcheck bin/* adapters/**/*.sh` and `bats test/` must be green.
