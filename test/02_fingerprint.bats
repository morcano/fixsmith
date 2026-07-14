#!/usr/bin/env bats
# fingerprint() and digest() stability (§6.2, Phase B oscillation guard).

load helpers

setup() { fixsmith_test_setup; }
teardown() { fixsmith_test_teardown; }

@test "fingerprint is stable and matches path:line:sha1 shape" {
  a="$(fingerprint src/app.php 42 'Use strict comparison here')"
  b="$(fingerprint src/app.php 42 'Use strict comparison here')"
  [ "$a" = "$b" ]
  [[ "$a" =~ ^src/app\.php:42:[0-9a-f]{40}$ ]]
}

@test "fingerprint normalizes whitespace in the body" {
  body_messy=$'  Use   strict\n\tcomparison '
  a="$(fingerprint f.php 7 "$body_messy")"
  b="$(fingerprint f.php 7 'Use strict comparison')"
  [ "$a" = "$b" ]
}

@test "fingerprint distinguishes different bodies, lines, and paths" {
  [ "$(fingerprint f.php 7 body-a)" != "$(fingerprint f.php 7 body-b)" ]
  [ "$(fingerprint f.php 7 body-a)" != "$(fingerprint f.php 8 body-a)" ]
  [ "$(fingerprint f.php 7 body-a)" != "$(fingerprint g.php 7 body-a)" ]
}

@test "digest is order-independent over the fingerprint set" {
  d1="$(printf '%s\n' fp-b fp-a fp-c | digest)"
  d2="$(printf '%s\n' fp-a fp-b fp-c | digest)"
  [ "$d1" = "$d2" ]
  [[ "$d1" =~ ^[0-9a-f]{64}$ ]]
}

@test "digest changes when the fingerprint set changes" {
  d1="$(printf '%s\n' fp-a fp-b fp-c | digest)"
  d2="$(printf '%s\n' fp-a fp-b | digest)"
  [ "$d1" != "$d2" ]
}
