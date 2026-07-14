# Contributing to fixsmith

Thanks for helping! This project is small but opinionated — most review
friction disappears if you internalize three documents first:

1. **[SPEC.md](SPEC.md)** — the source of truth. When code and spec disagree,
   the spec wins or must be explicitly amended.
2. **[CLAUDE.md](CLAUDE.md)** — engineering conventions (bash style, prompts,
   testing).
3. **[IMPLEMENTATION_PLAN.md](IMPLEMENTATION_PLAN.md)** — phased history of
   how the code got here.

## The two rules that are never waived

### Contracts are law

Any change to a JSON contract (SPEC §6.0–§6.4) must update, **in the same
commit**:

- the contract in `SPEC.md §6`,
- the prompt file that produces it (`prompts/*.md`),
- the `jq` validation (`contract_jq_*` in `bin/lib.sh`),
- the bats fixtures (`test/fixtures/envelope_*.json`).

### Spec-first, never silent

If the spec is ambiguous or looks wrong, do **not** silently deviate. Append
an entry to `SPEC.md §12 Open questions`
(`- [date] question — chosen conservative interpretation`) and take the most
conservative reading.

## Architecture ground rules (SPEC §2 — enforce, don't re-litigate)

- **Bash owns control flow; Claude owns judgment.** Loops, gates, counters,
  retries, and polling never move into a prompt.
- **Claude edits, bash commits.** Prompts must not instruct git/gh mutations;
  every side effect lives in `bin/pipeline.sh` behind a `jq -e` condition.
- Every side-effect helper respects `DRY_RUN=1` (log the exact command
  instead of executing it) — and never logs credentials.
- All state IO goes through the `rr_*` helpers; never edit
  `state/**/run.json` ad hoc.
- The core is service-agnostic: service-specific fields never leak past
  `adapters/source/*` and `adapters/tracker/*`.

## Development setup

```sh
./install.sh          # doctor: bash>=4, git, jq, curl, gh, envsubst, claude
./examples/demo.sh    # sanity: full DRY_RUN pipeline against fixtures
bats test/            # the whole suite must be green
shellcheck -x install.sh bin/* adapters/source/*.sh adapters/tracker/*.sh test/bin/* examples/*.sh
shfmt -i 2 -ci -d install.sh bin adapters test/bin/* examples
```

Windows: work under WSL2 (native Windows is unsupported, SPEC §10).

## Testing requirements

- **Every guard has a dedicated red/green test** (gate fail, oscillation,
  no-op fix, max rounds, budget cap, review timeout, `is_error`,
  retry/backoff, idempotent re-run, …).
- The full happy path must pass end-to-end in `DRY_RUN=1` against fixtures.
- External binaries are faked via `test/bin/` PATH shims (`claude`, `gh`,
  `curl`) driven by `FAKE_*_MAP` files — see `test/helpers.bash`. No test may
  touch the network or a real service.
- shellcheck must be clean; inline disables need a comment explaining why.

## Commits & PRs

- Conventional commits (`feat:`, `fix:`, `test:`, `docs:`, `chore:`), small
  and phase-scoped.
- CI (shellcheck + shfmt + bats) must be green.
- New behavior lands with its tests in the same PR; contract changes follow
  the contracts-are-law rule above.

## Never (also enforced in review)

- `--dangerously-skip-permissions` in core paths.
- Auto-merge, closing PRs, deleting branches/state.
- Committing `.env` or `state/`.
- Broadening an `--allowedTools` set beyond SPEC §8 without a spec amendment.
