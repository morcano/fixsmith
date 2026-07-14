#!/usr/bin/env bats
# Phase 0 smoke tests: the scaffold itself is sane.

@test "install.sh exists and is executable" {
  [ -x "$BATS_TEST_DIRNAME/../install.sh" ]
}

@test "bin/pipeline.sh exists and is executable" {
  [ -x "$BATS_TEST_DIRNAME/../bin/pipeline.sh" ]
}

@test "sourcing bin/lib.sh has zero side effects (no output, exit 0)" {
  run bash -c 'source "$0"' "$BATS_TEST_DIRNAME/../bin/lib.sh"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}
