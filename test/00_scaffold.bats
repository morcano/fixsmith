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

# Log colour. ESC must never reach a non-tty: sweeps get redirected to cron logs
# and piped into grep, and escape bytes there are corruption, not decoration.
esc=$'\033'

@test "log emits no escape sequences when stderr is not a tty" {
  run bash -c 'source "$0"; log "scan: plain"; log "WARN: w"; log "FATAL: f"' \
    "$BATS_TEST_DIRNAME/../bin/lib.sh"
  [[ "$output" != *"$esc"* ]]
  [[ "$output" == *"scan: plain"* ]]
}

@test "log colours by severity prefix when colour is forced" {
  run bash -c 'source "$0"; FIXSMITH_COLOR=1; log "WARN: w"' "$BATS_TEST_DIRNAME/../bin/lib.sh"
  [[ "$output" == *"$esc[33mWARN: w$esc[0m"* ]]
  run bash -c 'source "$0"; FIXSMITH_COLOR=1; log "FATAL: f"' "$BATS_TEST_DIRNAME/../bin/lib.sh"
  [[ "$output" == *"$esc[1;31mFATAL: f$esc[0m"* ]]
  run bash -c 'source "$0"; FIXSMITH_COLOR=1; log "ESCALATE: e"' "$BATS_TEST_DIRNAME/../bin/lib.sh"
  [[ "$output" == *"$esc[1;33mESCALATE: e$esc[0m"* ]]
}

@test "log leaves an unprefixed line uncoloured even when colour is forced" {
  run bash -c 'source "$0"; FIXSMITH_COLOR=1; log "scan: routine progress"' \
    "$BATS_TEST_DIRNAME/../bin/lib.sh"
  # only the dim timestamp is styled; the message itself carries no colour
  [[ "$output" == *"$esc[2m["*"]$esc[0m scan: routine progress" ]]
}

@test "log honours NO_COLOR and TERM=dumb over a forced tty" {
  run bash -c 'source "$0"; NO_COLOR=1; log "FATAL: f"' "$BATS_TEST_DIRNAME/../bin/lib.sh"
  [[ "$output" != *"$esc"* ]]
  run bash -c 'source "$0"; TERM=dumb; log "FATAL: f"' "$BATS_TEST_DIRNAME/../bin/lib.sh"
  [[ "$output" != *"$esc"* ]]
}

@test "FIXSMITH_COLOR=0 disables colour even when forced context would enable it" {
  run bash -c 'source "$0"; FIXSMITH_COLOR=0; log "FATAL: f"' "$BATS_TEST_DIRNAME/../bin/lib.sh"
  [[ "$output" != *"$esc"* ]]
}

@test "log still writes to stderr, not stdout" {
  run bash -c 'source "$0"; log "scan: x" 2>/dev/null' "$BATS_TEST_DIRNAME/../bin/lib.sh"
  [ -z "$output" ]
}
