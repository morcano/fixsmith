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
  printf '0' >"$FAKE_GH_STDOUT" # gh pr list --jq length → no open PRs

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

  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ -f "$RR_FILE" ]
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.incident.source')" = "sentry" ]
  [ "$(rr_get '.verdict.confidence')" = "0.92" ]
  [ "$(rr_get '.ticket.id')" = "none-sentry-shop-4f2" ]
  [ "$(rr_get '.budget.calls')" = "2" ]
  [ "$(rr_get '.rounds | length')" = "0" ]
  [ "$(rr_get '.escalation')" = "null" ]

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
  printf '1' >"$FAKE_GH_STDOUT"
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"open PR"*"nothing to do"* ]]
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

@test "phase-a gate fail: ticket + escalated + worktree and branch cleaned up" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_fail.json
EOF
  run "$PIPELINE" phase-a SHOP-4F2
  [ "$status" -eq 2 ]

  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "escalated" ]
  [[ "$(rr_get '.escalation.reason')" == *"gate failed"* ]]
  [[ "$(rr_get '.escalation.reason')" == *"risk flags: payments"* ]]
  [[ "$(rr_get '.escalation.reason')" == *"confidence 0.4"* ]]
  [ "$(rr_get '.ticket.id')" = "none-sentry-shop-4f2" ]
  [ ! -d "$STATE_ROOT/sentry-shop-4f2/wt" ]
  run git -C "$PROJECT_PATH" show-ref --verify --quiet refs/heads/fix/sentry-shop-4f2
  [ "$status" -ne 0 ] # the run's own empty branch was removed with the worktree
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
