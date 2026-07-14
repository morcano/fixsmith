#!/usr/bin/env bats
# Phase 6 accept criterion: the newcomer demo runs the full DRY_RUN pipeline
# (phase A → phase B → report) from a clean checkout with no configuration.

load helpers

setup() { fixsmith_test_setup; }
teardown() { fixsmith_test_teardown; }

@test "examples/demo.sh walks the full pipeline to status done" {
  FIXSMITH_DEMO_KEEP=0 run "$BATS_TEST_DIRNAME/../examples/demo.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"phase-a: complete"*"awaiting_review"* ]]
  [[ "$output" == *"no remaining actionable findings"* ]]
  [[ "$output" == *"report: complete"* ]]
  [[ "$output" == *"status:   done"* ]]
  [[ "$output" == *"rounds:   1"* ]]
}
