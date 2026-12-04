#!/usr/bin/env bats
# Phase B loop (SPEC §5): wait_for_coderabbit, triage lanes, and every guard —
# review timeout, bot-skip retrigger, escalate lane, oscillation, no-op fix,
# tests-failed, max rounds, budget backstop — plus the 2-round clean exit.

load helpers

FIX="$BATS_TEST_DIRNAME/fixtures"
PIPELINE="$BATS_TEST_DIRNAME/../bin/pipeline.sh"

# Seed the state a real phase A leaves behind: run.json (awaiting_review, PR
# #42, bound ticket), incident.json, worktree with one pushed-equivalent commit.
phase_b_seed() {
  fixsmith_make_target_repo
  mkdir -p "$STATE_ROOT/sentry-shop-4f2"
  cp "$FIX/incident_sentry.json" "$STATE_ROOT/sentry-shop-4f2/incident.json"
  rr_init sentry-shop-4f2 "$STATE_ROOT/sentry-shop-4f2/incident.json"
  rr_set '.status' 'awaiting_review'
  rr_set '.pr' '{"number": 42, "url": "https://github.com/acme/shop/pull/42"}'
  rr_set '.ticket' '{"id": "none-sentry-shop-4f2", "url": ""}'
  SEED_WT="$(wt_create sentry-shop-4f2 fix/sentry-shop-4f2)"
  (cd "$SEED_WT" && echo "phase-a fix" >>app.txt && git add -A &&
    git commit -q -m "fix: phase-a seed [sentry-shop-4f2]")
}

setup() {
  fixsmith_test_setup
  export GITHUB_ORG=acme GITHUB_REPO=shop
  export BRANCH_PREFIX=fix/ TRACKER=none
  export MAX_ROUNDS=3 POLL_INTERVAL_SEC=0 REVIEW_TIMEOUT_MIN=1
  export LINT_CMD=true TEST_CMD=true
  export FAKE_GH_MAP="$TEST_TMP/gh.map"
  export FAKE_CLAUDE_MAP="$TEST_TMP/claude.map"
  phase_b_seed

  # default: CodeRabbit is ready, findings fixtures served per endpoint
  cat >"$FAKE_GH_MAP" <<EOF
pr view 42|$FIX/gh_pr_view_ready.json|0
graphql|$FIX/gh_review_threads.json|0
issues/42/comments|$FIX/gh_issue_comments.json|0
pulls/42/comments|$FIX/gh_inline_comments.json|0
EOF

  # default model: round 1 → one fix, round 2 → clean (ack only)
  cat >"$TEST_TMP/edit.sh" <<'EOF'
echo "review fix applied" >>app.txt
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
once:triaging CodeRabbit review findings|$FIX/envelope_lanes_fix_a.json
triaging CodeRabbit review findings|$FIX/envelope_lanes_done.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
}

teardown() { fixsmith_test_teardown; }

@test "phase-b 2-round simulation ends reporting with a round record" {
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]

  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "reporting" ]
  [ "$(rr_get '.rounds | length')" = "1" ]
  [ "$(rr_get '.rounds[0].n')" = "1" ]
  [ "$(rr_get '.rounds[0].fixed')" = "1" ]
  [[ "$(rr_get '.rounds[0].digest')" =~ ^[0-9a-f]{64}$ ]]
  [ -n "$(rr_get '.rounds[0].commit')" ]

  # round-1 commit exists in the worktree
  subject="$(git -C "$SEED_WT" log -1 --format=%s)"
  [ "$subject" = "fix: address review round 1 [sentry-shop-4f2]" ]
  [[ "$output" == *"DRY_RUN: git -C"*"push origin fix/sentry-shop-4f2"* ]]
  # clean exit: ack reply then @coderabbitai resolve, in that order, DRY_RUN-logged
  [[ "$output" == *"comments/901/replies"* ]]
  [[ "$output" == *"@coderabbitai"*"resolve"* ]]
}

@test "phase-b clean first round: ack posted, resolve, no round record" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
triaging CodeRabbit review findings|$FIX/envelope_lanes_done.json
EOF
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "reporting" ]
  [ "$(rr_get '.rounds | length')" = "0" ]
  [[ "$output" == *"comments/901/replies"* ]]
}

@test "phase-b ack replies are idempotent per fingerprint" {
  cat >"$FAKE_GH_MAP" <<EOF
pr view 42|$FIX/gh_pr_view_ready.json|0
graphql|$FIX/gh_review_threads.json|0
issues/42/comments|$FIX/gh_issue_comments.json|0
pulls/42/comments|$FIX/gh_inline_comments_acked.json|0
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
triaging CodeRabbit review findings|$FIX/envelope_lanes_done.json
EOF
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"ack already posted for fp-nit-1"* ]]
  [[ "$output" != *"comments/901/replies"* ]]
}

@test "phase-b oscillation: identical fix_now set escalates with a PR comment" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
triaging CodeRabbit review findings|$FIX/envelope_lanes_fix_a.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "escalated" ]
  [[ "$(rr_get '.escalation.reason')" == oscillation* ]]
  [ "$(rr_get '.rounds | length')" = "1" ]
  [[ "$output" == *"DRY_RUN: gh pr comment 42"* ]]
  [[ "$output" == *"ESCALATE: oscillation"* ]]
}

@test "phase-b max rounds escalates after MAX_ROUNDS distinct rounds" {
  export MAX_ROUNDS=2
  cat >"$FAKE_CLAUDE_MAP" <<EOF
once:triaging CodeRabbit review findings|$FIX/envelope_lanes_fix_a.json
triaging CodeRabbit review findings|$FIX/envelope_lanes_fix_b.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.rounds | length')" = "2" ]
  [[ "$(rr_get '.escalation.reason')" == "max rounds (2) reached"* ]]
}

@test "phase-b escalate lane stops immediately, before any fix" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
triaging CodeRabbit review findings|$FIX/envelope_lanes_escalate.json
EOF
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.escalation.reason')" == "review escalation: security" ]]
  [ "$(rr_get '.rounds | length')" = "0" ]
  # no fix was attempted
  subject="$(git -C "$SEED_WT" log -1 --format=%s)"
  [ "$subject" = "fix: phase-a seed [sentry-shop-4f2]" ]
}

@test "phase-b review timeout escalates" {
  export REVIEW_TIMEOUT_MIN=0
  cat >"$FAKE_GH_MAP" <<EOF
pr view 42|$FIX/gh_pr_view_quiet.json|0
EOF
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.escalation.reason')" == "review timeout"* ]]
}

@test "phase-b bot-skip message triggers exactly one explicit review request" {
  cat >"$FAKE_GH_MAP" <<EOF
once:pr view 42|$FIX/gh_pr_view_skipped.json|0
pr view 42|$FIX/gh_pr_view_ready.json|0
graphql|$FIX/gh_review_threads.json|0
issues/42/comments|$FIX/gh_issue_comments.json|0
pulls/42/comments|$FIX/gh_inline_comments.json|0
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
triaging CodeRabbit review findings|$FIX/envelope_lanes_done.json
EOF
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]
  [ "$(grep -c 'requesting review explicitly' <<<"$output")" -eq 1 ]
  [[ "$output" == *"@coderabbitai"*"review"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "reporting" ]
}

@test "phase-b does not mistake CodeRabbit's command ack or progress note for a review" {
  export REVIEW_TIMEOUT_MIN=0
  cat >"$FAKE_GH_MAP" <<EOF
pr view 42|$FIX/gh_pr_view_ack_only.json|0
EOF
  run "$PIPELINE" phase-b SHOP-4F2
  # only acks and a placeholder so far: keep waiting (here: time out), never triage
  [ "$status" -eq 2 ]
  [[ "$output" != *"review activity detected"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.escalation.reason')" == "review timeout"* ]]
}

@test "phase-b waits past the ack until the real review lands" {
  cat >"$FAKE_GH_MAP" <<EOF
once:pr view 42|$FIX/gh_pr_view_ack_only.json|0
pr view 42|$FIX/gh_pr_view_ready.json|0
graphql|$FIX/gh_review_threads.json|0
issues/42/comments|$FIX/gh_issue_comments.json|0
pulls/42/comments|$FIX/gh_inline_comments.json|0
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
triaging CodeRabbit review findings|$FIX/envelope_lanes_done.json
EOF
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]
  [ "$(grep -c 'review activity detected' <<<"$output")" -eq 1 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "reporting" ]
}

@test "phase-b accepts a real review even when a finding quotes a notice phrase" {
  cat >"$FAKE_GH_MAP" <<EOF
pr view 42|$FIX/gh_pr_view_review_quotes_notice.json|0
graphql|$FIX/gh_review_threads.json|0
issues/42/comments|$FIX/gh_issue_comments.json|0
pulls/42/comments|$FIX/gh_inline_comments.json|0
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
triaging CodeRabbit review findings|$FIX/envelope_lanes_done.json
EOF
  run "$PIPELINE" phase-b SHOP-4F2 --no-wait
  [ "$status" -eq 0 ]
  [[ "$output" == *"review activity detected"* ]]
}

@test "phase-b drops inline comments whose review thread is already resolved" {
  cat >"$FAKE_GH_MAP" <<EOF
pr view 42|$FIX/gh_pr_view_ready.json|0
graphql|$FIX/gh_review_threads.json|0
issues/42/comments|$FIX/gh_issue_comments.json|0
pulls/42/comments|$FIX/gh_inline_comments_with_resolved.json|0
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
triaging CodeRabbit review findings|$FIX/envelope_lanes_done.json
EOF
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]
  findings="$STATE_ROOT/sentry-shop-4f2/logs/findings-round-1.json"
  # 901 roots an open thread and stays; 800's thread was resolved last round
  jq -e '[.inline_comments[].id] == [901]' "$findings"
  jq -e '[.unresolved_threads[].id] == [901]' "$findings"
}

@test "phase-b --no-wait with no review yet exits 0 and leaves the run for the next tick" {
  cat >"$FAKE_GH_MAP" <<EOF
pr view 42|$FIX/gh_pr_view_quiet.json|0
EOF
  run "$PIPELINE" phase-b SHOP-4F2 --no-wait
  [ "$status" -eq 0 ]
  [[ "$output" == *"leaving it for the next run"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "resolving" ]
  [ "$(rr_get '.escalation')" = "null" ]
}

@test "phase-b --no-wait escalates once the deadline after the last push has passed" {
  export REVIEW_TIMEOUT_MIN=0
  cat >"$FAKE_GH_MAP" <<EOF
pr view 42|$FIX/gh_pr_view_quiet.json|0
EOF
  run "$PIPELINE" phase-b SHOP-4F2 --no-wait
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.escalation.reason')" == "review timeout"* ]]
}

@test "phase-b --no-wait proceeds normally when the review has landed" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
triaging CodeRabbit review findings|$FIX/envelope_lanes_done.json
EOF
  run "$PIPELINE" phase-b SHOP-4F2 --no-wait
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "reporting" ]
}

@test "phase-b does not re-request a review a previous tick already requested" {
  cat >"$FAKE_GH_MAP" <<EOF
pr view 42|$FIX/gh_pr_view_skipped_retriggered.json|0
EOF
  run "$PIPELINE" phase-b SHOP-4F2 --no-wait
  [ "$status" -eq 0 ]
  [[ "$output" != *"requesting review explicitly"* ]]
}

@test "a live lock on the key makes phase-b skip; a stale one is taken over" {
  mkdir -p "$STATE_ROOT/sentry-shop-4f2/.lock"
  sleep 300 &
  holder=$!
  printf '%s\n' "$holder" >"$STATE_ROOT/sentry-shop-4f2/.lock/pid"
  run "$PIPELINE" phase-b SHOP-4F2
  kill "$holder"
  [ "$status" -eq 0 ]
  [[ "$output" == *"another fixsmith process (pid $holder)"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ] # untouched

  wait "$holder" 2>/dev/null || true # now dead: its lock is stale
  cat >"$FAKE_CLAUDE_MAP" <<EOF
triaging CodeRabbit review findings|$FIX/envelope_lanes_done.json
EOF
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"taking over a stale lock"* ]]
  [ "$(rr_get '.status')" = "reporting" ]
  [ ! -e "$STATE_ROOT/sentry-shop-4f2/.lock" ] # released on exit
}

@test "a fresh lock with no PID yet is respected, not taken over" {
  mkdir -p "$STATE_ROOT/sentry-shop-4f2/.lock" # holder between mkdir and PID write
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"another fixsmith process (pid starting)"* ]]
  [ -d "$STATE_ROOT/sentry-shop-4f2/.lock" ]
}

@test "phase-b no-op fix escalates" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
triaging CodeRabbit review findings|$FIX/envelope_lanes_fix_a.json
Apply the fix described|$FIX/envelope_resolve_noop.json
EOF
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.escalation.reason')" == "no-op fix in round 1" ]]
}

@test "phase-b failing tests escalate with the round number" {
  export TEST_CMD=false
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.escalation.reason')" == "tests failed in round 1"* ]]
  [ -f "$STATE_ROOT/sentry-shop-4f2/logs/test.log" ]
}

@test "phase-b budget backstop escalates via cc" {
  export BUDGET_USD_PER_RUN=0.01
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 2 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [[ "$(rr_get '.escalation.reason')" == "budget cap exceeded"* ]]
}

@test "phase-b preconditions: missing run record dies; terminal status exits 0" {
  run "$PIPELINE" phase-b NOPE-1
  [ "$status" -eq 1 ]
  [[ "$output" == *"no run record for sentry-nope-1"* ]]

  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  rr_set '.status' 'reporting'
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to do"* ]]
}

@test "phase-b transitions through resolving during the loop" {
  # TEST_CMD runs mid-round: capture the status the run record has at that moment
  export TEST_CMD="jq -r .status '$STATE_ROOT/sentry-shop-4f2/run.json' >'$TEST_TMP/mid.status'"
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMP/mid.status")" = "resolving" ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "reporting" ]
}

# --- tick: one scheduled pass (scan → phase-b --no-wait → report) -------------

@test "tick advances a run whose review landed all the way to done" {
  export SENTRY_AUTH_TOKEN=fake SENTRY_ORG=acme SENTRY_PROJECT=shop
  export FAKE_CURL_MAP="$TEST_TMP/curl.map"
  cat >"$FAKE_CURL_MAP" <<EOF
/projects/acme/shop/issues/|$FIX/sentry_issue_list_empty.json|0
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
triaging CodeRabbit review findings|$FIX/envelope_lanes_done.json
narrative for the incident-fix report|$FIX/envelope_report.json
EOF
  run "$PIPELINE" tick
  [ "$status" -eq 0 ]
  [[ "$output" == *"tick: complete — reviews checked: 1, reports: 1, failures: 0"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "done" ]
}

@test "tick leaves a run without a review for the next pass" {
  export SENTRY_AUTH_TOKEN=fake SENTRY_ORG=acme SENTRY_PROJECT=shop
  export FAKE_CURL_MAP="$TEST_TMP/curl.map"
  cat >"$FAKE_CURL_MAP" <<EOF
/projects/acme/shop/issues/|$FIX/sentry_issue_list_empty.json|0
EOF
  cat >"$FAKE_GH_MAP" <<EOF
pr view 42|$FIX/gh_pr_view_quiet.json|0
EOF
  run "$PIPELINE" tick
  [ "$status" -eq 0 ]
  [[ "$output" == *"leaving it for the next run"* ]]
  [[ "$output" == *"reports: 0, failures: 0"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "resolving" ]
}

@test "tick rejects arguments" {
  run "$PIPELINE" tick SHOP-4F2
  [ "$status" -eq 1 ]
  [[ "$output" == *"tick takes no arguments"* ]]
}

@test "phase-b stops when a human closed the PR" {
  printf '%s\n' "--json state 42|$FIX/gh_pr_view_closed.json|0" | cat - "$FAKE_GH_MAP" >"$TEST_TMP/gh.map2"
  mv "$TEST_TMP/gh.map2" "$FAKE_GH_MAP"
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "escalated" ]
  [[ "$(rr_get '.escalation.reason')" == "PR #42 was closed without merging"* ]]
  [[ "$output" != *"triaging"* ]]
}

@test "phase-b marks a merged PR done without triaging" {
  printf '%s\n' "--json state 42|$FIX/gh_pr_view_merged.json|0" | cat - "$FAKE_GH_MAP" >"$TEST_TMP/gh.map2"
  mv "$TEST_TMP/gh.map2" "$FAKE_GH_MAP"
  run "$PIPELINE" phase-b SHOP-4F2
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "done" ]
}
