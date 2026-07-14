#!/usr/bin/env bats
# install.sh --hooks: renders the PreToolUse deny-hook into the target repo
# and the generated command actually blocks protected paths.

load helpers

INSTALL="$BATS_TEST_DIRNAME/../install.sh"

setup() {
  fixsmith_test_setup
  TARGET="$TEST_TMP/target-repo"
  mkdir -p "$TARGET"
}

teardown() { fixsmith_test_teardown; }

@test "install.sh --hooks renders valid JSON with the glob patterns" {
  PROTECTED_PATHS="app/Billing/** database/migrations/**" \
    run "$INSTALL" --hooks "$TARGET"
  [ "$status" -eq 0 ]
  jq -e '.hooks.PreToolUse[0].matcher == "Edit|Write|MultiEdit"' \
    "$TARGET/.claude/settings.local.json"
  cmd="$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$TARGET/.claude/settings.local.json")"
  [[ "$cmd" == *"app/Billing/*|*/app/Billing/*"* ]]
  [[ "$cmd" == *"database/migrations/*"* ]]
  [[ "$cmd" != *'${PROTECTED_CASE_PATTERNS}'* ]]
}

@test "the rendered hook blocks protected paths and allows others" {
  PROTECTED_PATHS="app/Billing/** database/migrations/**" \
    "$INSTALL" --hooks "$TARGET"
  cmd="$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$TARGET/.claude/settings.local.json")"

  run bash -c "printf '%s' '{\"tool_input\":{\"file_path\":\"app/Billing/invoice.php\"}}' | { $cmd; }"
  [ "$status" -eq 2 ]
  [[ "$output" == *"protected path"* ]]

  run bash -c "printf '%s' '{\"tool_input\":{\"file_path\":\"/repo/database/migrations/x.php\"}}' | { $cmd; }"
  [ "$status" -eq 2 ]

  run bash -c "printf '%s' '{\"tool_input\":{\"file_path\":\"src/safe/file.php\"}}' | { $cmd; }"
  [ "$status" -eq 0 ]

  run bash -c "printf '%s' '{\"tool_input\":{}}' | { $cmd; }"
  [ "$status" -eq 0 ] # no file_path → not our concern
}

@test "install.sh --hooks refuses to overwrite an existing settings file" {
  mkdir -p "$TARGET/.claude"
  echo '{"existing": true}' >"$TARGET/.claude/settings.local.json"
  PROTECTED_PATHS="app/Billing/**" run "$INSTALL" --hooks "$TARGET"
  [ "$status" -eq 1 ]
  [[ "$output" == *"already exists"* ]]
  jq -e '.existing == true' "$TARGET/.claude/settings.local.json"
}

@test "install.sh --hooks without a target and without .env exits 64" {
  run env -u PROJECT_PATH "$INSTALL" --hooks
  [ "$status" -eq 64 ]
  [[ "$output" == *"--hooks <target-repo>"* ]]
}

@test "install.sh rejects unknown flags" {
  run "$INSTALL" --frobnicate
  [ "$status" -eq 64 ]
}
