# Running fixsmith as a Claude desktop scheduled task

The scheduled session is only a launcher and a narrator. All control flow —
what to scan, which runs to advance, when to escalate — lives in
`pipeline.sh tick` (SPEC §2.1), which calls `claude -p` itself for each
judgment step. The session must not make those decisions or touch git.

## One-time setup on the machine that runs it

1. Clone fixsmith and the target repository side by side; `cp .env.example
   .env` and fill it in (`PROJECT_PATH`, `GITHUB_ORG/REPO`, Sentry, tracker).
   For a Slack triage feed set `SCAN_SOURCE=slack` and the `SLACK_*` values.
2. `./install.sh` must be green: `claude` and `gh` signed in, `jq`, `curl`,
   `envsubst`, bash ≥ 4 (macOS: `brew install bash coreutils gettext`).
3. Dry-run one pass and read it: `DRY_RUN=1 SCAN_MAX_PER_SWEEP=1 ./bin/pipeline.sh tick`.
   Then clear what it left behind, in this order — remove `state/<key>/`,
   run `git worktree prune` in the target repo, then delete the local
   `fix/<key>` branch there (git refuses while the pruned worktree is still
   registered) — or the first real tick will skip those incidents as already
   handled.
4. Keep `SCAN_MAX_PER_SWEEP` at 1–2: each new incident costs two or more model
   calls of up to `CALL_TIMEOUT` each, and the tick should finish well before
   the next one starts. The cap counts only incidents a pass works on, so
   handled ones never block newer ones. (An overlapping tick is still safe — the per-incident
   lock skips keys that are being worked on.)

## The scheduled task

- **Folder:** the fixsmith checkout.
- **Schedule:** e.g. hourly on weekdays, or daily shortly after your triage
  post usually lands. Review progress (phase B) only advances on ticks, so
  more frequent ticks mean faster turnaround on CodeRabbit feedback.
- **Permissions:** allow the one Bash command in the prompt below (and
  `tail`/`grep` on `state/tick.log` for the summary). Nothing else is needed.
- **Prompt:**

```
Run one fixsmith pass from this folder.

1. Start this command in the background, because it can run for a long time,
   and wait for it to finish:
   bash -o pipefail -c 'mkdir -p state && ./bin/pipeline.sh tick 2>&1 | tee -a state/tick.log'
   (mkdir -p: tee opens the log before tick creates state/; pipefail keeps
   tick's exit code instead of tee's)
2. Do not run any other pipeline subcommand, git, or gh command, and do not
   edit any file. If the command fails, report it; do not try to fix or retry.
3. When it exits, reply with a short summary of this pass only, taken from its
   output:
   - new draft PRs opened (with links), marking suggested patches and
     PRs labelled for careful review,
   - runs that escalated, each with its reason,
   - runs still waiting for review,
   - reports delivered,
   - any FATAL or WARN lines, verbatim, and the exit code if it was not 0.
   If nothing happened, say so in one line.
```

Exit codes: `0` every run ended in a controlled state (escalations included),
`1` at least one step crashed — the summary should quote its `FATAL` line.
