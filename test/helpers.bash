# shellcheck shell=bash
# Shared bats setup/teardown for fixsmith tests. Prepends the fake
# claude/gh/curl shims to PATH, isolates state in a per-test temp dir,
# and sources bin/lib.sh with a fast, DRY_RUN-safe configuration.

fixsmith_test_setup() {
  TEST_TMP="$(mktemp -d)"
  export PATH="$BATS_TEST_DIRNAME/bin:$PATH"
  export STATE_ROOT="$TEST_TMP/state"
  export WT="$TEST_TMP/wt"
  mkdir -p "$WT"
  export DRY_RUN=1
  export CALL_TIMEOUT=30s
  export BUDGET_USD_PER_CALL=0.50
  export BUDGET_USD_PER_RUN=3.00
  export MODEL=fake-model
  export CC_RETRY_DELAYS="0 0 0"
  export FAKE_CLAUDE_COUNT_FILE="$TEST_TMP/claude.count"
  export FAKE_CLAUDE_ARGS_LOG="$TEST_TMP/claude.args"
  export FAKE_GH_LOG="$TEST_TMP/gh.log"
  export FAKE_CURL_LOG="$TEST_TMP/curl.log"
  # shellcheck source=../bin/lib.sh
  source "$BATS_TEST_DIRNAME/../bin/lib.sh"
}

fixsmith_test_teardown() {
  rm -rf "$TEST_TMP"
}
