#!/usr/bin/env bats
# Phase 2 accept criterion: DRY_RUN=1 ./bin/pipeline.sh status <ref> works for
# a sentry ref and a clickup ref against fixture incident.json files.

load helpers

FIX="$BATS_TEST_DIRNAME/fixtures"
PIPELINE="$BATS_TEST_DIRNAME/../bin/pipeline.sh"

setup() { fixsmith_test_setup; }
teardown() { fixsmith_test_teardown; }

@test "status: sentry ref with a run record prints the summary" {
  mkdir -p "$STATE_ROOT/sentry-shop-4f2"
  cp "$FIX/incident_sentry.json" "$STATE_ROOT/sentry-shop-4f2/incident.json"
  rr_init sentry-shop-4f2 "$STATE_ROOT/sentry-shop-4f2/incident.json"
  run "$PIPELINE" status SHOP-4F2
  [ "$status" -eq 0 ]
  [[ "$output" == *"key:      sentry-shop-4f2"* ]]
  [[ "$output" == *"status:   phase_a"* ]]
  [[ "$output" == *"rounds:   0"* ]]
}

@test "status: a Sentry short-ID link from a triage post resolves to the same key" {
  mkdir -p "$STATE_ROOT/sentry-shop-4f2"
  cp "$FIX/incident_sentry.json" "$STATE_ROOT/sentry-shop-4f2/incident.json"
  rr_init sentry-shop-4f2 "$STATE_ROOT/sentry-shop-4f2/incident.json"
  run "$PIPELINE" status 'https://acme-9b.sentry.io/issues/SHOP-4F2'
  [ "$status" -eq 0 ]
  [[ "$output" == *"key:      sentry-shop-4f2"* ]]
}

@test "status: clickup URL ref with only incident.json reports no run yet" {
  mkdir -p "$STATE_ROOT/clickup-86d3p8vyr"
  cp "$FIX/incident_clickup.json" "$STATE_ROOT/clickup-86d3p8vyr/incident.json"
  run "$PIPELINE" status 'https://app.clickup.com/t/86d3p8vyr'
  [ "$status" -eq 0 ]
  [[ "$output" == *"no run started yet"* ]]
  [[ "$output" == *"key:      clickup-86d3p8vyr"* ]]
}

@test "status: --source clickup overrides sentry-shaped auto-detection" {
  rr_init clickup-bug-123
  run "$PIPELINE" status BUG-123 --source clickup
  [ "$status" -eq 0 ]
  [[ "$output" == *"key:      clickup-bug-123"* ]]
}

@test "status: no state at all dies with the expected path" {
  run "$PIPELINE" status NOPE-1
  [ "$status" -ne 0 ]
  [[ "$output" == *"no state found for sentry-nope-1"* ]]
}

@test "pipeline: usage errors and stateless subcommands fail loudly" {
  run "$PIPELINE"
  [ "$status" -eq 64 ]
  run "$PIPELINE" frobnicate SHOP-4F2
  [ "$status" -eq 64 ]
  run "$PIPELINE" report SHOP-4F2
  [ "$status" -eq 1 ]
  [[ "$output" == *"no run record for sentry-shop-4f2"* ]]
}
