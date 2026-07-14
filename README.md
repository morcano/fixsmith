# fixsmith

![status: pre-alpha](https://img.shields.io/badge/status-pre--alpha-red)
![license: MIT](https://img.shields.io/badge/license-MIT-blue)

A source-agnostic **incident-to-PR orchestrator**: turns incidents — Sentry
issues, ClickUp bug tickets, more sources via adapters — into reviewed **draft**
pull requests, with a human always making the final call.

**Why:** most production incidents with a clear stack trace have a small,
mechanical fix — but someone still has to investigate, patch, open a PR, and
shepherd the review. fixsmith automates exactly that happy path and *loudly
escalates everything else*: bash owns the control flow (loops, gates, retries,
idempotency), Claude Code in headless mode owns the judgment (investigate /
triage / fix / report), and merging is never automatic.

> **Status: pre-alpha.** Under active construction, phase by phase — see
> [IMPLEMENTATION_PLAN.md](IMPLEMENTATION_PLAN.md). Nothing works end-to-end yet.

## Read first

- [SPEC.md](SPEC.md) — architecture, pipeline, JSON contracts. The source of truth.
- [CLAUDE.md](CLAUDE.md) — engineering conventions for contributors.

## Quickstart (will stabilize post-alpha)

```sh
./install.sh          # dependency doctor: bash>=4, git, jq, curl, gh, envsubst, claude
cp .env.example .env  # fill in tokens and target repo settings
```

## Manual real-mode checklist — Phase A

Everything below `DRY_RUN=1` is exercised by `bats test/`. To validate Phase A
against real services, use a **throwaway target repo and a throwaway issue** —
never a production project:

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
   body, an `@coderabbitai review` comment, `status: awaiting_review` in
   `./bin/pipeline.sh status <SHORT-ID>`.
7. Cleanup between attempts: close the draft PR and delete the remote branch
   yourself (the pipeline never does either), remove `state/<key>/`, and
   `git -C ../your-app worktree prune`.

## License

[MIT](LICENSE)
