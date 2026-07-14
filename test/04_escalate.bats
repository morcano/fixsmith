#!/usr/bin/env bats
# escalate(): terminal, loud, DRY_RUN-aware (SPEC §5 Escalation).

load helpers

setup() { fixsmith_test_setup; }
teardown() { fixsmith_test_teardown; }

@test "escalate sets status, records reason + timestamp, exits 2" {
  rr_init esc-test
  run escalate "tests failed in round 2"
  [ "$status" -eq 2 ]
  [ "$(rr_get '.status')" = "escalated" ]
  [ "$(rr_get '.escalation.reason')" = "tests failed in round 2" ]
  [[ "$(rr_get '.escalation.at')" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]]
}

@test "escalate logs the exact PR comment command under DRY_RUN" {
  rr_init esc-test
  rr_set '.pr' '{"number": 12, "url": "u"}'
  run escalate "oscillation"
  [ "$status" -eq 2 ]
  [[ "$output" == *"ESCALATE: oscillation"* ]]
  [[ "$output" == *"DRY_RUN: gh pr comment 12 --body"* ]]
}

@test "escalate posts the PR comment via gh when DRY_RUN=0" {
  export DRY_RUN=0
  rr_init esc-test
  rr_set '.pr' '{"number": 7, "url": "u"}'
  run escalate "max rounds"
  [ "$status" -eq 2 ]
  grep -Fq 'gh pr comment 7' "$FAKE_GH_LOG"
  grep -Fq 'autopilot escalated: max rounds' "$FAKE_GH_LOG"
}

@test "escalate skips the PR comment when no PR exists yet" {
  rr_init esc-test
  run escalate "gate failed"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no PR yet"* ]]
  [[ "$output" != *"gh pr comment"* ]]
}

@test "escalate notes the ticket when a tracker adapter is loaded" {
  rr_init esc-test
  rr_set '.ticket' '{"id": "TK-9", "url": "u"}'
  tracker::comment() { printf 'tracker::comment %s %s\n' "$1" "$2" >>"$TEST_TMP/tracker.log"; }
  run escalate "review timeout"
  [ "$status" -eq 2 ]
  grep -Fq 'tracker::comment TK-9' "$TEST_TMP/tracker.log"
  grep -Fq 'review timeout' "$TEST_TMP/tracker.log"
}
