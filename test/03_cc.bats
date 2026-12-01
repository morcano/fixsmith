#!/usr/bin/env bats
# cc() wrapper (SPEC §7): envsubst resolution, retry/backoff, is_error,
# budget accounting + per-run cap, result/contract validation.

load helpers

setup() {
  fixsmith_test_setup
  rr_init cc-test
  export FAKE_CLAUDE_ENVELOPE="$BATS_TEST_DIRNAME/fixtures/envelope_ok.json"
  PROMPT="$BATS_TEST_DIRNAME/fixtures/prompt_basic.md"
}

teardown() { fixsmith_test_teardown; }

@test "cc happy path echoes .result and accounts cost into the run record" {
  result="$(cc 'Read,Grep,Glob' 12 "$PROMPT" INCIDENT_JSON=/tmp/i.json)"
  printf '%s' "$result" | jq -e '.ok == true'
  [ "$(rr_get '.budget.calls')" = "1" ]
  [ "$(rr_get '.budget.usd_spent')" = "0.05" ]
}

@test "cc passes the SPEC §7 flags to claude" {
  cc 'Read,Grep,Glob' 12 "$PROMPT" INCIDENT_JSON=/tmp/i.json >/dev/null
  grep -Fxq -- '--allowedTools' "$FAKE_CLAUDE_ARGS_LOG"
  grep -Fxq 'Read,Grep,Glob' "$FAKE_CLAUDE_ARGS_LOG"
  grep -Fxq -- '--max-turns' "$FAKE_CLAUDE_ARGS_LOG"
  grep -Fxq '12' "$FAKE_CLAUDE_ARGS_LOG"
  grep -Fxq -- '--max-budget-usd' "$FAKE_CLAUDE_ARGS_LOG"
  grep -Fxq '0.50' "$FAKE_CLAUDE_ARGS_LOG"
  grep -Fxq 'fake-model' "$FAKE_CLAUDE_ARGS_LOG"
  grep -Fxq -- '--output-format' "$FAKE_CLAUDE_ARGS_LOG"
}

@test "cc resolves only the explicit placeholder list via envsubst" {
  cc 'Read' 5 "$PROMPT" INCIDENT_JSON=/state/x/incident.json >/dev/null
  grep -Fq 'incident file: /state/x/incident.json' "$FAKE_CLAUDE_ARGS_LOG"
  grep -Fq 'home stays literal: $HOME' "$FAKE_CLAUDE_ARGS_LOG"
}

@test "cc rejects malformed VAR=value arguments" {
  run cc 'Read' 5 "$PROMPT" not-a-pair
  [ "$status" -ne 0 ]
  run cc 'Read' 5 "$PROMPT" lower_case=1
  [ "$status" -ne 0 ]
}

@test "cc retries transport failures with backoff, then succeeds" {
  export FAKE_CLAUDE_FAIL_TIMES=2
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE_CLAUDE_COUNT_FILE")" = "3" ]
}

@test "cc dies after 1 attempt + 3 retries on persistent transport failure" {
  export FAKE_CLAUDE_FAIL_TIMES=99
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -ne 0 ]
  [ "$(cat "$FAKE_CLAUDE_COUNT_FILE")" = "4" ]
  [[ "$output" == *"failed after 4 attempts"* ]]
}

@test "cc fails hard on is_error without retrying, still accounting cost" {
  export FAKE_CLAUDE_ENVELOPE="$BATS_TEST_DIRNAME/fixtures/envelope_error.json"
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -ne 0 ]
  [ "$(cat "$FAKE_CLAUDE_COUNT_FILE")" = "1" ]
  [[ "$output" == *"is_error"* ]]
  [ "$(rr_get '.budget.calls')" = "1" ]
}

@test "cc escalates when the per-run budget cap is breached" {
  export BUDGET_USD_PER_RUN=1.00
  cat >"$TEST_TMP/envelope.json" <<'EOF'
{"type":"result","subtype":"success","is_error":false,"result":"{\"ok\":true}","total_cost_usd":0.75}
EOF
  export FAKE_CLAUDE_ENVELOPE="$TEST_TMP/envelope.json"
  run cc 'Read' 5 "$PROMPT" # 0.75 <= 1.00 → fine
  [ "$status" -eq 0 ]
  run cc 'Read' 5 "$PROMPT" # 1.50 > 1.00 → escalate, exit 2
  [ "$status" -eq 2 ]
  [ "$(rr_get '.status')" = "escalated" ]
  [[ "$(rr_get '.escalation.reason')" == "budget cap exceeded"* ]]
  [[ "$output" == *"ESCALATE"* ]]
}

@test "cc omits --max-budget-usd when the per-call cap is 0 (SPEC §7)" {
  export BUDGET_USD_PER_CALL=0
  cc 'Read' 5 "$PROMPT" >/dev/null
  run grep -Fxq -- '--max-budget-usd' "$FAKE_CLAUDE_ARGS_LOG"
  [ "$status" -ne 0 ]
  # the surrounding flags must survive the omission
  grep -Fxq -- '--max-turns' "$FAKE_CLAUDE_ARGS_LOG"
  grep -Fxq 'fake-model' "$FAKE_CLAUDE_ARGS_LOG"
}

@test "cc still accounts cost when the caps are disabled" {
  export BUDGET_USD_PER_CALL=0 BUDGET_USD_PER_RUN=0
  cc 'Read' 5 "$PROMPT" >/dev/null
  [ "$(rr_get '.budget.calls')" = "1" ]
  [ "$(rr_get '.budget.usd_spent')" = "0.05" ]
}

@test "cc does not escalate on a per-run cap of 0, however much is spent" {
  export BUDGET_USD_PER_RUN=0
  cat >"$TEST_TMP/envelope.json" <<'EOF'
{"type":"result","subtype":"success","is_error":false,"result":"{\"ok\":true}","total_cost_usd":99.00}
EOF
  export FAKE_CLAUDE_ENVELOPE="$TEST_TMP/envelope.json"
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -eq 0 ]
  [ "$(rr_get '.status')" != "escalated" ]
  [ "$(rr_get '.budget.usd_spent')" = "99" ]
}

@test "cc logs a pre-flight context estimate before invoking claude" {
  run cc 'Read,Grep,Glob' 12 "$PROMPT" INCIDENT_JSON=/tmp/i.json
  [ "$status" -eq 0 ]
  [[ "$output" == *"prompt_basic.md — prompt "* ]]
  [[ "$output" == *"tok (floor"* ]]
  [[ "$output" == *"tools: Read,Grep,Glob"* ]]
}

@test "cc logs real token usage from the envelope after the call" {
  cat >"$TEST_TMP/envelope.json" <<'EOF'
{"type":"result","subtype":"success","is_error":false,"num_turns":3,"result":"{\"ok\":true}","total_cost_usd":0.05,"usage":{"input_tokens":7,"output_tokens":11,"cache_read_input_tokens":26684,"cache_creation_input_tokens":18720}}
EOF
  export FAKE_CLAUDE_ENVELOPE="$TEST_TMP/envelope.json"
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"in=7 out=11 cache_read=26684 cache_write=18720"* ]]
  [[ "$output" == *"turns=3"* ]]
}

@test "cc survives an envelope carrying no usage block" {
  run cc 'Read' 5 "$PROMPT" # envelope_ok.json fixture has no .usage
  [ "$status" -eq 0 ]
  [[ "$output" == *"in=0 out=0"* ]]
}

@test "cc does not retry a terminal error_max_turns envelope" {
  cat >"$TEST_TMP/envelope.json" <<'EOF'
{"type":"result","subtype":"error_max_turns","is_error":false,"result":"","total_cost_usd":0.66}
EOF
  export FAKE_CLAUDE_ENVELOPE="$TEST_TMP/envelope.json"
  export FAKE_CLAUDE_EXIT=1
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -ne 0 ]
  [ "$(cat "$FAKE_CLAUDE_COUNT_FILE")" = "1" ]
  [[ "$output" == *"terminal error_max_turns"* ]]
  [[ "$output" != *"retry 1/3"* ]]
  # the call was billed even though it failed
  [ "$(rr_get '.budget.usd_spent')" = "0.66" ]
}

@test "cc does not retry a terminal error_max_budget_usd envelope" {
  cat >"$TEST_TMP/envelope.json" <<'EOF'
{"type":"result","subtype":"error_max_budget_usd","is_error":false,"result":"","total_cost_usd":0.50}
EOF
  export FAKE_CLAUDE_ENVELOPE="$TEST_TMP/envelope.json"
  export FAKE_CLAUDE_EXIT=1
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -ne 0 ]
  [ "$(cat "$FAKE_CLAUDE_COUNT_FILE")" = "1" ]
  [[ "$output" == *"terminal error_max_budget_usd"* ]]
}

@test "cc still retries a transport failure that carries no envelope" {
  export FAKE_CLAUDE_FAIL_TIMES=2
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE_CLAUDE_COUNT_FILE")" = "3" ]
}

@test "cc passes --json-schema when CC_JSON_SCHEMA is set" {
  CC_JSON_SCHEMA="$(contract_schema_verdict)" cc 'Read' 5 "$PROMPT" >/dev/null
  grep -Fxq -- '--json-schema' "$FAKE_CLAUDE_ARGS_LOG"
  grep -Fq 'incident_key' "$FAKE_CLAUDE_ARGS_LOG"
}

@test "cc omits --json-schema when CC_JSON_SCHEMA is unset" {
  cc 'Read' 5 "$PROMPT" >/dev/null
  run grep -Fxq -- '--json-schema' "$FAKE_CLAUDE_ARGS_LOG"
  [ "$status" -ne 0 ]
}

@test "cc rejects a CC_JSON_SCHEMA that is not valid JSON" {
  export CC_JSON_SCHEMA='{not json'
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"CC_JSON_SCHEMA is not valid JSON"* ]]
}

@test "every contract_schema_* emits valid JSON Schema" {
  for c in verdict resolve report lanes; do
    run "contract_schema_$c"
    [ "$status" -eq 0 ]
    printf '%s' "$output" | jq -e '.type == "object" and (.required | length > 0)'
  done
}

@test "cc prefers .structured_output over the free-text .result" {
  cat >"$TEST_TMP/envelope.json" <<'EOF'
{"type":"result","subtype":"success","is_error":false,"result":"Here you go: done.","structured_output":{"ok":true,"n":2},"total_cost_usd":0.01}
EOF
  export FAKE_CLAUDE_ENVELOPE="$TEST_TMP/envelope.json"
  result="$(cc 'Read' 5 "$PROMPT")"
  printf '%s' "$result" | jq -e '.ok == true and .n == 2'
}

@test "cc rejects a result that is not valid JSON" {
  cat >"$TEST_TMP/envelope.json" <<'EOF'
{"type":"result","subtype":"success","is_error":false,"result":"Sorry, here is prose instead.","total_cost_usd":0.01}
EOF
  export FAKE_CLAUDE_ENVELOPE="$TEST_TMP/envelope.json"
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not valid JSON"* ]]
}

@test "cc validates the result against the CC_CONTRACT_JQ hook" {
  export CC_CONTRACT_JQ='.ok == true'
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -eq 0 ]
  export CC_CONTRACT_JQ='(.confidence | type) == "number"'
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"violates contract check"* ]]
}

# --- pr_title (SPEC §6.1) ----------------------------------------------------
# The title reaches git and GitHub, so bash never takes the model's word for it.

@test "pr_title_sanitize passes a well-formed title through untouched" {
  run pr_title_sanitize '{"pr_title":"Guard cart.total against an empty cart"}' "fallback"
  [ "$output" = "Guard cart.total against an empty cart" ]
}

@test "pr_title_sanitize falls back when pr_title is missing or empty" {
  run pr_title_sanitize '{"pr_title":""}' "Sentry: TypeError in renderTotal"
  [ "$output" = "Sentry: TypeError in renderTotal" ]
  run pr_title_sanitize '{}' "Sentry: TypeError in renderTotal"
  [ "$output" = "Sentry: TypeError in renderTotal" ]
}

@test "pr_title_sanitize keeps only the first line" {
  run pr_title_sanitize '{"pr_title":"Guard cart.total\n\nlong body here"}' "fb"
  [ "$output" = "Guard cart.total" ]
}

@test "pr_title_sanitize truncates on a word boundary, never mid-word" {
  local long='{"pr_title":"Removed the captureSentryMessage Turnstile script already loaded call from the initialisation path"}'
  run pr_title_sanitize "$long" "fb"
  [ "${#output}" -le 72 ]
  [[ "$output" == *"…" ]]
  # the shipped bug: cut -c1-72 ended mid-word. The break must be at whitespace.
  [[ "$output" != *"alread…" ]]
  [[ "$output" == "Removed the captureSentryMessage Turnstile script already loaded"* ]]
}

@test "pr_title_sanitize truncates an over-long fallback too" {
  local fb="Illuminate Database QueryException SQLSTATE 40001 Serialization failure 1213 Deadlock found when trying to get lock"
  run pr_title_sanitize '{}' "$fb"
  [ "${#output}" -le 72 ]
  [[ "$output" == *"…" ]]
}

@test "pr_title_sanitize strips surrounding whitespace" {
  run pr_title_sanitize '{"pr_title":"   Guard cart.total   "}' "fb"
  [ "$output" = "Guard cart.total" ]
}

@test "the §6.1 contract requires a non-empty pr_title" {
  run bash -c 'source "$0"; printf "%s" "$1" | jq -e "$(contract_jq_verdict)" >/dev/null' \
    "$BATS_TEST_DIRNAME/../bin/lib.sh" \
    '{"incident_key":"k","root_cause":"r","confidence":0.9,"auto_fixable":true,"files":[],"risk_flags":[],"fix_plan":"f"}'
  [ "$status" -ne 0 ] # missing pr_title
  run bash -c 'source "$0"; printf "%s" "$1" | jq -e "$(contract_jq_verdict)" >/dev/null' \
    "$BATS_TEST_DIRNAME/../bin/lib.sh" \
    '{"incident_key":"k","pr_title":"","root_cause":"r","confidence":0.9,"auto_fixable":true,"files":[],"risk_flags":[],"fix_plan":"f"}'
  [ "$status" -ne 0 ] # empty pr_title
}

@test "the §6.1 schema bounds pr_title to a subject line" {
  run contract_schema_verdict
  printf '%s' "$output" | jq -e '.properties.pr_title.maxLength == 72'
  printf '%s' "$output" | jq -e '.properties.pr_title.minLength == 1'
  printf '%s' "$output" | jq -e '.required | index("pr_title") != null'
}

@test "cc does not retry an is_error envelope that exits non-zero, and shows its message" {
  # what the real CLI does for e.g. a bad --model: exit 1, subtype "success"
  cat >"$TEST_TMP/envelope.json" <<'EOF'
{"type":"result","subtype":"success","is_error":true,"result":"There's an issue with the selected model (claude-nope). It may not exist or you may not have access to it.","total_cost_usd":0}
EOF
  export FAKE_CLAUDE_ENVELOPE="$TEST_TMP/envelope.json"
  export FAKE_CLAUDE_EXIT=1
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -ne 0 ]
  [ "$(cat "$FAKE_CLAUDE_COUNT_FILE")" = "1" ]
  [[ "$output" != *"retry 1/3"* ]]
  [[ "$output" == *"issue with the selected model"* ]]
}

@test "cc retries an is_error envelope for an API overload, naming the error" {
  cat >"$TEST_TMP/envelope.json" <<'EOF'
{"type":"result","subtype":"success","is_error":true,"result":"API Error: 529 {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\"}}","total_cost_usd":0}
EOF
  export FAKE_CLAUDE_ENVELOPE="$TEST_TMP/envelope.json"
  export FAKE_CLAUDE_EXIT=1
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -ne 0 ]
  [ "$(cat "$FAKE_CLAUDE_COUNT_FILE")" = "4" ]
  [[ "$output" == *"retry 1/3"*"API Error: 529"* ]]
}

@test "cc retries an is_error envelope for a refused API connection" {
  cat >"$TEST_TMP/envelope.json" <<'EOF'
{"type":"result","subtype":"success","is_error":true,"result":"API Error: Unable to connect to API (ConnectionRefused)","total_cost_usd":0}
EOF
  export FAKE_CLAUDE_ENVELOPE="$TEST_TMP/envelope.json"
  export FAKE_CLAUDE_EXIT=1
  run cc 'Read' 5 "$PROMPT"
  [ "$status" -ne 0 ]
  [ "$(cat "$FAKE_CLAUDE_COUNT_FILE")" = "4" ]
}
