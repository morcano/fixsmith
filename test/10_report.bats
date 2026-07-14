#!/usr/bin/env bats
# Report phase (SPEC §5): golden-file rendering, delivery, status → done.
# Accept criterion: DRY_RUN=1 ./bin/pipeline.sh report TEST-1 → golden HTML.

load helpers

FIX="$BATS_TEST_DIRNAME/fixtures"
PIPELINE="$BATS_TEST_DIRNAME/../bin/pipeline.sh"

report_seed() { # state left behind by a finished phase-b (status: reporting)
  mkdir -p "$STATE_ROOT/sentry-test-1"
  cp "$FIX/incident_test1.json" "$STATE_ROOT/sentry-test-1/incident.json"
  cp "$FIX/run_reporting.json" "$STATE_ROOT/sentry-test-1/run.json"
}

setup() {
  fixsmith_test_setup
  export TRACKER=none
  export FAKE_CLAUDE_MAP="$TEST_TMP/claude.map"
  cat >"$FAKE_CLAUDE_MAP" <<EOF
narrative for the incident-fix report|$FIX/envelope_report.json
EOF
  report_seed
}

teardown() { fixsmith_test_teardown; }

@test "report TEST-1 produces exactly the golden HTML" {
  run "$PIPELINE" report TEST-1
  [ "$status" -eq 0 ]
  diff "$FIX/report_golden.html" "$STATE_ROOT/sentry-test-1/report.html"
}

@test "report delivers via ticket attachment + PR comment, status → done" {
  run "$PIPELINE" report TEST-1
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-test-1/run.json"
  [ "$(rr_get '.status')" = "done" ]
  [ "$(rr_get '.report.delivered')" = "true" ]
  [ "$(rr_get '.report.path')" = "$STATE_ROOT/sentry-test-1/report.html" ]
  [[ "$output" == *"tracker[none]: attach_file id='none-sentry-test-1'"* ]]
  [[ "$output" == *"DRY_RUN: gh pr comment https://github.com/acme/shop/pull/42"* ]]
  [ "$(rr_get '.budget.calls')" = "4" ] # 3 seeded + write_report
}

@test "report with no rounds renders the clean-review row" {
  RR_FILE="$STATE_ROOT/sentry-test-1/run.json"
  rr_set '.rounds' '[]'
  run "$PIPELINE" report TEST-1
  [ "$status" -eq 0 ]
  grep -Fq 'No review rounds — the first review was clean.' \
    "$STATE_ROOT/sentry-test-1/report.html"
}

@test "report escapes HTML in narrative and run-record prose" {
  RR_FILE="$STATE_ROOT/sentry-test-1/run.json"
  rr_set '.verdict.root_cause' '<script>alert("x")</script> & more'
  run "$PIPELINE" report TEST-1
  [ "$status" -eq 0 ]
  grep -Fq '&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt; &amp; more' \
    "$STATE_ROOT/sentry-test-1/report.html"
  ! grep -Fq '<script>alert' "$STATE_ROOT/sentry-test-1/report.html"
}

@test "report is idempotent once done" {
  run "$PIPELINE" report TEST-1
  [ "$status" -eq 0 ]
  run "$PIPELINE" report TEST-1
  [ "$status" -eq 0 ]
  [[ "$output" == *"already done"* ]]
}

@test "report preconditions: missing state dies; wrong status dies" {
  run "$PIPELINE" report NOPE-1
  [ "$status" -eq 1 ]
  [[ "$output" == *"no run record for sentry-nope-1"* ]]

  RR_FILE="$STATE_ROOT/sentry-test-1/run.json"
  rr_set '.status' 'awaiting_review'
  run "$PIPELINE" report TEST-1
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected 'reporting'"* ]]
}
