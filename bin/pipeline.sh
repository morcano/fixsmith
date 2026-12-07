#!/usr/bin/env bash
# fixsmith entry point (SPEC §5): run | phase-a | phase-b | report | status.
set -euo pipefail

# Schedulers (cron, the Claude desktop app's scheduled tasks) start with a
# minimal PATH that leaves out Homebrew, so on macOS `env bash` finds the
# system bash 3.2 and coreutils' gtimeout is missing. Add the Homebrew prefixes
# that exist (only when absent, so an interactive PATH order — and the test
# PATH — is kept), then re-exec under bash >= 4.
if [ "$(uname -s)" = Darwin ]; then
  for _fs_dir in /usr/local/bin /opt/homebrew/bin; do
    case ":$PATH:" in
      *":$_fs_dir:"*) ;;
      *) [ -d "$_fs_dir" ] && PATH="$_fs_dir:$PATH" ;;
    esac
  done
  export PATH
fi
if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
  if [ -z "${FIXSMITH_BASH_REEXEC:-}" ]; then
    for _fs_bash in "$(command -v bash)" /opt/homebrew/bin/bash /usr/local/bin/bash; do
      # shellcheck disable=SC2016 # expanded by the candidate bash, not this one
      if [ -x "$_fs_bash" ] && "$_fs_bash" -c '[ "${BASH_VERSINFO[0]}" -ge 4 ]' 2>/dev/null; then
        export FIXSMITH_BASH_REEXEC=1
        exec "$_fs_bash" "${BASH_SOURCE[0]}" "$@"
      fi
    done
  fi
  printf 'FATAL: fixsmith needs bash >= 4, but this is %s and no newer bash was found.\n' "$BASH_VERSION" >&2
  printf '       macOS: brew install bash coreutils gettext (see ./install.sh)\n' >&2
  exit 1
fi
# The re-exec guard is for this process only: a child pipeline.sh (tick, scan)
# may again start on the system bash and must be free to search for its own.
unset FIXSMITH_BASH_REEXEC

BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib.sh
source "$BIN_DIR/lib.sh"

usage() {
  cat >&2 <<'EOF'
usage: pipeline.sh <run | phase-a | phase-b | report | status | reset> <ref> [--source sentry|clickup]
       pipeline.sh phase-b <ref> --no-wait
       pipeline.sh scan [--source sentry|slack]
       pipeline.sh tick                 # scan + phase-b --no-wait + report, for schedulers

<ref> is a Sentry short ID (PROJ-123) or a ClickUp task URL/ID; the source is
auto-detected by shape (--source overrides, e.g. for ClickUp custom task IDs).
scan discovers incidents itself (sentry: SCAN_QUERY; slack: the links in the
newest triage post in SLACK_TRIAGE_CHANNEL), capped by SCAN_MAX_PER_SWEEP,
and runs phase-a for each. phase-b --no-wait checks for a review once instead
of polling, for scheduled runs.

reset unsticks a run stranded mid-flight by a crash (status phase_a, resolving
or reporting): it marks the run escalated so phase-a will retry it, keeping the
run record and its history. It refuses runs that are done or awaiting review.
EOF
  exit 64
}

# env_load_file <file> — export NAME=value lines. The explicit environment
# wins: a variable that is already set (even to empty) is never overwritten,
# so `DRY_RUN=1 ./bin/pipeline.sh …` beats a DRY_RUN=0 line in .env.
env_load_file() {
  local file="$1" line name
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *=*) ;;
      *) continue ;;
    esac
    name="${line%%=*}"
    [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    [ -z "${!name+x}" ] || continue
    # Same trust level as `source .env`, but per-line so set vars survive.
    eval "export $line"
  done <"$file"
}

env_load() { env_load_file "$(fixsmith_root)/.env"; }

profile_load() { # $PROFILE → TEST_CMD / LINT_CMD (SPEC §9)
  [ -n "${PROFILE:-}" ] || return 0
  local p="$PROFILE"
  case "$p" in
    /*) ;;
    *) p="$(fixsmith_root)/$p" ;;
  esac
  [ -f "$p" ] || die "profile not found: $p"
  env_load_file "$p"
}

# run_cmd_in_wt <label> <cmd> — run a profile command in the worktree, logging
# to state/<KEY>/logs/<label>.log. Empty command → skip (exit 0).
run_cmd_in_wt() {
  local label="$1" cmd="$2"
  if [ -z "$cmd" ]; then
    log "checks: $label skipped (no command configured)"
    return 0
  fi
  log "checks: running $label"
  (cd "$WT" && bash -c "$cmd") >"$STATE_DIR/logs/$label.log" 2>&1
}

# ensure_ticket <key> <incident-file> <verdict-json> [early|pr] — SPEC §5 step 6.
# Binds when the incident already lives in the configured tracker; otherwise
# reuses a ticket tagged <key> or creates one. Idempotent per §2.4.
# With TICKET_WHEN=pr a ticket is only created (or reused by tag) at the "pr"
# stage, right before the draft PR opens: incidents that escalate or turn out
# to be duplicates get none. Binding to the incident's own ticket is unaffected.
ensure_ticket() {
  local key="$1" incident_file="$2" verdict="$3" stage="${4:-early}"
  local existing src tid turl body title incident_url resp
  existing="$(rr_get '.ticket.id')"
  if [ -n "$existing" ]; then
    log "ensure_ticket: already bound to $existing"
    return 0
  fi
  case "${TICKET_WHEN:-always}" in
    always | pr) ;;
    *) die "ensure_ticket: TICKET_WHEN must be 'always' or 'pr' (got '${TICKET_WHEN}')" ;;
  esac
  if [ "${TICKET_WHEN:-always}" = "pr" ] && [ "$stage" != "pr" ] &&
    [ "$(jq -r '.source' "$incident_file")" != "${TRACKER:-none}" ]; then
    log "ensure_ticket: TICKET_WHEN=pr — no ticket until a PR is about to open"
    return 0
  fi
  body="$(printf '%s' "$verdict" | jq -r '
    "Autopilot verdict\n\nRoot cause: \(.root_cause)\nConfidence: \(.confidence)\nAuto-fixable: \(.auto_fixable)\nRisk flags: \(.risk_flags | if length == 0 then "none" else join(", ") end)\n\nFix plan:\n\(.fix_plan)"')"
  src="$(jq -r '.source' "$incident_file")"
  if [ "$src" = "${TRACKER:-none}" ]; then
    # The incident arrived as a ticket in the configured tracker — bind to it
    # and post the verdict + fix plan as a comment.
    tid="$(jq -r '.external_id' "$incident_file")"
    turl="$(jq -r '.url' "$incident_file")"
    title="$(jq -r '.title' "$incident_file")"
    log "ensure_ticket: binding to existing $TRACKER ticket $tid"
    tracker::comment "$tid" "$body" || log "WARN: could not post verdict to ticket $tid"
  elif ticket_find_by_tag "$key"; then # dies when the lookup fails: no second ticket
    tid="$TICKET_FOUND_ID"
    turl=""
    title="${TICKET_TITLE_PREFIX-[autopilot] }$(jq -r '.title' "$incident_file")"
    log "ensure_ticket: reusing ticket $tid tagged $key"
    tracker::comment "$tid" "$body" || log "WARN: could not post verdict to ticket $tid"
  else
    title="${TICKET_TITLE_PREFIX-[autopilot] }$(jq -r '.title' "$incident_file")"
    incident_url="$(jq -r '.url' "$incident_file")"
    # Explicit checks: the "pr" stage runs this where errexit is off.
    resp="$(tracker::create_ticket "$title" "Incident: $incident_url"$'\n\n'"$body" "$key")" ||
      die "ensure_ticket: could not create a ticket for $key"
    tid="$(printf '%s' "$resp" | jq -r '.id // empty')"
    [ -n "$tid" ] || die "ensure_ticket: the tracker returned no ticket id for $key"
    turl="$(printf '%s' "$resp" | jq -r '.url')"
    log "ensure_ticket: created ticket $tid"
  fi
  rr_set '.ticket' "$(jq -n --arg id "$tid" --arg url "$turl" --arg title "$title" \
    '{id: $id, url: $url, title: $title}')"
}

# ticket_after_pr <incident-file> <pr-url> — SPEC §5 step 9a. Link the new PR
# from the run's ticket, then (TICKET_NOTIFY=1) ask the tracker adapter to ping
# its configured group there. Best-effort: the PR exists either way, so a
# tracker failure only warns. A ticket fixsmith created or tagged gets the link
# in its description; a ticket a human wrote (the incident itself) gets a
# comment, so their description is never rewritten.
ticket_after_pr() {
  local incident_file="$1" pr_url="$2" tid
  tid="$(rr_get '.ticket.id')"
  if [ -z "$tid" ]; then
    log "ticket_after_pr: no ticket bound — nothing to link"
    return 0
  fi
  # DRY_RUN has no PR URL; the adapters only log there, so show the step anyway.
  [ -n "$pr_url" ] || [ "${DRY_RUN:-0}" != "1" ] || pr_url="<pr-url>"
  if [ -z "$pr_url" ]; then
    log "WARN: ticket_after_pr: no PR URL recorded — skipping the ticket link"
  elif [ "$(jq -r '.source' "$incident_file")" = "${TRACKER:-none}" ]; then
    # In a subshell: the adapter's comment dies on failure, and the run must
    # still reach its final status.
    (tracker::comment "$tid" "Pull request: $pr_url") ||
      log "WARN: could not note the PR on ticket $tid"
  else
    tracker::link_pr "$tid" "$pr_url" ||
      log "WARN: could not link the PR from ticket $tid"
  fi
  if [ "${TICKET_NOTIFY:-0}" = "1" ]; then
    tracker::notify "$tid" "${TICKET_NOTIFY_TEXT:-Please review/approve}" ||
      log "WARN: could not notify the group on ticket $tid"
  fi
}

cmd_phase_a() { # <src> <ref> <key> — SPEC §5 Phase A steps 1-10
  local src="$1" ref="$2" key="$3"
  require_env PROJECT_PATH GITHUB_ORG GITHUB_REPO BASE_BRANCH BRANCH_PREFIX \
    CONF_THRESHOLD MODEL CALL_TIMEOUT BUDGET_USD_PER_CALL BUDGET_USD_PER_RUN
  profile_load
  tracker_load

  local branch="${BRANCH_PREFIX}${key}" run_file tid
  run_file="$(rr_path "$key")"
  STATE_DIR="$(_abspath "$(dirname "$run_file")")"

  # -- 1. idempotency gate (SPEC §5 Phase A step 1) --------------------------
  local prev_status="" prev_ticket=""
  if [ -f "$run_file" ]; then
    rr_init "$key"
    prev_status="$(rr_get '.status')"
    prev_ticket="$(rr_get '.ticket.id')"
    if [ "$prev_status" != "escalated" ] && [ "$prev_status" != "duplicate" ]; then
      log "phase-a: run.json for $key has status '$prev_status' — nothing to do"
      exit 0
    fi
    log "phase-a: previous run $prev_status — retrying $key"
  fi
  # A retried run whose earlier attempt stopped after the fix step (failed
  # checks, a no-op fix) left its worktree and a branch that never got a commit.
  # Those are that attempt's scratch, not work: once the gates below pass, the
  # rejected diff is kept as a patch file and they are cleared. "No commit" means
  # nothing beyond origin/$BASE_BRANCH, which may have moved on since. A branch
  # that holds commits is never touched (SPEC §12).
  local clearable=0
  if git -C "$PROJECT_PATH" show-ref --verify --quiet "refs/heads/$branch"; then
    if [ -n "$prev_status" ] && [ "$(rr_get '.pr.number')" = "0" ] &&
      git -C "$PROJECT_PATH" merge-base --is-ancestor "refs/heads/$branch" "origin/$BASE_BRANCH"; then
      clearable=1
    elif [ -n "$prev_status" ]; then
      log "phase-a: branch $branch from the earlier attempt holds commits or a PR — not retrying $key; publish or remove that branch by hand first"
      exit 0
    else
      log "phase-a: branch $branch already exists in $PROJECT_PATH — nothing to do"
      exit 0
    fi
  fi
  # One read of the repo's open PRs serves this check and the same-root-cause
  # list (step 4a). A failed read must stop here, before any state exists: read
  # as "a PR is open" it made an expired gh login look like a clean sweep.
  local open_prs own_open
  open_prs="$(gh_open_prs)" ||
    die "phase-a: could not list open PRs in $(gh_repo) — is gh signed in and GitHub reachable? Not starting $key"
  own_open="$(printf '%s' "$open_prs" | jq --arg b "$branch" '[.[] | select(.headRefName == $b)] | length')"
  if [ "$own_open" = "0" ] && [ "$(printf '%s' "$open_prs" | jq 'length')" -ge "$(gh_open_prs_limit)" ]; then
    # The list is full, so absence from it proves nothing: ask for this branch.
    own_open="$(gh_pr_list_open "$branch")" || own_open=""
    [[ "$own_open" =~ ^[0-9]+$ ]] ||
      die "phase-a: could not check for an open PR on $branch — not starting $key"
  fi
  if [ "$own_open" != "0" ]; then
    log "phase-a: an open PR for $branch already exists — nothing to do"
    exit 0
  fi
  if [ "$clearable" = "1" ]; then
    local old_wt
    old_wt="$(wt_path "$key")"
    if [ -d "$old_wt" ] && [ -n "$(git -C "$old_wt" status --porcelain)" ]; then
      mkdir -p "$STATE_DIR/logs"
      (cd "$old_wt" && git add -A && git diff --cached --binary --no-textconv --no-ext-diff) >"$STATE_DIR/logs/previous-attempt.patch" ||
        die "phase-a: could not save the earlier attempt's diff from $old_wt — leaving its worktree and branch in place, not retrying $key"
    fi
    log "phase-a: clearing the earlier attempt's worktree and its still-empty branch $branch"
    wt_cleanup "$key" "$branch"
    if git -C "$PROJECT_PATH" show-ref --verify --quiet "refs/heads/$branch"; then
      die "phase-a: could not clear branch $branch from the earlier attempt — not retrying $key"
    fi
  fi
  # A retried run finds the ticket it created itself; only someone else's ticket
  # means the incident is already handled (ensure_ticket reuses ours).
  # A failed lookup dies here, before any state exists.
  if ticket_find_by_tag "$key"; then
    tid="$TICKET_FOUND_ID"
    if [ -n "$prev_status" ] && [ "$tid" = "$prev_ticket" ]; then
      log "phase-a: ticket $tid tagged $key is this run's own — reusing it on retry"
    else
      log "phase-a: ticket $tid tagged $key already exists — nothing to do"
      exit 0
    fi
  fi

  # -- 2. fetch incident ------------------------------------------------------
  mkdir -p "$STATE_DIR/logs"
  "$(fixsmith_root)/adapters/source/$src.sh" "$ref" >"$STATE_DIR/incident.json.tmp"
  mv "$STATE_DIR/incident.json.tmp" "$STATE_DIR/incident.json"
  jq -e --arg key "$key" '.key == $key' "$STATE_DIR/incident.json" >/dev/null ||
    die "phase-a: adapter produced key $(jq -r '.key' "$STATE_DIR/incident.json"), expected $key"
  rr_init "$key" "$STATE_DIR/incident.json"
  rr_set '.status' 'phase_a'
  rr_set '.escalation' 'null'
  rr_set '.duplicate_of' 'null'
  # From here the run is in flight: every exit path must leave .status somewhere
  # step 1 can re-enter (SPEC §12). Armed only after the gates above, so an
  # idempotent skip is never mistaken for a crash. INT/TERM are routed through
  # exit so the EXIT trap runs for a Ctrl-C or a kill, not just a die.
  PHASE_A_KEY="$key"
  PHASE_A_BRANCH="$branch"
  trap phase_a_crash_trap EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  # -- 3. worktree ------------------------------------------------------------
  WT="$(wt_create "$key" "$branch")"
  log "phase-a: worktree at $WT on branch $branch"

  # -- 4. investigate (judgment, read-only; SPEC §8) ---------------------------
  local verdict open_runs
  open_runs="$(rr_open_pr_runs "$key" "$open_prs")"
  printf '%s\n' "$open_runs" >"$STATE_DIR/open_prs.json"
  verdict="$(CC_CONTRACT_JQ="$(contract_jq_verdict)" CC_JSON_SCHEMA="$(contract_schema_verdict)" cc 'Read,Grep,Glob' 20 \
    "$(fixsmith_root)/prompts/investigate.md" \
    INCIDENT_JSON="$STATE_DIR/incident.json" INCIDENT_KEY="$key" \
    OPEN_PRS_JSON="$STATE_DIR/open_prs.json")"
  rr_set '.verdict' "$verdict"

  # -- 5 (decision). deterministic gate: fix | suggest | escalate (SPEC §5 step 5) --
  # Decided before step 4a, which needs the tier; acted on after it.
  local gate tier gate_reason advisory
  gate="$(gate_decide "$verdict")"
  rr_set '.gate' "$gate"
  tier="$(printf '%s' "$gate" | jq -r '.tier')"
  gate_reason="$(printf '%s' "$gate" | jq -r '.reason')"
  advisory="$(printf '%s' "$gate" | jq -r '.advisory_flags | join(", ")')"

  # -- 4a. same root cause as an open fixsmith PR → link, don't open another ------
  # Separate incidents (e.g. several Sentry groups) often share one bug. Only a
  # key from the open-PR list counts, so a hallucinated key can't hide an incident.
  # Linking parks the incident, so it answers to the gate as well (SPEC §12):
  # a verdict below the suggestion floor is too unsure to link, and an incident
  # that passes the auto-fix bar is not parked behind a PR nobody vouches for
  # (a suggestion, or a run that escalated) — it gets its own reviewed fix.
  local dup dup_entry="" dup_status superseded=""
  dup="$(printf '%s' "$verdict" | jq -r '.duplicate_of')"
  if [ -n "$dup" ]; then
    dup_entry="$(printf '%s' "$open_runs" | jq -c --arg k "$dup" 'map(select(.key == $k)) | first // empty')"
    # The list predates the (minutes-long) investigate call, and the covering run
    # may have escalated since: judge it by its run record as it stands now.
    dup_status=""
    [ -z "$dup_entry" ] || dup_status="$(jq -r '.status // ""' "$(rr_path "$dup")" 2>/dev/null || printf '')"
    if [ -z "$dup_entry" ]; then
      log "WARN: phase-a: verdict names duplicate_of '$dup', which has no open fixsmith PR — ignoring it"
    elif ! printf '%s' "$verdict" | jq -e --argjson s "${SUGGEST_THRESHOLD:-0.4}" '.confidence >= $s' >/dev/null; then
      log "WARN: phase-a: verdict names duplicate_of '$dup' at confidence $(printf '%s' "$verdict" | jq -r '.confidence'), below SUGGEST_THRESHOLD — too unsure to link, handling $key on its own"
      dup_entry=""
    elif [ -z "$dup_status" ]; then
      log "WARN: phase-a: cannot read the run record of '$dup' — not linking to it, handling $key on its own"
      dup_entry=""
    elif [ "$tier" = "fix" ] && { [ "$dup_status" = "suggested" ] || [ "$dup_status" = "escalated" ]; }; then
      log "phase-a: $key passes the auto-fix bar and $dup's PR is not a reviewed fix (run status: $dup_status) — opening a fix instead of linking to it"
      superseded="$dup_entry"
      dup_entry=""
    else
      # The list was read before the (minutes-long) investigate call: re-check that
      # the covering PR is still open right before relying on it.
      # A failed lookup counts as not open: never link to a PR we can't confirm.
      local open_count
      open_count="$(gh_pr_list_open "${BRANCH_PREFIX}${dup}")" || open_count=0
      if [ "${open_count:-0}" = "0" ]; then
        log "WARN: phase-a: $dup's PR is closed or could not be confirmed open — handling $key on its own"
        dup_entry=""
      fi
    fi
    if [ -n "$dup_entry" ]; then
      local dup_pr incident_url
      dup_pr="$(printf '%s' "$dup_entry" | jq -r '.pr.url // .pr.number')"
      incident_url="$(jq -r '.url' "$STATE_DIR/incident.json")"
      log "phase-a: $key has the same root cause as $dup — linking to its PR $dup_pr instead of opening another"
      ensure_ticket "$key" "$STATE_DIR/incident.json" "$verdict"
      tid="$(rr_get '.ticket.id')"
      [ -z "$tid" ] || tracker::comment "$tid" "Same root cause as $dup — covered by its PR: $dup_pr" ||
        log "WARN: could not note the duplicate on ticket $tid"
      gh_pr_comment "$(printf '%s' "$dup_entry" | jq -r '.pr.number')" \
        "fixsmith: ${incident_url:-$key} ($key) has the same root cause, so this PR should resolve it too." ||
        log "WARN: could not note $key on PR $dup_pr"
      rr_set '.duplicate_of' "$(printf '%s' "$dup_entry" | jq -c '{key, pr}')"
      wt_cleanup "$key" "$branch"
      rr_set '.status' 'duplicate'
      trap - INT TERM
      trap run_lock_release EXIT
      log "phase-a: complete for $key → duplicate of $dup"
      return 0
    fi
  fi

  # -- 5 (action). escalate here; fix and suggest continue ----------------------
  if [ "$tier" = "escalate" ]; then
    log "phase-a: gate failed for $key: $gate_reason"
    ensure_ticket "$key" "$STATE_DIR/incident.json" "$verdict"
    wt_cleanup "$key" "$branch"
    escalate "phase A gate failed: $gate_reason"
  fi
  log "phase-a: gate passed for $key — tier $tier${advisory:+ (advisory risk flags: $advisory)}"

  # -- 6. ensure ticket ---------------------------------------------------------
  ensure_ticket "$key" "$STATE_DIR/incident.json" "$verdict"

  # -- 7. fix (judgment) + checks + optional VERIFY_CMD ---------------------------
  # A suggestion runs the same fix step, but its checks only inform the PR body:
  # it is a starting point for a human, not a change fixsmith vouches for.
  local task fix_out kind=verdict checks_note=""
  [ "$tier" = "suggest" ] && kind=suggestion
  task="$(printf '%s' "$verdict" | jq -c --arg kind "$kind" '{kind: $kind, verdict: .}')"
  fix_out="$(CC_CONTRACT_JQ="$(contract_jq_resolve)" CC_JSON_SCHEMA="$(contract_schema_resolve)" cc 'Read,Grep,Glob,Edit,Write' 20 \
    "$(fixsmith_root)/prompts/resolve_finding.md" TASK_JSON="$task")"
  if [ -z "$(git -C "$WT" status --porcelain)" ]; then
    escalate "no-op fix in phase A: $(printf '%s' "$fix_out" | jq -r '.notes' | head -c 200)"
  fi
  if [ "$tier" = "suggest" ]; then
    local check check_cmd
    for check in lint test; do
      check_cmd="${LINT_CMD:-}"
      [ "$check" = "test" ] && check_cmd="${TEST_CMD:-}"
      if [ -z "$check_cmd" ]; then
        checks_note+="- ${check}: not configured"$'\n'
      elif run_cmd_in_wt "$check" "$check_cmd"; then
        checks_note+="- ${check}: passed"$'\n'
      else
        checks_note+="- ${check}: **failed** (see \`$STATE_DIR/logs/$check.log\` on the fixsmith host)"$'\n'
      fi
    done
  else
    run_cmd_in_wt lint "${LINT_CMD:-}" || escalate "lint failed in phase A (see $STATE_DIR/logs/lint.log)"
    run_cmd_in_wt test "${TEST_CMD:-}" || escalate "tests failed in phase A (see $STATE_DIR/logs/test.log)"
    if [ -n "${VERIFY_CMD:-}" ]; then
      if ! run_cmd_in_wt verify "$VERIFY_CMD"; then
        log "phase-a: VERIFY_CMD failed — one corrective pass (SPEC §5 step 7)"
        task="$(jq -cn --argjson verdict "$verdict" \
          --rawfile vout "$STATE_DIR/logs/verify.log" \
          '{kind: "corrective", verdict: $verdict, verify_output: $vout}')"
        fix_out="$(CC_CONTRACT_JQ="$(contract_jq_resolve)" CC_JSON_SCHEMA="$(contract_schema_resolve)" cc 'Read,Grep,Glob,Edit,Write' 20 \
          "$(fixsmith_root)/prompts/resolve_finding.md" TASK_JSON="$task")"
        run_cmd_in_wt lint "${LINT_CMD:-}" || escalate "lint failed after corrective pass (see $STATE_DIR/logs/lint.log)"
        run_cmd_in_wt test "${TEST_CMD:-}" || escalate "tests failed after corrective pass (see $STATE_DIR/logs/test.log)"
        run_cmd_in_wt verify "$VERIFY_CMD" || escalate "VERIFY_CMD failed after corrective pass (see $STATE_DIR/logs/verify.log)"
      fi
    fi
  fi

  # -- 8. commit & push (bash owns side effects; SPEC §2) -------------------------
  # The subject is the verdict's purpose-built pr_title (§6.1), not a slice of
  # the resolve step's free-text notes — those are prose about the diff, and
  # cutting them at 72 chars shipped titles that ended mid-word (SPEC §12).
  local summary
  summary="$(pr_title_sanitize "$verdict" "$(jq -r '.title' "$STATE_DIR/incident.json")")"
  (cd "$WT" && git add -A && git commit -q -m "fix: $summary [$key]") ||
    die "phase-a: git commit failed in $WT"
  side_effect git -C "$WT" push -u origin "$branch"

  # -- 9. draft PR -----------------------------------------------------------------
  # TICKET_WHEN=pr: the ticket is created here, once the branch is pushed. The
  # branch now holds a commit, which a retry never touches (SPEC §12), so a
  # tracker failure must not stop the run: the PR opens without a ticket. In a
  # subshell because the adapter dies on failure; the ticket lands in run.json.
  (ensure_ticket "$key" "$STATE_DIR/incident.json" "$verdict" pr) ||
    log "WARN: phase-a: could not create the ticket for $key — opening the PR without one"
  local ticket_id ticket_url title body pr_url pr_number
  ticket_id="$(rr_get '.ticket.id')"
  ticket_url="$(rr_get '.ticket.url')"
  title="${PR_TITLE_PREFIX:-}${summary}"
  [ "$tier" = "suggest" ] && title="${PR_TITLE_PREFIX:-}[suggestion] ${summary}"
  local notice=""
  if [ "$tier" = "suggest" ]; then
    notice="## Suggested patch — not an auto-fix

fixsmith's gate kept this incident below the auto-fix bar (${gate_reason}).
This draft is a starting point for a human: check the root cause, then finish
or discard the patch. No automated review loop runs on it.

Checks on this patch:
${checks_note}
"
  fi
  if [ -n "$advisory" ]; then
    notice+="## ⚠ Needs careful review

The affected code touches risk-flagged areas: **${advisory}**. These flags are
advisory in this project's configuration, so fixsmith attempted the fix; review
it with that in mind.

"
  fi
  local related_line=""
  if [ -n "$superseded" ]; then
    related_line=$'\n'"- Same root cause as: $(printf '%s' "$superseded" | jq -r '.pr.url // "#\(.pr.number)"') ($(printf '%s' "$superseded" | jq -r '.key'), run status: $(printf '%s' "$superseded" | jq -r '.status'))"
  fi
  body="$(
    cat <<EOF
${notice}## What broke

$(printf '%s' "$verdict" | jq -r '.root_cause')

## What was done

$(printf '%s' "$fix_out" | jq -r '.notes')

## Links

- Incident: $(jq -r '.url' "$STATE_DIR/incident.json")
- Ticket: ${ticket_id:-none}${ticket_url:+ (${ticket_url})}${related_line}

_Draft PR opened by fixsmith for ${key}; merging stays a human decision._
EOF
  )"
  pr_url="$(gh_pr_create "$BASE_BRANCH" "$branch" "$title" "$body")"
  pr_number="${pr_url##*/}"
  [[ "$pr_number" =~ ^[0-9]+$ ]] || pr_number=0
  rr_set '.pr' "$(jq -n --argjson n "$pr_number" --arg u "$pr_url" '{number: $n, url: $u}')"

  # -- 9a. ticket ↔ PR: link the PR from the ticket, optional group ping ------------
  ticket_after_pr "$STATE_DIR/incident.json" "$pr_url"

  # -- 10. labels; request review (fix) or stop (suggest) ----------------------------
  if [ "$tier" = "suggest" ] && [ -n "${SUGGEST_LABEL-fixsmith:suggestion}" ]; then
    gh_pr_add_label "${pr_url:-$pr_number}" "${SUGGEST_LABEL-fixsmith:suggestion}"
  fi
  if [ -n "$advisory" ] && [ -n "${REVIEW_LABEL-fixsmith:careful-review}" ]; then
    gh_pr_add_label "${pr_url:-$pr_number}" "${REVIEW_LABEL-fixsmith:careful-review}"
  fi
  if [ "$tier" = "suggest" ]; then
    rr_set '.status' 'suggested'
  else
    gh_pr_comment "${pr_url:-$pr_number}" "@coderabbitai review"
    rr_set '.status' 'awaiting_review'
  fi
  # Tell the weaker PR that shares this root cause where the reviewed fix is.
  if [ -n "$superseded" ]; then
    gh_pr_comment "$(printf '%s' "$superseded" | jq -r '.pr.number')" \
      "fixsmith: $key has the same root cause and passed the auto-fix bar — see ${pr_url:-its draft PR}, which may supersede this one." ||
      log "WARN: could not note $key on PR #$(printf '%s' "$superseded" | jq -r '.pr.number')"
  fi
  # Human reviewers last: best-effort, and never ahead of the CodeRabbit trigger.
  if [ -n "${PR_REVIEWERS:-}" ]; then
    gh_pr_request_reviewers "$pr_number" "$PR_REVIEWERS"
  fi
  # No longer in flight — disarm before returning, since `run` calls this
  # in-process and would otherwise carry the trap into phase-b.
  trap - INT TERM
  trap run_lock_release EXIT
  log "phase-a: complete for $key → $(rr_get '.status') (pr: ${pr_url:-dry-run})"
}

# findings_add_fingerprints — stdin: [{id,path,line,body},…] → same items plus
# a bash-computed §6.2 fingerprint. Fingerprints are owned by bash, never by
# the model, so the oscillation digest stays deterministic (SPEC §12).
findings_add_fingerprints() {
  local arr out item path line body fp
  arr="$(cat)"
  out='[]'
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    path="$(printf '%s' "$item" | jq -r '.path // "summary"')"
    line="$(printf '%s' "$item" | jq -r '.line // 0')"
    body="$(printf '%s' "$item" | jq -r '.body // ""')"
    fp="$(fingerprint "$path" "$line" "$body")"
    out="$(printf '%s' "$out" | jq --argjson i "$item" --arg fp "$fp" '. + [$i + {fingerprint: $fp}]')"
  done < <(printf '%s' "$arr" | jq -c '.[]?')
  printf '%s' "$out"
}

# wait_for_coderabbit <pr> — SPEC §5: poll gh pr view every POLL_INTERVAL_SEC
# up to REVIEW_TIMEOUT_MIN for coderabbitai activity newer than the last
# pushed commit; a "Review skipped / Bot user detected" message triggers one
# explicit @coderabbitai review request; timeout escalates.
#
# PHASE_B_NO_WAIT=1 (`phase-b --no-wait`) checks once instead of polling: when
# no review has landed and the deadline has not passed, it logs and exits 0,
# leaving the run where the next scheduled tick picks it up. The deadline is then
# measured from the last pushed commit rather than from process start, since no
# single process lives long enough to see it (SPEC §12).
wait_for_coderabbit() {
  local pr="$1" since deadline payload posted_retrigger=0
  local arrived_jq skip_jq
  # Not every CodeRabbit comment is a review. It acknowledges our own
  # `@coderabbitai review` request at once ("Actions performed — Review
  # triggered"), and posts a "review in progress" placeholder before the real
  # walkthrough. Counting either as arrival sent triage in before any finding
  # existed — an empty fix_now, `@coderabbitai resolve`, and a "clean" review
  # that never happened. Rate-limit notices are likewise not a review.
  # Only issue comments are filtered, and only by CodeRabbit's own notice
  # markers: a submitted review is always a review, and a finding that merely
  # quotes one of these phrases must not hide it.
  # shellcheck disable=SC2016 # $since is a jq --argjson variable, not shell
  arrived_jq='def notice:
      test("auto-generated reply by CodeRabbit|auto-generated comment: review in progress by coderabbit|auto-generated comment: rate limited by coderabbit|Review skipped|Bot user detected"; "i")
      or test("(?m)^[> ]*#+ *Rate limit exceeded");
    def mine: ((.author.login) // "") | startswith("coderabbitai");
    def newer: ((.submittedAt // .createdAt // "1970-01-01T00:00:00Z") | fromdateiso8601) > $since;
    ([.reviews[]? | select(mine and newer)]
      + [.comments[]? | select(mine and newer and ((.body // "") | notice | not))])
    | length > 0'
  # A skip notice needs a retrigger only while no `@coderabbitai review` request
  # has been posted after it. Reading that from the PR (not a process flag)
  # keeps it to one request per skip across scheduled ticks, too.
  # shellcheck disable=SC2016 # $since is a jq --argjson variable, not shell
  skip_jq='def ts: ((.createdAt // "1970-01-01T00:00:00Z") | fromdateiso8601);
    ([.comments[]?
      | select(((.author.login) // "") | startswith("coderabbitai"))
      | select((.body // "") | test("Review skipped|Bot user detected"))
      | ts | select(. > $since)] | max) as $skip
    | $skip != null
      and ([.comments[]?
        | select(((.author.login) // "") | startswith("coderabbitai") | not)
        | select((.body // "") | test("^\\s*@coderabbitai review\\s*$"))
        | ts | select(. >= $skip)] | length) == 0'
  since="$(git -C "$WT" log -1 --format=%ct)"
  if [ "${PHASE_B_NO_WAIT:-0}" = "1" ]; then
    deadline=$((since + REVIEW_TIMEOUT_MIN * 60))
    log "phase-b: checking CodeRabbit on PR #$pr once (deadline ${REVIEW_TIMEOUT_MIN}m after the last push)"
  else
    deadline=$(($(date +%s) + REVIEW_TIMEOUT_MIN * 60))
    log "phase-b: waiting for CodeRabbit on PR #$pr (timeout ${REVIEW_TIMEOUT_MIN}m)"
  fi
  while :; do
    payload="$(gh pr view "$pr" -R "$(gh_repo)" --json reviews,comments)"
    if printf '%s' "$payload" | jq -e --argjson since "$since" "$arrived_jq" >/dev/null; then
      log "phase-b: review activity detected on PR #$pr"
      return 0
    fi
    # posted_retrigger covers this process (DRY_RUN posts nothing, and GitHub
    # may lag); skip_jq covers earlier ticks, by reading our request off the PR.
    if [ "$posted_retrigger" = "0" ] &&
      printf '%s' "$payload" | jq -e --argjson since "$since" "$skip_jq" >/dev/null; then
      log "phase-b: CodeRabbit skipped the bot-authored push — requesting review explicitly"
      gh_pr_comment "$pr" "@coderabbitai review"
      posted_retrigger=1
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      escalate "review timeout after ${REVIEW_TIMEOUT_MIN}m on PR #$pr"
    fi
    if [ "${PHASE_B_NO_WAIT:-0}" = "1" ]; then
      log "phase-b: no review on PR #$pr yet — leaving it for the next run (--no-wait)"
      exit 0
    fi
    sleep "$POLL_INTERVAL_SEC"
  done
}

# collect_findings <pr> — merge the three triage data sources (SPEC §5):
# REST inline comments, GraphQL unresolved reviewThreads, summary comment.
#
# The REST list returns every CodeRabbit inline comment ever posted, including
# ones whose thread has since been resolved (CodeRabbit resolves a thread once a
# push addresses it). Passing those through put round-1 findings back in front
# of round-2 triage, where re-queuing an already-fixed item ends in a no-op fix
# or an oscillation escalation. So the thread query runs first, and inline
# comments that root a resolved thread are dropped (SPEC §12).
collect_findings() {
  local pr="$1" inline threads_raw threads resolved_ids summary query
  # shellcheck disable=SC2016 # $owner/$repo/$pr are GraphQL variables, not shell
  query='query($owner: String!, $repo: String!, $pr: Int!) { repository(owner: $owner, name: $repo) { pullRequest(number: $pr) { reviewThreads(first: 100) { nodes { isResolved comments(first: 10) { nodes { databaseId path line body author { login } } } } } } } }'
  threads_raw="$(gh api graphql -f query="$query" \
    -f owner="$GITHUB_ORG" -f repo="$GITHUB_REPO" -F pr="$pr")"
  resolved_ids="$(printf '%s' "$threads_raw" | jq -c '[.data.repository.pullRequest.reviewThreads.nodes[]?
    | select(.isResolved == true) | .comments.nodes[0].databaseId // empty]')"
  threads="$(printf '%s' "$threads_raw" |
    jq '[.data.repository.pullRequest.reviewThreads.nodes[]?
      | select(.isResolved == false)
      | (.comments.nodes[0] // {})
      | {id: (.databaseId // 0), path: (.path // "thread"), line: (.line // 0), body: (.body // "")}]' |
    findings_add_fingerprints)"
  inline="$(gh api "repos/$(gh_repo)/pulls/$pr/comments" --paginate |
    jq -s --argjson resolved "$resolved_ids" 'add // [] | [.[]
      | select((.user.login // "") | startswith("coderabbitai"))
      | select(.in_reply_to_id == null)
      | select(.id as $id | $resolved | index($id) | not)
      | {id: .id, path: (.path // "summary"), line: (.line // .original_line // 0), body: (.body // "")}]' |
    findings_add_fingerprints)"
  summary="$(gh api "repos/$(gh_repo)/issues/$pr/comments" --paginate |
    jq -s 'add // [] | [.[]
      | select((.user.login // "") | startswith("coderabbitai"))
      | {id: .id, path: "summary", line: 0, body: (.body // "")}]
      | if length > 0 then [last] else [] end' |
    findings_add_fingerprints)"
  jq -n --argjson inline "$inline" --argjson threads "$threads" --argjson summary "$summary" \
    '{inline_comments: $inline, unresolved_threads: $threads, summary_comments: $summary}'
}

# ack_replies <pr> <lanes-json> — reply to each ack item via gh api,
# idempotent per fingerprint through an HTML marker in the reply body
# (SPEC §12); skipped when a reply with that marker already exists.
ack_replies() {
  local pr="$1" lanes="$2" existing item fp cid reply marker
  existing="$(gh api "repos/$(gh_repo)/pulls/$pr/comments" --paginate | jq -s 'add // []')"
  local -a acks
  mapfile -t acks < <(printf '%s' "$lanes" | jq -c '.ack[]')
  for item in "${acks[@]}"; do
    [ -n "$item" ] || continue
    fp="$(printf '%s' "$item" | jq -r '.fingerprint')"
    cid="$(printf '%s' "$item" | jq -r '.comment_id // 0')"
    reply="$(printf '%s' "$item" | jq -r '.reply')"
    marker="<!-- fixsmith:ack:$fp -->"
    if [ "$cid" = "0" ] || [ "$cid" = "null" ]; then
      log "phase-b: ack for $fp has no inline comment — skipping reply"
      continue
    fi
    if printf '%s' "$existing" | jq -e --arg m "$marker" 'any(.[]; (.body // "") | contains($m))' >/dev/null; then
      log "phase-b: ack already posted for $fp — skipping"
      continue
    fi
    side_effect gh api --method POST "repos/$(gh_repo)/pulls/$pr/comments/$cid/replies" \
      -f body="$reply"$'\n\n'"$marker"
  done
}

cmd_phase_b() { # <key> — SPEC §5 Phase B: resumable, bounded wait/triage/fix loop
  local key="$1"
  require_env PROJECT_PATH GITHUB_ORG GITHUB_REPO BASE_BRANCH BRANCH_PREFIX \
    MODEL CALL_TIMEOUT BUDGET_USD_PER_CALL BUDGET_USD_PER_RUN \
    MAX_ROUNDS POLL_INTERVAL_SEC REVIEW_TIMEOUT_MIN
  profile_load
  tracker_load

  local run_file status pr_number branch
  run_file="$(rr_path "$key")"
  [ -f "$run_file" ] || die "phase-b: no run record for $key — run phase-a first"
  rr_init "$key"
  STATE_DIR="$(_abspath "$(dirname "$run_file")")"
  mkdir -p "$STATE_DIR/logs"
  status="$(rr_get '.status')"
  case "$status" in
    awaiting_review | resolving) ;;
    *)
      log "phase-b: status is '$status' — nothing to do for $key"
      exit 0
      ;;
  esac
  pr_number="$(rr_get '.pr.number')"
  if [ "$pr_number" = "0" ] || [ "$pr_number" = "null" ]; then
    die "phase-b: no PR recorded for $key (phase A must complete in real mode first)"
  fi
  # A human may have closed or merged the PR (e.g. closing a duplicate). Stop
  # there instead of triaging and pushing to a PR nobody will merge.
  local pr_state
  pr_state="$(gh_pr_state "$pr_number")"
  case "$pr_state" in
    CLOSED)
      escalate__record "PR #$pr_number was closed without merging — review loop stopped"
      exit 0
      ;;
    MERGED)
      log "phase-b: PR #$pr_number is already merged — nothing left to review for $key"
      rr_set '.status' 'done'
      exit 0
      ;;
  esac
  branch="${BRANCH_PREFIX}${key}"
  WT="$(wt_ensure "$key" "$branch")"
  rr_set '.status' 'resolving'

  local round prev_digest
  round="$(rr_get '.rounds | length')"
  prev_digest="$(rr_get '(.rounds | last | .digest) // ""')"

  while [ "$round" -lt "$MAX_ROUNDS" ]; do
    local n=$((round + 1))
    wait_for_coderabbit "$pr_number"

    local findings lanes
    findings="$(collect_findings "$pr_number")"
    printf '%s\n' "$findings" >"$STATE_DIR/logs/findings-round-$n.json"
    lanes="$(CC_CONTRACT_JQ="$(contract_jq_lanes)" CC_JSON_SCHEMA="$(contract_schema_lanes)" cc 'Read,Bash(gh api *),Bash(gh pr view *)' 10 \
      "$(fixsmith_root)/prompts/triage_review.md" \
      FINDINGS_JSON="$findings" PR_NUMBER="$pr_number")"

    # escalate lane: never auto-fixed, stop immediately and loudly (SPEC §12)
    if [ "$(printf '%s' "$lanes" | jq '.escalate | length')" != "0" ]; then
      escalate "review escalation: $(printf '%s' "$lanes" | jq -r '[.escalate[].reason] | unique | join(", ")')"
    fi

    # clean exit: nothing actionable → ack, resolve threads, → reporting
    if [ "$(printf '%s' "$lanes" | jq '.fix_now | length')" = "0" ]; then
      ack_replies "$pr_number" "$lanes"
      gh_pr_comment "$pr_number" "@coderabbitai resolve"
      rr_set '.status' 'reporting'
      log "phase-b: no remaining actionable findings after $round round(s) → reporting"
      return 0
    fi

    local round_digest
    round_digest="$(printf '%s' "$lanes" | jq -r '.fix_now[].fingerprint' | digest)"
    if [ "$round_digest" = "$prev_digest" ]; then
      escalate "oscillation: round $n produced the same fix_now set as round $round"
    fi

    local -a items
    mapfile -t items < <(printf '%s' "$lanes" | jq -c '.fix_now[]')
    local item task fix_out
    for item in "${items[@]}"; do
      task="$(jq -cn --argjson f "$item" '{kind: "finding", finding: $f}')"
      fix_out="$(CC_CONTRACT_JQ="$(contract_jq_resolve)" CC_JSON_SCHEMA="$(contract_schema_resolve)" cc 'Read,Grep,Glob,Edit,Write' 20 \
        "$(fixsmith_root)/prompts/resolve_finding.md" TASK_JSON="$task")"
      log "phase-b: $(printf '%s' "$item" | jq -r '.fingerprint') → $(printf '%s' "$fix_out" | jq -r '.notes' | head -c 120)"
    done

    if [ -z "$(git -C "$WT" status --porcelain)" ]; then
      escalate "no-op fix in round $n"
    fi
    run_cmd_in_wt lint "${LINT_CMD:-}" || escalate "lint failed in round $n (see $STATE_DIR/logs/lint.log)"
    run_cmd_in_wt test "${TEST_CMD:-}" || escalate "tests failed in round $n (see $STATE_DIR/logs/test.log)"

    (cd "$WT" && git add -A && git commit -q -m "fix: address review round $n [$key]") ||
      die "phase-b: git commit failed in round $n"
    side_effect git -C "$WT" push origin "$branch"

    rr_append_round "$(jq -cn --argjson n "$n" --arg digest "$round_digest" \
      --argjson fixed "$(printf '%s' "$lanes" | jq '.fix_now | length')" \
      --argjson acked "$(printf '%s' "$lanes" | jq '.ack | length')" \
      --arg commit "$(git -C "$WT" rev-parse HEAD)" \
      '{n: $n, digest: $digest, fixed: $fixed, acked: $acked, commit: $commit}')"
    prev_digest="$round_digest"
    round=$n
  done
  escalate "max rounds ($MAX_ROUNDS) reached on PR #$pr_number"
}

# scan_report_pending — list runs waiting on review so a scheduler (cron,
# a Claude Code /loop) knows which phase-b invocations to make next.
scan_report_pending() {
  local state_root f status eid
  state_root="${STATE_ROOT:-$(fixsmith_root)/state}"
  for f in "$state_root"/*/run.json; do
    [ -f "$f" ] || continue
    status="$(jq -r '.status' "$f")"
    case "$status" in
      awaiting_review | resolving)
        eid="$(jq -r '.incident.external_id' "$f")"
        log "scan: pending review → ./bin/pipeline.sh phase-b $eid"
        ;;
    esac
  done
}

# cmd_scan [source] — v1.1 discovery sweep (SPEC §5): list matching incidents
# via the source adapter, run phase-a per ref in a CHILD process (phase-a
# legitimately exits on idempotent skips and escalations). Escalations are
# controlled outcomes and do not fail the sweep; hard failures are logged,
# the sweep continues, and the sweep exits 1 at the end (SPEC §12).
#
# Sources: sentry (SCAN_QUERY over SENTRY_PROJECT) or slack (the incident links
# in the newest triage post in SLACK_TRIAGE_CHANNEL, in the post's order; refs
# are URLs, so phase-a routes each to its own source adapter).
#
# SCAN_MAX_PER_SWEEP caps the incidents a sweep *works on* (a phase-a child, so
# model calls), not the ones it lists: the adapter is asked for up to
# SCAN_LIST_LIMIT refs (default 100), and refs that need nothing — a run record
# phase-a would not re-enter — are passed over without counting. Capping the
# list instead starved the queue: with a cap of 1-2 the same handled incidents
# sat at the head of every sweep and nothing behind them was ever reached
# (SPEC §12).
#
# Runs that already escalated are skipped unless SCAN_RETRY_ESCALATED=1: a
# recurring sweep would otherwise re-investigate every escalated incident on
# every tick — a paid call each time, for a gate that will most likely fail the
# same way. An explicit `phase-a <ref>` still retries them (SPEC §12).
#
# A `duplicate` run follows the PR that covers it, not that setting: while the
# PR is open or merged the incident stays linked; once it was closed without
# merging nothing covers the incident any more, so the sweep investigates it
# again.
cmd_scan() {
  local src="${1:-sentry}" cap="${SCAN_MAX_PER_SWEEP:-5}" fetch="${SCAN_LIST_LIMIT:-100}"
  local refs_json what post_json post_ts=""
  [[ "$cap" =~ ^[0-9]+$ ]] || die "scan: SCAN_MAX_PER_SWEEP must be a number, got: $cap"
  [[ "$fetch" =~ ^[0-9]+$ ]] || die "scan: SCAN_LIST_LIMIT must be a number, got: $fetch"
  [ "$fetch" -ge "$cap" ] || fetch="$cap"
  case "$src" in
    sentry)
      require_env SENTRY_ORG SENTRY_PROJECT SENTRY_AUTH_TOKEN
      local query="${SCAN_QUERY:-is:unresolved}"
      what="query '$query'"
      refs_json="$("$(fixsmith_root)/adapters/source/sentry.sh" --list "$query" "$fetch")" ||
        die "scan: listing issues failed"
      ;;
    slack)
      require_env SLACK_BOT_TOKEN SLACK_TRIAGE_CHANNEL
      what="the triage post in $SLACK_TRIAGE_CHANNEL"
      post_json="$("$(fixsmith_root)/adapters/source/slack.sh" --post "$fetch")" ||
        die "scan: reading the triage post failed"
      post_ts="$(printf '%s' "$post_json" | jq -r '.ts')"
      refs_json="$(printf '%s' "$post_json" | jq -c '.refs')"
      ;;
    *) die "scan: unsupported source '$src' (sentry|slack)" ;;
  esac
  local -a refs
  mapfile -t refs < <(printf '%s' "$refs_json" | jq -r '.[]')
  if [ "${#refs[@]}" -eq 0 ]; then
    log "scan: no issues matched $what — nothing to do"
    return 0
  fi
  # A full list means the source may hold more than we asked for — ${#refs[@]}
  # is then what we took, never what matched.
  if [ "${#refs[@]}" -ge "$fetch" ]; then
    log "scan: listed the first ${#refs[@]} issue(s) from $what — SCAN_LIST_LIMIT=$fetch reached, more may match"
  else
    log "scan: ${#refs[@]} issue(s) matched $what (this is the full set)"
  fi
  local ref rc ok=0 escalated=0 failed=0 skipped=0 handled=0 taken=0 left=0
  local ref_key run_file run_status dup_pr dup_state
  local -a src_args
  for ref in "${refs[@]}"; do
    if ! ref_key="$(scan_ref_key "$src" "$ref")"; then
      failed=$((failed + 1))
      log "WARN: scan: cannot derive an incident key for $ref — skipping it"
      continue
    fi
    run_file="$(rr_path "$ref_key")"
    if [ -f "$run_file" ]; then
      run_status="$(jq -r '.status' "$run_file")"
      case "$run_status" in
        escalated)
          if [ "${SCAN_RETRY_ESCALATED:-0}" != "1" ]; then
            log "scan: $ref already escalated ($(jq -r '.escalation.reason // "?"' "$run_file" | head -c 120)) — skipping; set SCAN_RETRY_ESCALATED=1 or run phase-a to retry"
            skipped=$((skipped + 1))
            continue
          fi
          ;;
        duplicate)
          dup_pr="$(jq -r '.duplicate_of.pr.number // 0' "$run_file")"
          dup_state=""
          if [ "$taken" -ge "$cap" ]; then # no lookup for a ref this sweep cannot take anyway
            skipped=$((skipped + 1))
            continue
          fi
          [ "$dup_pr" = "0" ] || dup_state="$(gh_pr_state "$dup_pr")"
          if [ "$dup_state" = "CLOSED" ]; then
            log "scan: $ref was linked to PR #$dup_pr ($(jq -r '.duplicate_of.key // "?"' "$run_file")), which was closed without merging — investigating it again"
          else
            [ -n "$dup_state" ] ||
              log "WARN: scan: could not read the state of PR #$dup_pr, which covers $ref — leaving it linked"
            log "scan: $ref already duplicate ($(jq -r '.duplicate_of.key // "?"' "$run_file"), PR #$dup_pr ${dup_state:-state unknown}) — skipping; run phase-a to retry"
            skipped=$((skipped + 1))
            continue
          fi
          ;;
        *)
          # phase-a would exit at its idempotency gate: nothing to work on.
          handled=$((handled + 1))
          continue
          ;;
      esac
    fi
    if [ "$taken" -ge "$cap" ]; then
      left=$((left + 1))
      continue
    fi
    taken=$((taken + 1))
    log "scan: processing $ref"
    src_args=()
    [ "$src" = "slack" ] || src_args=(--source "$src")
    rc=0
    "$BIN_DIR/pipeline.sh" phase-a "$ref" ${src_args[@]+"${src_args[@]}"} || rc=$?
    case "$rc" in
      0) ok=$((ok + 1)) ;;
      2) escalated=$((escalated + 1)) ;;
      *)
        failed=$((failed + 1))
        log "WARN: scan: phase-a failed for $ref (exit $rc) — continuing with the next issue"
        ;;
    esac
  done
  [ "$left" -eq 0 ] ||
    log "scan: SCAN_MAX_PER_SWEEP=$cap reached — $left more issue(s) wait for the next sweep"
  log "scan: sweep complete — ok: $ok, escalated: $escalated, failed: $failed, skipped (escalated earlier): $skipped, already handled: $handled"
  if [ "$src" = "slack" ] && [ "${SLACK_TRIAGE_REPLY:-0}" = "1" ] && [ -n "$post_ts" ]; then
    slack_triage_reply "$post_ts" "${refs[@]}" ||
      log "WARN: scan: posting the summary to the triage thread failed — will retry next sweep"
  fi
  scan_report_pending
  [ "$failed" -eq 0 ] || exit 1
}

scan_ref_key() { # <scan-source> <ref> → incident key (slack refs carry their own source)
  local src="$1" ref="$2"
  [ "$src" = "slack" ] && src="$(src_detect "$ref")"
  incident_key "$src" "$(src_external_id "$src" "$ref")"
}

# cmd_tick — one pass of continuous operation, for a scheduler (a Claude app
# scheduled task, cron, a /loop). Everything is a child process so one run's
# exit (an escalation, a crash) never stops the pass; phase-b uses --no-wait so
# the pass stays short, and the per-key lock makes overlapping ticks harmless.
#   1. scan (SCAN_SOURCE) → phase-a for new incidents
#   2. phase-b --no-wait for every run awaiting or in review
#   3. report for every run whose review finished
# Exit 0 when every child ended in a controlled state (0, or 2 = escalated),
# 1 when any crashed. Bash owns this loop, so the scheduled prompt only has to
# start it and relay the log (SPEC §2.1, §12).
cmd_tick() {
  local state_root f status eid src rc failed=0 advanced=0 reported=0
  state_root="${STATE_ROOT:-$(fixsmith_root)/state}"
  log "tick: scan (${SCAN_SOURCE:-sentry})"
  rc=0
  "$BIN_DIR/pipeline.sh" scan || rc=$?
  [ "$rc" -eq 0 ] || {
    failed=$((failed + 1))
    log "WARN: tick: scan exited $rc — continuing with runs already in flight"
  }
  for f in "$state_root"/*/run.json; do
    [ -f "$f" ] || continue
    status="$(jq -r '.status' "$f")"
    eid="$(jq -r '.incident.external_id' "$f")"
    src="$(jq -r '.incident.source' "$f")"
    if [ -z "$eid" ] || [ -z "$src" ]; then continue; fi
    case "$status" in
      awaiting_review | resolving)
        if [ "$(jq -r '.pr.number' "$f")" = "0" ]; then
          log "tick: $eid has no PR recorded (a DRY_RUN phase A) — skipping phase-b"
          continue
        fi
        rc=0
        "$BIN_DIR/pipeline.sh" phase-b "$eid" --source "$src" --no-wait || rc=$?
        advanced=$((advanced + 1))
        ;;
      *) continue ;;
    esac
    case "$rc" in
      0 | 2) ;;
      *)
        failed=$((failed + 1))
        log "WARN: tick: phase-b failed for $eid (exit $rc)"
        ;;
    esac
  done
  # A second pass, so a review that finished in step 2 is reported this tick.
  for f in "$state_root"/*/run.json; do
    [ -f "$f" ] || continue
    [ "$(jq -r '.status' "$f")" = "reporting" ] || continue
    eid="$(jq -r '.incident.external_id' "$f")"
    src="$(jq -r '.incident.source' "$f")"
    rc=0
    "$BIN_DIR/pipeline.sh" report "$eid" --source "$src" || rc=$?
    reported=$((reported + 1))
    [ "$rc" -eq 0 ] || {
      failed=$((failed + 1))
      log "WARN: tick: report failed for $eid (exit $rc)"
    }
  done
  log "tick: complete — reviews checked: $advanced, reports: $reported, failures: $failed"
  [ "$failed" -eq 0 ] || exit 1
}

html_escape() { # stdin → stdout with & < > " escaped for HTML contexts
  sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

# render_report <narrative-json> — substitute templates/report.html from
# run.json + the §6.4 narrative and print the page. Only the explicit
# placeholder list is resolved; all prose is HTML-escaped.
render_report() {
  local narrative="$1"
  local key incident_title incident_url root_cause pr_url pr_number
  local ticket_id ticket_url cost calls problem fix_summary review_summary rows
  key="$(rr_get '.incident.key')"
  incident_url="$(rr_get '.incident.url' | html_escape)"
  incident_title="$(jq -r '.title // ""' "$STATE_DIR/incident.json" | html_escape)"
  root_cause="$(rr_get '.verdict.root_cause // ""' | html_escape)"
  pr_url="$(rr_get '.pr.url' | html_escape)"
  pr_number="$(rr_get '.pr.number')"
  ticket_id="$(rr_get '.ticket.id' | html_escape)"
  ticket_url="$(rr_get '.ticket.url' | html_escape)"
  cost="$(rr_get '.budget.usd_spent')"
  calls="$(rr_get '.budget.calls')"
  problem="$(printf '%s' "$narrative" | jq -r '.problem' | html_escape)"
  fix_summary="$(printf '%s' "$narrative" | jq -r '.fix_summary' | html_escape)"
  review_summary="$(printf '%s' "$narrative" | jq -r '.review_summary' | html_escape)"
  rows="$(rr_get '.rounds[] | "    <tr><td>\(.n)</td><td>\(.fixed)</td><td>\(.acked)</td><td><code>\(.commit[0:10])</code></td></tr>"')"
  [ -n "$rows" ] || rows='    <tr><td colspan="4">No review rounds — the first review was clean.</td></tr>'
  # shellcheck disable=SC2016 # the single-quoted list is envsubst's explicit placeholder allowlist
  env \
    INCIDENT_KEY="$key" \
    INCIDENT_TITLE="$incident_title" \
    INCIDENT_URL="$incident_url" \
    PROBLEM="$problem" \
    ROOT_CAUSE="$root_cause" \
    FIX_SUMMARY="$fix_summary" \
    REVIEW_SUMMARY="$review_summary" \
    ROUNDS_TABLE_ROWS="$rows" \
    PR_URL="$pr_url" \
    PR_NUMBER="$pr_number" \
    TICKET_ID="$ticket_id" \
    TICKET_URL="$ticket_url" \
    COST_USD="$cost" \
    CALLS="$calls" \
    envsubst '${INCIDENT_KEY} ${INCIDENT_TITLE} ${INCIDENT_URL} ${PROBLEM} ${ROOT_CAUSE} ${FIX_SUMMARY} ${REVIEW_SUMMARY} ${ROUNDS_TABLE_ROWS} ${PR_URL} ${PR_NUMBER} ${TICKET_ID} ${TICKET_URL} ${COST_USD} ${CALLS}' \
    <"$(fixsmith_root)/templates/report.html"
}

cmd_report() { # <key> — SPEC §5 Report: render from run.json, deliver, → done
  local key="$1"
  require_env MODEL CALL_TIMEOUT BUDGET_USD_PER_CALL BUDGET_USD_PER_RUN
  tracker_load

  local run_file status
  run_file="$(rr_path "$key")"
  [ -f "$run_file" ] || die "report: no run record for $key — nothing to report on"
  rr_init "$key"
  STATE_DIR="$(_abspath "$(dirname "$run_file")")"
  status="$(rr_get '.status')"
  case "$status" in
    reporting) ;;
    done)
      log "report: already done for $key — nothing to do"
      exit 0
      ;;
    *)
      die "report: run status is '$status' (expected 'reporting') — finish phase-b first"
      ;;
  esac

  # write_report reads run.json/incident.json by absolute path; prefer the
  # worktree as cwd when it still exists (SPEC §3), else the state dir.
  local wt
  wt="$(wt_path "$key")"
  if [ -d "$wt" ]; then WT="$wt"; else WT="$STATE_DIR"; fi

  local narrative
  narrative="$(CC_CONTRACT_JQ="$(contract_jq_report)" CC_JSON_SCHEMA="$(contract_schema_report)" cc 'Read,Write' 8 \
    "$(fixsmith_root)/prompts/write_report.md" \
    RUN_JSON="$run_file" INCIDENT_JSON="$STATE_DIR/incident.json")"

  render_report "$narrative" >"$STATE_DIR/report.html.tmp"
  mv "$STATE_DIR/report.html.tmp" "$STATE_DIR/report.html"
  rr_set '.report' "$(jq -n --arg p "$STATE_DIR/report.html" '{path: $p, delivered: false}')"
  log "report: rendered $STATE_DIR/report.html"

  # deliver: ticket attachment + one-paragraph PR comment (SPEC §5 Report)
  local ticket_id pr_number pr_url summary delivered=0
  ticket_id="$(rr_get '.ticket.id')"
  pr_number="$(rr_get '.pr.number')"
  pr_url="$(rr_get '.pr.url')"
  summary="fixsmith report — $(printf '%s' "$narrative" | jq -r '.fix_summary') (full report attached to the ticket)"
  if [ -n "$ticket_id" ]; then
    if tracker::attach_file "$ticket_id" "$STATE_DIR/report.html"; then
      delivered=1
    else
      log "WARN: report attachment to ticket $ticket_id failed"
    fi
  else
    log "report: no ticket bound — skipping attachment"
  fi
  if [ "$pr_number" != "0" ] && [ "$pr_number" != "null" ]; then
    if gh_pr_comment "${pr_url:-$pr_number}" "$summary"; then
      delivered=1
    else
      log "WARN: report PR comment failed"
    fi
  else
    log "report: no PR recorded — skipping PR comment"
  fi
  [ "$delivered" = "1" ] && rr_set '.report.delivered' 'true'
  rr_set '.status' 'done'
  log "report: complete for $key → done"
}

cmd_reset() { # <key> <branch> — unstick a run stranded mid-flight by a crash
  local key="$1" branch="$2" run_file status
  run_file="$(rr_path "$key")"
  [ -f "$run_file" ] || die "reset: no run record for $key"
  rr_init "$key"
  status="$(rr_get '.status')"
  # Only a crashed in-flight run is reset's business. The other statuses each
  # have a correct next step, and quietly rewinding them would duplicate work
  # that already happened (SPEC §12).
  case "$status" in
    phase_a | resolving | reporting) ;;
    escalated | duplicate)
      log "reset: $key is already $status — phase-a will retry it as-is; nothing to do"
      return 0
      ;;
    awaiting_review)
      die "reset: $key has an open PR (#$(rr_get '.pr.number')) — run phase-b, do not reset"
      ;;
    done | suggested)
      die "reset: $key is $status — refusing to rewind a completed run"
      ;;
    *) die "reset: $key has unrecognised status '$status'" ;;
  esac
  log "reset: $key is stranded at '$status' — recording an escalation so phase-a can re-enter it"
  wt_cleanup "$key" "$branch" || log "WARN: worktree cleanup failed during reset"
  escalate__record "reset by operator from a stranded '$status' run"
  log "reset: $key → escalated; re-run phase-a (or the next scan sweep) to retry it"
  # State is never deleted here (CLAUDE.md): the incident, verdict, rounds and
  # accumulated cost stay on the record, so a reset run keeps its history.
}

cmd_status() { # <key> — print a run.json summary (SPEC §5)
  local key="$1" run_file state_dir
  run_file="$(rr_path "$key")"
  state_dir="$(dirname "$run_file")"
  if [ -f "$run_file" ]; then
    jq -r '
      "key:      " + .incident.key,
      "status:   " + .status,
      "ticket:   " + (if .ticket.id != "" then .ticket.id + " " + .ticket.url else "-" end),
      "pr:       " + (if .pr.number != 0 then "#" + (.pr.number | tostring) + " " + .pr.url else "-" end),
      "rounds:   " + (.rounds | length | tostring),
      "budget:   $" + (.budget.usd_spent | tostring) + " over " + (.budget.calls | tostring) + " call(s)",
      "escalate: " + (if .escalation == null then "-" else .escalation.reason end)
    ' "$run_file"
  elif [ -f "$state_dir/incident.json" ]; then
    log "status: incident fetched for $key but no run started yet"
    jq -r '
      "key:      " + .key,
      "title:    " + .title,
      "url:      " + .url
    ' "$state_dir/incident.json"
  else
    die "status: no state found for $key (expected $run_file)"
  fi
}

main() {
  [ $# -ge 1 ] || usage
  local cmd="$1"
  shift
  env_load

  local ref="" source_override=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --no-wait)
        # phase-b: check for a review once instead of polling (scheduled runs)
        export PHASE_B_NO_WAIT=1
        shift
        ;;
      --source)
        [ $# -ge 2 ] || die "--source requires a value (sentry|clickup)"
        source_override="$2"
        shift 2
        ;;
      -*)
        die "unknown option: $1"
        ;;
      *)
        [ -z "$ref" ] || die "unexpected argument: $1"
        ref="$1"
        shift
        ;;
    esac
  done
  if [ "$cmd" = "tick" ]; then
    if [ -n "$ref" ] || [ -n "$source_override" ]; then
      die "tick takes no arguments (SCAN_SOURCE picks the scan source)"
    fi
    cmd_tick
    return 0
  fi
  if [ "$cmd" = "scan" ]; then
    [ -z "$ref" ] || die "scan takes no <ref> — it discovers incidents itself (SCAN_QUERY filters)"
    cmd_scan "${source_override:-${SCAN_SOURCE:-sentry}}"
    return 0
  fi
  [ -n "$ref" ] || usage

  local src external_id key
  if [ -n "$source_override" ]; then
    case "$source_override" in
      sentry | clickup) src="$source_override" ;;
      *) die "unknown --source: $source_override (sentry|clickup)" ;;
    esac
  else
    src="$(src_detect "$ref")"
  fi
  external_id="$(src_external_id "$src" "$ref")"
  key="$(incident_key "$src" "$external_id")"
  # A Sentry URL is only a carrier for its short ID: hand the adapter the
  # canonical short ID so it takes the same lookup path as a bare ref.
  [ "$src" = "sentry" ] && ref="$external_id"

  case "$cmd" in
    phase-a | phase-b | report | reset | run)
      if ! run_lock_acquire "$key"; then
        log "$cmd: another fixsmith process (pid ${RUN_LOCK_HOLDER:-?}) is working on $key — skipping"
        exit 0
      fi
      trap run_lock_release EXIT
      ;;
  esac

  case "$cmd" in
    status)
      cmd_status "$key"
      ;;
    phase-a)
      cmd_phase_a "$src" "$ref" "$key"
      ;;
    reset)
      require_env PROJECT_PATH BASE_BRANCH BRANCH_PREFIX
      profile_load
      tracker_load
      cmd_reset "$key" "${BRANCH_PREFIX}${key}"
      ;;
    phase-b)
      cmd_phase_b "$key"
      ;;
    run)
      cmd_phase_a "$src" "$ref" "$key"
      if [ "$(rr_get '.pr.number')" != "0" ]; then
        cmd_phase_b "$key"
        if [ "$(rr_get '.status')" = "reporting" ]; then
          cmd_report "$key"
        fi
      else
        log "run: no PR recorded (DRY_RUN phase A) — skipping phase-b and report"
      fi
      ;;
    report)
      cmd_report "$key"
      ;;
    *)
      usage
      ;;
  esac
}

main "$@"
