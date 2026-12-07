#!/usr/bin/env bats
# Phase A end-to-end in DRY_RUN (SPEC §5 steps 1-10): idempotency variants,
# gate fail, no-op fix, lint fail, VERIFY_CMD corrective pass, ticket binding.

load helpers

FIX="$BATS_TEST_DIRNAME/fixtures"
PIPELINE="$BATS_TEST_DIRNAME/../bin/pipeline.sh"

setup() {
  fixsmith_test_setup
  fixsmith_make_target_repo
  export GITHUB_ORG=acme GITHUB_REPO=shop
  export BRANCH_PREFIX=fix/ CONF_THRESHOLD=0.8 PR_TITLE_PREFIX='[Auto] '
  export TRACKER=none
  export SENTRY_AUTH_TOKEN=fake-sentry-token SENTRY_ORG=acme CLICKUP_TOKEN=fake-clickup-token
  export LINT_CMD=true TEST_CMD=true
  export FAKE_CURL_MAP="$TEST_TMP/curl.map"
  export FAKE_CLAUDE_MAP="$TEST_TMP/claude.map"
  export FAKE_GH_STDOUT="$TEST_TMP/gh.stdout"
  printf '[]' >"$FAKE_GH_STDOUT" # gh pr list --json number,headRefName → no open PRs

  # sentry fixture endpoints (events line must precede the /issues/ line)
  cat >"$FAKE_CURL_MAP" <<EOF
/shortids/SHOP-4F2/|$FIX/sentry_shortid.json|0
/issues/1234501/events/latest/|$FIX/sentry_event_latest.json|0
/issues/1234501/|$FIX/sentry_issue.json|0
EOF

  # fake model: investigate → passing verdict; resolve → success + a real edit
  cat >"$TEST_TMP/edit.sh" <<'EOF'
echo "null guard added" >>app.txt
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_pass.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
}

teardown() { fixsmith_test_teardown; }

@test "phase-a DRY_RUN e2e (sentry): complete run.json, ends awaiting_review" {
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" != *"requested_reviewers"* ]] # PR_REVIEWERS unset → no requests

  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ -f "$RR_FILE" ]
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.incident.source')" = "sentry" ]
  [ "$(rr_get '.verdict.confidence')" = "0.92" ]
  [ "$(rr_get '.ticket.id')" = "none-sentry-shop-4f2" ]
  [ "$(rr_get '.budget.calls')" = "2" ]
  [ "$(rr_get '.rounds | length')" = "0" ]
  [ "$(rr_get '.escalation')" = "null" ]
  [ ! -e "$STATE_ROOT/sentry-shop-4f2/.lock" ] # run lock released on success

  # worktree + branch + local commit exist; push/PR/review were DRY_RUN-logged
  [ -d "$STATE_ROOT/sentry-shop-4f2/wt" ]
  git -C "$PROJECT_PATH" show-ref --verify --quiet refs/heads/fix/sentry-shop-4f2
  commit_subject="$(git -C "$STATE_ROOT/sentry-shop-4f2/wt" log -1 --format=%s)"
  [[ "$commit_subject" == fix:*"[sentry-shop-4f2]" ]]
  [[ "$output" == *"DRY_RUN: git -C"*"push -u origin fix/sentry-shop-4f2"* ]]
  [[ "$output" == *"DRY_RUN: gh pr create --draft --base main --head fix/sentry-shop-4f2"* ]]
  [[ "$output" == *"@coderabbitai"*"review"* ]]
}

@test "phase-a DRY_RUN e2e (clickup): binds the incident's own ticket" {
  export TRACKER=clickup CLICKUP_LIST_ID=901100
  cat >"$FAKE_CURL_MAP" <<EOF
/list/901100/task|$FIX/clickup_task_list_empty.json|0
/task/86d3p8vyr/comment|$FIX/clickup_comments.json|0
/task/86d3p8vyr|$FIX/clickup_task.json|0
EOF
  run "$PIPELINE" phase-a 'https://app.clickup.com/t/86d3p8vyr'
  [ "$status" -eq 0 ]

  RR_FILE="$STATE_ROOT/clickup-86d3p8vyr/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.ticket.id')" = "86d3p8vyr" ]
  [ "$(rr_get '.ticket.url')" = "https://app.clickup.com/t/86d3p8vyr" ]
  [[ "$output" == *"binding to existing clickup ticket 86d3p8vyr"* ]]
  [[ "$output" == *"DRY_RUN: curl -X POST"*"/task/86d3p8vyr/comment"* ]]
}

@test "phase-a links the PR from the ticket; no group ping unless TICKET_NOTIFY=1" {
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.ticket.title')" == "[autopilot] "* ]]
  [[ "$output" == *"tracker[none]: link_pr id='none-sentry-shop-4f2'"* ]]
  [[ "$output" != *"tracker[none]: notify"* ]]
}

@test "phase-a TICKET_NOTIFY=1 pings the tracker's group after the PR is linked" {
  export TICKET_NOTIFY=1 TICKET_NOTIFY_TEXT='Please take a look' TICKET_TITLE_PREFIX=''
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"link_pr id='none-sentry-shop-4f2'"*"notify id='none-sentry-shop-4f2' text='Please take a look'"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.ticket.title')" != "[autopilot]"* ]] # the prefix is configurable
  [ "$(rr_get '.status')" = "awaiting_review" ]
}

@test "phase-a (clickup): a ticket the incident arrived as gets the PR as a comment" {
  export TRACKER=clickup CLICKUP_LIST_ID=901100
  cat >"$FAKE_CURL_MAP" <<EOF
/list/901100/task|$FIX/clickup_task_list_empty.json|0
/task/86d3p8vyr/comment|$FIX/clickup_comments.json|0
/task/86d3p8vyr|$FIX/clickup_task.json|0
EOF
  run "$PIPELINE" phase-a 'https://app.clickup.com/t/86d3p8vyr'
  [ "$status" -eq 0 ]
  [[ "$output" != *"DRY_RUN: curl -X PUT"* ]] # a human's description is never rewritten
  [[ "$output" == *'"comment_text": "Pull request: <pr-url>"'* ]]
}

@test "phase-a TICKET_WHEN=pr: the ticket is created only once a PR is about to open" {
  export TICKET_WHEN=pr
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"TICKET_WHEN=pr — no ticket until a PR is about to open"*"push -u origin"*"tracker[none]: create_ticket"*"gh pr create"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.ticket.id')" = "none-sentry-shop-4f2" ]
}

@test "phase-a TICKET_WHEN=pr: an escalated incident gets no ticket" {
  export TICKET_WHEN=pr
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_fail.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  [[ "$output" != *"create_ticket"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "escalated" ]
  [ "$(rr_get '.ticket.id')" = "" ]
}

@test "phase-a TICKET_WHEN=pr: a tracker failure after the push still opens the PR" {
  export TICKET_WHEN=pr TRACKER=clickup CLICKUP_SPRINT_FOLDER_ID=7700 CLICKUP_TEAM_ID=9001
  unset CLICKUP_LIST_ID
  cat >>"$FAKE_CURL_MAP" <<EOF
/team/9001/task|$FIX/clickup_task_list_empty.json|0
/folder/7700/list||22
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"could not create the ticket for sentry-shop-4f2 — opening the PR without one"*"gh pr create"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ] # not stranded behind its own branch
  [ "$(rr_get '.ticket.id')" = "" ]
}

@test "phase-a rejects an unknown TICKET_WHEN" {
  export TICKET_WHEN=sometimes
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -ne 0 ]
  [[ "$output" == *"TICKET_WHEN must be 'always' or 'pr'"* ]]
}

@test "phase-a idempotency: existing non-escalated run.json exits 0" {
  rr_init sentry-shop-4f2
  rr_set '.status' 'awaiting_review'
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to do"* ]]
}

@test "phase-a idempotency: existing branch exits 0" {
  git -C "$PROJECT_PATH" branch fix/sentry-shop-4f2
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"branch fix/sentry-shop-4f2 already exists"* ]]
}

@test "phase-a idempotency: open PR exits 0" {
  printf '[{"number":5,"headRefName":"fix/sentry-shop-4f2"}]' >"$FAKE_GH_STDOUT"
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"open PR"*"nothing to do"* ]]
}

@test "phase-a stops loudly when the open-PR lookup fails (gh signed out, GitHub down)" {
  : >"$FAKE_GH_STDOUT"
  export FAKE_GH_EXIT=1
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 1 ]
  [[ "$output" == *"FATAL: phase-a: could not list open PRs in acme/shop"* ]]
  [[ "$output" != *"nothing to do"* ]]
  [ ! -e "$STATE_ROOT/sentry-shop-4f2/run.json" ] # nothing started, so the next sweep retries
  [ ! -e "$STATE_ROOT/sentry-shop-4f2/.lock" ]
}

@test "phase-a treats a non-list answer from the open-PR lookup as a failure" {
  printf 'rate limit exceeded' >"$FAKE_GH_STDOUT"
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not list open PRs"* ]]
}

@test "phase-a idempotency: ticket tagged with the key exits 0" {
  export TRACKER=clickup CLICKUP_LIST_ID=901100 DRY_RUN=0
  cat >"$FAKE_CURL_MAP" <<EOF
/list/901100/task|$FIX/clickup_task_list.json|0
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"ticket 86d3p8vyr tagged sentry-shop-4f2 already exists"* ]]
}

@test "phase-a stops before any state when the tracker lookup fails" {
  export TRACKER=clickup CLICKUP_LIST_ID=901100 DRY_RUN=0
  cat >"$FAKE_CURL_MAP" <<EOF
/list/901100/task||22
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -ne 0 ]
  [[ "$output" == *"tracker lookup for a ticket tagged 'sentry-shop-4f2' failed"* ]]
  [ ! -e "$STATE_ROOT/sentry-shop-4f2/run.json" ]
}

@test "phase-a gate fail: ticket + escalated + worktree and branch cleaned up" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_fail.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]

  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "escalated" ]
  [[ "$(rr_get '.escalation.reason')" == *"gate failed"* ]]
  [[ "$(rr_get '.escalation.reason')" == *"hard-blocked risk flags: payments"* ]]
  [ "$(rr_get '.gate.tier')" = "escalate" ]
  [ "$(rr_get '.ticket.id')" = "none-sentry-shop-4f2" ]
  [ ! -d "$STATE_ROOT/sentry-shop-4f2/wt" ]
  run git -C "$PROJECT_PATH" show-ref --verify --quiet refs/heads/fix/sentry-shop-4f2
  [ "$status" -ne 0 ] # the run's own empty branch was removed with the worktree
  [ ! -e "$STATE_ROOT/sentry-shop-4f2/.lock" ] # and released on escalation
}

@test "phase-a gate fail then re-run: escalated status allows a retry" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_fail.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  # a human fixed the surroundings; the model now returns a passing verdict
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_pass.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.escalation')" = "null" ]
}

@test "phase-a advisory risk flags: fix proceeds, PR labelled for careful review" {
  export FAKE_CLAUDE_ARGS_LOG="$TEST_TMP/claude.args"
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_advisory.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.gate.tier')" = "fix" ]
  [ "$(rr_get '.gate.advisory_flags | join(",")')" = "auth,external_api" ]
  [[ "$output" == *"Needs careful review"* ]]
  [[ "$output" == *"DRY_RUN: gh pr edit"*"--add-label fixsmith:careful-review"* ]]
  [[ "$output" != *"fixsmith:suggestion"* ]]
  [[ "$output" == *"@coderabbitai"*"review"* ]]
  # every judgment call carries this run's hard-block/advisory split
  grep -Fq 'Advisory flags: auth, external_api.' "$TEST_TMP/claude.args"
}

@test "phase-a requests PR_REVIEWERS after opening the PR" {
  export PR_REVIEWERS="alice,acme/backend"
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY_RUN: gh api -X POST repos/acme/shop/pulls/0/requested_reviewers -f reviewers\[\]=alice"* ]]
  [[ "$output" == *"team_reviewers\[\]=backend"* ]]
  # after the CodeRabbit trigger, so a reviewer request can never hold it up
  [[ "$output" == *"@coderabbitai"*"requested_reviewers"* ]]
}

@test "phase-a suggestion tier: draft PR with the patch, no review loop" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_suggest.json
"kind":"suggestion"|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
  export TEST_CMD=false # a failing check informs the body, it does not escalate
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "suggested" ]
  [ "$(rr_get '.gate.tier')" = "suggest" ]
  [ "$(rr_get '.escalation')" = "null" ]
  [[ "$output" == *'--title \[Auto\]\ \[suggestion\]\ Guard\ the\ session'* ]]
  [[ "$output" == *"Suggested patch"* ]]
  [[ "$output" == *"test: **failed**"* ]]
  [[ "$output" == *"--add-label fixsmith:suggestion"* ]]
  [[ "$output" == *"--add-label fixsmith:careful-review"* ]]
  [[ "$output" != *"@coderabbitai"* ]]
  # phase-b and reset both leave a suggestion alone
  export MAX_ROUNDS=3 POLL_INTERVAL_SEC=0 REVIEW_TIMEOUT_MIN=1
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"status is 'suggested' — nothing to do"* ]]
  run "$PIPELINE" reset SHOP-4F2
  [ "$status" -ne 0 ]
  [ "$(rr_get '.status')" = "suggested" ]
}

@test "phase-a suggestion tier with no patch escalates as a no-op" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_suggest.json
Apply the fix described|$FIX/envelope_resolve_noop.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.escalation.reason')" == "no-op fix in phase A"* ]]
}

@test "phase-a SUGGEST_MODE=off escalates what would have been a suggestion" {
  export SUGGEST_MODE=off
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_suggest.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.escalation.reason')" = "phase A gate failed: not auto-fixable; confidence 0.55 < threshold 0.8; risk flags (advisory): auth" ]
}

# Seed another incident's run with an open fixsmith PR (#77) for dedup tests.
seed_open_pr_run() { # <status>
  mkdir -p "$STATE_ROOT/sentry-shop-9z9"
  jq '.key = "sentry-shop-9z9" | .external_id = "SHOP-9Z9"' "$FIX/incident_sentry.json" \
    >"$STATE_ROOT/sentry-shop-9z9/incident.json"
  rr_init sentry-shop-9z9 "$STATE_ROOT/sentry-shop-9z9/incident.json"
  rr_set '.status' "$1"
  rr_set '.pr' '{"number": 77, "url": "https://github.com/acme/shop/pull/77"}'
  rr_set '.verdict' '{"pr_title": "Guard cart.total against an empty cart", "root_cause": "renderTotal lacks a null guard", "files": ["app.txt"]}'
  export FAKE_GH_MAP="$TEST_TMP/gh.map"
  cat >"$FAKE_GH_MAP" <<EOF
headRefName|$FIX/gh_open_prs_77.json|0
--head fix/sentry-shop-9z9 |$FIX/gh_pr_count_1.txt|0
EOF
}

@test "phase-a same root cause as an open fixsmith PR: links it, opens no PR" {
  seed_open_pr_run awaiting_review
  export FAKE_CLAUDE_ARGS_LOG="$TEST_TMP/claude.args"
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_duplicate.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "duplicate" ]
  [ "$(rr_get '.duplicate_of.key')" = "sentry-shop-9z9" ]
  [ "$(rr_get '.duplicate_of.pr.number')" = "77" ]
  [ "$(rr_get '.budget.calls')" = "1" ] # no fix call
  [[ "$output" == *"DRY_RUN: gh pr comment 77 --body"*"same\\ root\\ cause"* ]]
  [[ "$output" != *"gh pr create"* ]]
  [ ! -d "$STATE_ROOT/sentry-shop-4f2/wt" ]
  # investigate saw the open PR it was matched against
  jq -e '.[0].key == "sentry-shop-9z9"' "$STATE_ROOT/sentry-shop-4f2/open_prs.json"
  grep -Fq "$STATE_ROOT/sentry-shop-4f2/open_prs.json" "$TEST_TMP/claude.args"
  # a duplicate is not re-investigated by phase-b, and reset leaves it alone
  run "$PIPELINE" reset SHOP-4F2
  [ "$status" -eq 0 ]
  [ "$(rr_get '.status')" = "duplicate" ]
}

@test "phase-a handles the incident itself when the covering PR closed mid-investigation" {
  seed_open_pr_run awaiting_review
  # open when listed, closed by the re-check after investigate
  cat >"$FAKE_GH_MAP" <<EOF
headRefName|$FIX/gh_open_prs_77.json|0
--head fix/sentry-shop-9z9 |$FIX/gh_pr_count_0.txt|0
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_duplicate.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"PR is closed or could not be confirmed open"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.duplicate_of')" = "null" ]
}

@test "phase-a handles the incident itself when the covering-PR re-check fails" {
  seed_open_pr_run awaiting_review
  # open when listed; the re-check after investigate errors out (GitHub down)
  cat >"$FAKE_GH_MAP" <<EOF
headRefName|$FIX/gh_open_prs_77.json|0
--head fix/sentry-shop-9z9 ||1
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_duplicate.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"could not be confirmed open"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.duplicate_of')" = "null" ]
}

@test "phase-a opens its own fix when the matching PR is only a suggestion" {
  seed_open_pr_run suggested
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_duplicate.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"passes the auto-fix bar"*"(run status: suggested)"*"opening a fix instead of linking"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.duplicate_of')" = "null" ]
  # both PRs point at each other
  [[ "$output" == *"DRY_RUN: gh pr create"*"Same root cause as: https://github.com/acme/shop/pull/77 (sentry-shop-9z9, run status: suggested)"* ]]
  # %q quotes the body per locale (\-escaped spaces under UTF-8, $'…' under C)
  [[ "$output" =~ DRY_RUN:\ gh\ pr\ comment\ 77\ --body.*may\\?\ supersede ]]
}

@test "phase-a still links a suggestion-tier incident to a matching suggestion PR" {
  seed_open_pr_run suggested
  jq '.result |= (fromjson | .confidence = 0.6 | tojson)' "$FIX/envelope_verdict_duplicate.json" >"$TEST_TMP/dup_mid.json"
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$TEST_TMP/dup_mid.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "duplicate" ]
  [ "$(rr_get '.gate.tier')" = "suggest" ]
  [[ "$output" != *"gh pr create"* ]]
}

@test "phase-a does not link a duplicate named below the suggestion floor" {
  seed_open_pr_run awaiting_review
  jq '.result |= (fromjson | .confidence = 0.3 | tojson)' "$FIX/envelope_verdict_duplicate.json" >"$TEST_TMP/dup_low.json"
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$TEST_TMP/dup_low.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  [[ "$output" == *"at confidence 0.3, below SUGGEST_THRESHOLD — too unsure to link"* ]]
  [[ "$output" != *"gh pr comment 77"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "escalated" ]
  [ "$(rr_get '.duplicate_of')" = "null" ]
}

@test "phase-a retry reuses the run's own key-tagged ticket" {
  export TRACKER=clickup CLICKUP_LIST_ID=901100
  cat >"$FAKE_CURL_MAP" <<EOF
/list/901100/task|$FIX/clickup_task_list.json|0
/shortids/SHOP-4F2/|$FIX/sentry_shortid.json|0
/issues/1234501/events/latest/|$FIX/sentry_event_latest.json|0
/issues/1234501/|$FIX/sentry_issue.json|0
EOF
  mkdir -p "$STATE_ROOT/sentry-shop-4f2"
  RR_FILE=""
  rr_init sentry-shop-4f2
  rr_set '.status' 'escalated'
  # someone else's ticket tagged with the key still stops the run
  rr_set '.ticket' '{"id": "other", "url": ""}'
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"already exists — nothing to do"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  rr_set '.ticket' '{"id": "86d3p8vyr", "url": ""}'
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"ticket 86d3p8vyr tagged sentry-shop-4f2 is this run's own"* ]]
  [ "$(rr_get '.status')" = "awaiting_review" ]
}

@test "phase-a ignores duplicate_of when that run has no open PR" {
  seed_open_pr_run suggested
  cat >"$FAKE_GH_MAP" <<EOF
headRefName|$FIX/gh_open_prs_none.json|0
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_duplicate.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"no open fixsmith PR — ignoring it"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.duplicate_of')" = "null" ]
}

@test "open-PR list skips this run, PR-less runs and pre-PR escalations" {
  seed_open_pr_run escalated # escalated in review: its PR is still open
  open="$(cat "$FIX/gh_open_prs_77.json")"
  [ "$(rr_open_pr_runs sentry-shop-4f2 "$open" | jq -r '.[].key')" = "sentry-shop-9z9" ]
  RR_FILE="$STATE_ROOT/sentry-shop-9z9/run.json"
  rr_set '.status' 'phase_a'
  [ "$(rr_open_pr_runs sentry-shop-4f2 "$open")" = "[]" ]
  rr_set '.status' 'awaiting_review'
  [ "$(rr_open_pr_runs sentry-shop-4f2 "$open" | jq -r '.[].key')" = "sentry-shop-9z9" ]
  [ "$(rr_open_pr_runs sentry-shop-9z9 "$open")" = "[]" ]
  rr_set '.pr' '{"number": 0, "url": ""}'
  [ "$(rr_open_pr_runs sentry-shop-4f2 "$open")" = "[]" ]
  # a PR that is no longer on the open list drops out, with no lookup of its own
  rr_set '.pr' '{"number": 77, "url": "https://github.com/acme/shop/pull/77"}'
  : >"$FAKE_GH_LOG"
  [ "$(rr_open_pr_runs sentry-shop-4f2 '[]')" = "[]" ]
  [ "$(rr_open_pr_runs sentry-shop-4f2 "$open" | jq -r '.[0].status')" = "awaiting_review" ]
  [ ! -s "$FAKE_GH_LOG" ]
}

@test "phase-a no-op fix escalates" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_pass.json
Apply the fix described|$FIX/envelope_resolve_noop.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.escalation.reason')" == "no-op fix in phase A"* ]]
}

@test "phase-a lint failure escalates and keeps the worktree for debugging" {
  export LINT_CMD=false
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "escalated" ]
  [[ "$(rr_get '.escalation.reason')" == *"lint failed in phase A"* ]]
  [ -d "$STATE_ROOT/sentry-shop-4f2/wt" ]
  [ -f "$STATE_ROOT/sentry-shop-4f2/logs/lint.log" ]
}

@test "phase-a retries a run that escalated after the fix step (failed checks)" {
  export LINT_CMD=false
  printf 'printf "\\000\\001bin" >blob.bin\n' >>"$TEST_TMP/edit.sh" # a binary change too
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  export LINT_CMD=true
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"clearing the earlier attempt's worktree and its still-empty branch fix/sentry-shop-4f2"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.escalation')" = "null" ]
  # the rejected diff is kept for whoever wants to see why it failed
  grep -Fq 'null guard added' "$STATE_ROOT/sentry-shop-4f2/logs/previous-attempt.patch"
  grep -Fq 'GIT binary patch' "$STATE_ROOT/sentry-shop-4f2/logs/previous-attempt.patch"
  [ "$(git -C "$STATE_ROOT/sentry-shop-4f2/wt" rev-list --count main..HEAD)" = "1" ]
}

@test "phase-a retries an empty leftover branch even after the base moved on" {
  export LINT_CMD=false
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  old_tip="$(git -C "$PROJECT_PATH" rev-parse refs/heads/fix/sentry-shop-4f2)"
  # origin/main advances; the leftover branch still has nothing of its own
  git -C "$PROJECT_PATH" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m "upstream moved"
  git -C "$PROJECT_PATH" update-ref refs/remotes/origin/main HEAD
  export LINT_CMD=true
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"clearing the earlier attempt's worktree"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(git -C "$PROJECT_PATH" rev-parse refs/heads/fix/sentry-shop-4f2)" != "$old_tip" ]
}

@test "phase-a retry keeps the earlier attempt when its diff cannot be saved" {
  export LINT_CMD=false
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  # make the patch path unwritable: a directory sits where the file should go
  mkdir -p "$STATE_ROOT/sentry-shop-4f2/logs/previous-attempt.patch"
  export LINT_CMD=true
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not save the earlier attempt's diff"* ]]
  [ -d "$STATE_ROOT/sentry-shop-4f2/wt" ]
  grep -Fq 'null guard added' "$STATE_ROOT/sentry-shop-4f2/wt/app.txt"
  git -C "$PROJECT_PATH" show-ref --verify --quiet refs/heads/fix/sentry-shop-4f2
}

@test "phase-a retry leaves the earlier attempt alone when the open-PR lookup fails" {
  export LINT_CMD=false
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  : >"$FAKE_GH_STDOUT"
  export LINT_CMD=true FAKE_GH_EXIT=1
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not list open PRs"* ]]
  [ -d "$STATE_ROOT/sentry-shop-4f2/wt" ]
}

@test "phase-a asks for its own branch when the open-PR list is full" {
  export GH_OPEN_PRS_LIMIT=1 FAKE_GH_MAP="$TEST_TMP/gh.map"
  cat >"$FAKE_GH_MAP" <<EOF
headRefName|$FIX/gh_open_prs_77.json|0
--head fix/sentry-shop-4f2 |$FIX/gh_pr_count_1.txt|0
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"an open PR for fix/sentry-shop-4f2 already exists"* ]]
}

@test "phase-a judges the covering run by its status after investigate" {
  seed_open_pr_run awaiting_review
  # the covering run escalates in review while this incident is being investigated
  cat >"$TEST_TMP/escalate_9z9.sh" <<EOF
jq '.status = "escalated"' "$STATE_ROOT/sentry-shop-9z9/run.json" >"$TEST_TMP/rr.tmp" && mv "$TEST_TMP/rr.tmp" "$STATE_ROOT/sentry-shop-9z9/run.json"
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_duplicate.json|$TEST_TMP/escalate_9z9.sh
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"(run status: escalated)"*"opening a fix instead of linking"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
}

@test "phase-a retry never touches a branch that holds commits" {
  export LINT_CMD=false
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  git -C "$STATE_ROOT/sentry-shop-4f2/wt" add -A
  git -C "$STATE_ROOT/sentry-shop-4f2/wt" -c user.name=t -c user.email=t@example.com commit -q -m "by hand"
  tip="$(git -C "$PROJECT_PATH" rev-parse refs/heads/fix/sentry-shop-4f2)"
  export LINT_CMD=true
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"holds commits or a PR — not retrying sentry-shop-4f2"* ]]
  [ "$(git -C "$PROJECT_PATH" rev-parse refs/heads/fix/sentry-shop-4f2)" = "$tip" ]
  [ -d "$STATE_ROOT/sentry-shop-4f2/wt" ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "escalated" ]
}

@test "phase-a VERIFY_CMD failure triggers exactly one corrective pass" {
  cat >"$TEST_TMP/verify.sh" <<EOF
#!/usr/bin/env bash
c=\$(cat "$TEST_TMP/vcnt" 2>/dev/null || echo 0)
c=\$((c + 1))
printf '%s' "\$c" >"$TEST_TMP/vcnt"
[ "\$c" -ge 2 ]
EOF
  chmod +x "$TEST_TMP/verify.sh"
  export VERIFY_CMD="$TEST_TMP/verify.sh"
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.budget.calls')" = "3" ] # investigate + resolve + corrective
  [ "$(cat "$TEST_TMP/vcnt")" = "2" ]
  [[ "$output" == *"one corrective pass"* ]]
}

@test "phase-a VERIFY_CMD failing twice escalates" {
  export VERIFY_CMD=false
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.escalation.reason')" == *"VERIFY_CMD failed after corrective pass"* ]]
}

@test "run subcommand executes phase A then skips phase B without a PR" {
  run "$PIPELINE" run SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipping phase-b"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
}

# --- crash recovery (SPEC §5 step 1 / §12) -----------------------------------
# Ordinary guard failures always escalated; an abnormal exit did not, stranding
# the key at 'phase_a' where no subcommand could re-enter it. These pin the trap.

@test "phase-a crash mid-flight escalates the run instead of stranding it" {
  # a malformed result kills cc at the JSON gate — exactly how 5qr died live
  cat >"$TEST_TMP/envelope_prose.json" <<'EOF'
{"type":"result","subtype":"success","is_error":false,"result":"Sure! Here is the analysis:\n\n```json\n{\"ok\":true}\n```","total_cost_usd":0.66}
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$TEST_TMP/envelope_prose.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 1 ] # a crash still reports as a crash, not as exit 2
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "escalated" ] # ...but the record is re-enterable
  [[ "$(rr_get '.escalation.reason')" == *"crashed"* ]]
  [ "$(rr_get '.budget.usd_spent')" = "0.66" ] # the spend is still recorded
  [ ! -d "$STATE_ROOT/sentry-shop-4f2/wt" ]    # worktree not leaked
  [ ! -e "$STATE_ROOT/sentry-shop-4f2/.lock" ]   # lock released by the crash trap
}

@test "phase-a re-enters a run that previously crashed" {
  cat >"$TEST_TMP/envelope_prose.json" <<'EOF'
{"type":"result","subtype":"success","is_error":false,"result":"prose, not json","total_cost_usd":0.66}
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$TEST_TMP/envelope_prose.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 1 ]
  # the model behaves on the retry — the run must not be stuck
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_pass.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
}

@test "the crash trap does not fire on a clean phase-a" {
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.escalation')" = "null" ]
  [[ "$output" != *"crashed"* ]]
}

@test "the crash trap does not fire on an idempotent skip" {
  run "$PIPELINE" phase-a SHOP-4F2 # first run completes
  [ "$status" -eq 0 ]
  run "$PIPELINE" phase-a SHOP-4F2 # second run skips at step 1
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ] # not rewritten by a stray trap
  [[ "$output" == *"nothing to do"* ]]
  [[ "$output" != *"crashed"* ]]
}

# --- reset (SPEC §12) --------------------------------------------------------

@test "reset unsticks a run stranded at phase_a and keeps its history" {
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  # simulate a pre-trap stranded record: in flight, with cost already banked
  rr_set '.status' 'phase_a'
  rr_add_cost 0.66
  local spent_before calls_before
  spent_before="$(rr_get '.budget.usd_spent')"
  calls_before="$(rr_get '.budget.calls')"
  run "$PIPELINE" reset SHOP-4F2
  [ "$status" -eq 0 ]
  [ "$(rr_get '.status')" = "escalated" ]
  [[ "$(rr_get '.escalation.reason')" == *"reset by operator"* ]]
  [ "$(rr_get '.incident.key')" = "sentry-shop-4f2" ]       # record preserved
  [ "$(rr_get '.budget.usd_spent')" = "$spent_before" ]     # spend not erased
  [ "$(rr_get '.budget.calls')" = "$calls_before" ]
  [ "$(rr_get '.verdict.confidence')" != "null" ]           # verdict preserved
  [ -f "$RR_FILE" ]                                         # state never deleted
}

@test "reset refuses a run that is awaiting review" {
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  run "$PIPELINE" reset SHOP-4F2
  [ "$status" -ne 0 ]
  [[ "$output" == *"run phase-b, do not reset"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ] # untouched
}

@test "reset refuses a completed run" {
  run "$PIPELINE" phase-a SHOP-4F2
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  rr_set '.status' 'done'
  run "$PIPELINE" reset SHOP-4F2
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing to rewind a completed run"* ]]
  [ "$(rr_get '.status')" = "done" ]
}

@test "reset on an already-escalated run is a no-op" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_fail.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]
  run "$PIPELINE" reset SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"already escalated"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.escalation.reason')" == *"gate failed"* ]] # original reason kept
}

@test "reset on an unknown key fails loudly" {
  run "$PIPELINE" reset SHOP-4F2
  [ "$status" -ne 0 ]
  [[ "$output" == *"no run record"* ]]
}
