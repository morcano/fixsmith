#!/usr/bin/env bash
# fixsmith entry point (SPEC §5). Implements: status, phase-a, phase-b, and
# run (A → B, then a notice until Phase 5 lands); report is a loud stub.
set -euo pipefail

BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib.sh
source "$BIN_DIR/lib.sh"

usage() {
  cat >&2 <<'EOF'
usage: pipeline.sh <run | phase-a | phase-b | report | status> <ref> [--source sentry|clickup]

<ref> is a Sentry short ID (PROJ-123) or a ClickUp task URL/ID; the source is
auto-detected by shape (--source overrides, e.g. for ClickUp custom task IDs).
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

gate_fail_reason() { # <verdict-json> → human-readable reason for the gate fail
  printf '%s' "$1" | jq -r --argjson thr "$CONF_THRESHOLD" '[
    (if .auto_fixable then empty else "not auto-fixable" end),
    (if .confidence >= $thr then empty else "confidence \(.confidence) < threshold \($thr)" end),
    (if (.risk_flags | length) == 0 then empty else "risk flags: \(.risk_flags | join(", "))" end)
  ] | join("; ")'
}

# ensure_ticket <key> <incident-file> <verdict-json> — SPEC §5 step 6.
# Binds when the incident already lives in the configured tracker; otherwise
# reuses a ticket tagged <key> or creates one. Idempotent per §2.4.
ensure_ticket() {
  local key="$1" incident_file="$2" verdict="$3"
  local existing src tid turl body title incident_url resp
  existing="$(rr_get '.ticket.id')"
  if [ -n "$existing" ]; then
    log "ensure_ticket: already bound to $existing"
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
    log "ensure_ticket: binding to existing $TRACKER ticket $tid"
    tracker::comment "$tid" "$body" || log "WARN: could not post verdict to ticket $tid"
  elif tid="$(tracker::find_by_tag "$key")"; then
    turl=""
    log "ensure_ticket: reusing ticket $tid tagged $key"
    tracker::comment "$tid" "$body" || log "WARN: could not post verdict to ticket $tid"
  else
    title="[autopilot] $(jq -r '.title' "$incident_file")"
    incident_url="$(jq -r '.url' "$incident_file")"
    resp="$(tracker::create_ticket "$title" "Incident: $incident_url"$'\n\n'"$body" "$key")"
    tid="$(printf '%s' "$resp" | jq -r '.id')"
    turl="$(printf '%s' "$resp" | jq -r '.url')"
    log "ensure_ticket: created ticket $tid"
  fi
  rr_set '.ticket' "$(jq -n --arg id "$tid" --arg url "$turl" '{id: $id, url: $url}')"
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
  if [ -f "$run_file" ]; then
    rr_init "$key"
    local prev_status
    prev_status="$(rr_get '.status')"
    if [ "$prev_status" != "escalated" ]; then
      log "phase-a: run.json for $key has status '$prev_status' — nothing to do"
      exit 0
    fi
    log "phase-a: previous run escalated — retrying $key"
  fi
  if git -C "$PROJECT_PATH" show-ref --verify --quiet "refs/heads/$branch"; then
    log "phase-a: branch $branch already exists in $PROJECT_PATH — nothing to do"
    exit 0
  fi
  if [ "$(gh_pr_list_open "$branch")" != "0" ]; then
    log "phase-a: an open PR for $branch already exists — nothing to do"
    exit 0
  fi
  if tid="$(tracker::find_by_tag "$key")"; then
    log "phase-a: ticket $tid tagged $key already exists — nothing to do"
    exit 0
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

  # -- 3. worktree ------------------------------------------------------------
  WT="$(wt_create "$key" "$branch")"
  log "phase-a: worktree at $WT on branch $branch"

  # -- 4. investigate (judgment, read-only; SPEC §8) ---------------------------
  local verdict
  verdict="$(CC_CONTRACT_JQ="$(contract_jq_verdict)" cc 'Read,Grep,Glob' 12 \
    "$(fixsmith_root)/prompts/investigate.md" \
    INCIDENT_JSON="$STATE_DIR/incident.json" INCIDENT_KEY="$key")"
  rr_set '.verdict' "$verdict"

  # -- 5. deterministic gate ----------------------------------------------------
  if ! printf '%s' "$verdict" | jq -e --argjson thr "$CONF_THRESHOLD" \
    '.auto_fixable and (.confidence >= $thr) and (.risk_flags | length == 0)' >/dev/null; then
    local reason
    reason="$(gate_fail_reason "$verdict")"
    log "phase-a: gate failed for $key: $reason"
    ensure_ticket "$key" "$STATE_DIR/incident.json" "$verdict"
    wt_cleanup "$key" "$branch"
    escalate "phase A gate failed: $reason"
  fi
  log "phase-a: gate passed for $key"

  # -- 6. ensure ticket ---------------------------------------------------------
  ensure_ticket "$key" "$STATE_DIR/incident.json" "$verdict"

  # -- 7. fix (judgment) + checks + optional VERIFY_CMD ---------------------------
  local task fix_out
  task="$(printf '%s' "$verdict" | jq -c '{kind: "verdict", verdict: .}')"
  fix_out="$(CC_CONTRACT_JQ="$(contract_jq_resolve)" cc 'Read,Grep,Glob,Edit,Write' 20 \
    "$(fixsmith_root)/prompts/resolve_finding.md" TASK_JSON="$task")"
  if [ -z "$(git -C "$WT" status --porcelain)" ]; then
    escalate "no-op fix in phase A: $(printf '%s' "$fix_out" | jq -r '.notes' | head -c 200)"
  fi
  run_cmd_in_wt lint "${LINT_CMD:-}" || escalate "lint failed in phase A (see $STATE_DIR/logs/lint.log)"
  run_cmd_in_wt test "${TEST_CMD:-}" || escalate "tests failed in phase A (see $STATE_DIR/logs/test.log)"
  if [ -n "${VERIFY_CMD:-}" ]; then
    if ! run_cmd_in_wt verify "$VERIFY_CMD"; then
      log "phase-a: VERIFY_CMD failed — one corrective pass (SPEC §5 step 7)"
      task="$(jq -cn --argjson verdict "$verdict" \
        --rawfile vout "$STATE_DIR/logs/verify.log" \
        '{kind: "corrective", verdict: $verdict, verify_output: $vout}')"
      fix_out="$(CC_CONTRACT_JQ="$(contract_jq_resolve)" cc 'Read,Grep,Glob,Edit,Write' 20 \
        "$(fixsmith_root)/prompts/resolve_finding.md" TASK_JSON="$task")"
      run_cmd_in_wt lint "${LINT_CMD:-}" || escalate "lint failed after corrective pass (see $STATE_DIR/logs/lint.log)"
      run_cmd_in_wt test "${TEST_CMD:-}" || escalate "tests failed after corrective pass (see $STATE_DIR/logs/test.log)"
      run_cmd_in_wt verify "$VERIFY_CMD" || escalate "VERIFY_CMD failed after corrective pass (see $STATE_DIR/logs/verify.log)"
    fi
  fi

  # -- 8. commit & push (bash owns side effects; SPEC §2) -------------------------
  local summary
  summary="$(printf '%s' "$fix_out" | jq -r '.notes' | head -n 1 | cut -c1-72)"
  [ -n "$summary" ] || summary="$(jq -r '.title' "$STATE_DIR/incident.json" | cut -c1-72)"
  (cd "$WT" && git add -A && git commit -q -m "fix: $summary [$key]") ||
    die "phase-a: git commit failed in $WT"
  side_effect git -C "$WT" push -u origin "$branch"

  # -- 9. draft PR -----------------------------------------------------------------
  local ticket_id ticket_url title body pr_url pr_number
  ticket_id="$(rr_get '.ticket.id')"
  ticket_url="$(rr_get '.ticket.url')"
  title="${PR_TITLE_PREFIX:-}${summary}"
  body="$(
    cat <<EOF
## What broke

$(printf '%s' "$verdict" | jq -r '.root_cause')

## What was done

$(printf '%s' "$fix_out" | jq -r '.notes')

## Links

- Incident: $(jq -r '.url' "$STATE_DIR/incident.json")
- Ticket: ${ticket_id}${ticket_url:+ (${ticket_url})}

_Draft PR opened by fixsmith for ${key}; merging stays a human decision._
EOF
  )"
  pr_url="$(gh_pr_create "$BASE_BRANCH" "$branch" "$title" "$body")"
  pr_number="${pr_url##*/}"
  [[ "$pr_number" =~ ^[0-9]+$ ]] || pr_number=0
  rr_set '.pr' "$(jq -n --argjson n "$pr_number" --arg u "$pr_url" '{number: $n, url: $u}')"

  # -- 10. request review; status → awaiting_review ----------------------------------
  gh_pr_comment "${pr_url:-$pr_number}" "@coderabbitai review"
  rr_set '.status' 'awaiting_review'
  log "phase-a: complete for $key → awaiting_review (pr: ${pr_url:-dry-run})"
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
wait_for_coderabbit() {
  local pr="$1" since posted_retrigger=0 deadline payload
  local arrived_jq skip_jq
  # shellcheck disable=SC2016 # $since is a jq --argjson variable, not shell
  arrived_jq='[.reviews[]?, .comments[]?]
    | map(select(((.author.login) // "") | startswith("coderabbitai")))
    | map(select((.body // "") | test("Review skipped|Bot user detected") | not))
    | map(select(((.submittedAt // .createdAt // "1970-01-01T00:00:00Z") | fromdateiso8601) > $since))
    | length > 0'
  # shellcheck disable=SC2016 # $since is a jq --argjson variable, not shell
  skip_jq='[.comments[]?]
    | map(select(((.author.login) // "") | startswith("coderabbitai")))
    | map(select((.body // "") | test("Review skipped|Bot user detected")))
    | map(select(((.createdAt // "1970-01-01T00:00:00Z") | fromdateiso8601) > $since))
    | length > 0'
  since="$(git -C "$WT" log -1 --format=%ct)"
  deadline=$(($(date +%s) + REVIEW_TIMEOUT_MIN * 60))
  log "phase-b: waiting for CodeRabbit on PR #$pr (timeout ${REVIEW_TIMEOUT_MIN}m)"
  while :; do
    payload="$(gh pr view "$pr" -R "$(gh_repo)" --json reviews,comments)"
    if printf '%s' "$payload" | jq -e --argjson since "$since" "$arrived_jq" >/dev/null; then
      log "phase-b: review activity detected on PR #$pr"
      return 0
    fi
    if [ "$posted_retrigger" = "0" ] &&
      printf '%s' "$payload" | jq -e --argjson since "$since" "$skip_jq" >/dev/null; then
      log "phase-b: CodeRabbit skipped the bot-authored push — requesting review explicitly"
      gh_pr_comment "$pr" "@coderabbitai review"
      posted_retrigger=1
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      escalate "review timeout after ${REVIEW_TIMEOUT_MIN}m on PR #$pr"
    fi
    sleep "$POLL_INTERVAL_SEC"
  done
}

# collect_findings <pr> — merge the three triage data sources (SPEC §5):
# REST inline comments, GraphQL unresolved reviewThreads, summary comment.
collect_findings() {
  local pr="$1" inline threads summary query
  inline="$(gh api "repos/$(gh_repo)/pulls/$pr/comments" --paginate |
    jq -s 'add // [] | [.[]
      | select((.user.login // "") | startswith("coderabbitai"))
      | select(.in_reply_to_id == null)
      | {id: .id, path: (.path // "summary"), line: (.line // .original_line // 0), body: (.body // "")}]' |
    findings_add_fingerprints)"
  # shellcheck disable=SC2016 # $owner/$repo/$pr are GraphQL variables, not shell
  query='query($owner: String!, $repo: String!, $pr: Int!) { repository(owner: $owner, name: $repo) { pullRequest(number: $pr) { reviewThreads(first: 100) { nodes { isResolved comments(first: 10) { nodes { databaseId path line body author { login } } } } } } } }'
  threads="$(gh api graphql -f query="$query" \
    -f owner="$GITHUB_ORG" -f repo="$GITHUB_REPO" -F pr="$pr" |
    jq '[.data.repository.pullRequest.reviewThreads.nodes[]?
      | select(.isResolved == false)
      | (.comments.nodes[0] // {})
      | {id: (.databaseId // 0), path: (.path // "thread"), line: (.line // 0), body: (.body // "")}]' |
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
    lanes="$(CC_CONTRACT_JQ="$(contract_jq_lanes)" cc 'Read,Bash(gh api *),Bash(gh pr view *)' 10 \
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
      fix_out="$(CC_CONTRACT_JQ="$(contract_jq_resolve)" cc 'Read,Grep,Glob,Edit,Write' 20 \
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

  case "$cmd" in
    status)
      cmd_status "$key"
      ;;
    phase-a)
      cmd_phase_a "$src" "$ref" "$key"
      ;;
    phase-b)
      cmd_phase_b "$key"
      ;;
    run)
      cmd_phase_a "$src" "$ref" "$key"
      if [ "$(rr_get '.pr.number')" != "0" ]; then
        cmd_phase_b "$key"
      else
        log "run: no PR recorded (DRY_RUN phase A) — skipping phase-b"
      fi
      log "run: report is not implemented yet (Phase 5) — stopping"
      ;;
    report)
      die "pipeline.sh $cmd: not implemented yet (lands in Phase 5; key would be $key)"
      ;;
    *)
      usage
      ;;
  esac
}

main "$@"
