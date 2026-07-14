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

## License

[MIT](LICENSE)
