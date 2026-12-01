# shellcheck shell=bash
# Shared bats setup/teardown for fixsmith tests. Prepends the fake
# claude/gh/curl shims to PATH, isolates state in a per-test temp dir,
# and sources bin/lib.sh with a fast, DRY_RUN-safe configuration.

fixsmith_test_setup() {
  TEST_TMP="$(mktemp -d)"
  # pipeline.sh prepends Homebrew's bin dirs on macOS when they are missing from
  # PATH; list them here, after the fakes, so they never shadow claude/gh/curl.
  local brew_dirs="" d
  for d in /usr/local/bin /opt/homebrew/bin; do
    [ -d "$d" ] && brew_dirs+="$d:"
  done
  export PATH="$BATS_TEST_DIRNAME/bin:$brew_dirs$PATH"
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

# fixsmith_make_target_repo — seed → bare origin → project clone, so that
# origin/main exists in the project (worktrees branch off it). Exports
# PROJECT_PATH and BASE_BRANCH.
fixsmith_make_target_repo() {
  local seed="$TEST_TMP/seed" origin="$TEST_TMP/origin.git" proj="$TEST_TMP/project"
  git init -q "$seed"
  (
    cd "$seed" &&
      git config user.email test@example.com && git config user.name "Test" &&
      echo 'app v1' >app.txt && git add app.txt && git commit -q -m 'init' &&
      git branch -q -M main
  )
  git clone -q --bare "$seed" "$origin"
  git clone -q "$origin" "$proj" 2>/dev/null
  (cd "$proj" && git config user.email test@example.com && git config user.name "Test")
  export PROJECT_PATH="$proj"
  export BASE_BRANCH=main
}
