#!/usr/bin/env bats
# Tracker adapters: dispatch by $TRACKER, none (log-only), clickup (curl).

load helpers

FIX="$BATS_TEST_DIRNAME/fixtures"

setup() {
  fixsmith_test_setup
  export FAKE_CURL_MAP="$TEST_TMP/curl.map"
  export CLICKUP_TOKEN=fake-clickup-token
  export CLICKUP_LIST_ID=901100
}

teardown() { fixsmith_test_teardown; }

@test "tracker_load dispatches by \$TRACKER and validates the interface" {
  TRACKER=none tracker_load
  declare -F 'tracker::create_ticket' 'tracker::update_ticket' \
    'tracker::comment' 'tracker::attach_file' 'tracker::find_by_tag'
}

@test "tracker_load defaults to none and rejects unknown trackers" {
  unset TRACKER
  tracker_load
  out="$(tracker::create_ticket 'T' 'B' 'sentry-shop-4f2' 2>/dev/null)"
  printf '%s' "$out" | jq -e '.id == "none-sentry-shop-4f2"'
  run env TRACKER=bogus bash -c \
    "source '$BATS_TEST_DIRNAME/../bin/lib.sh' && tracker_load"
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown tracker 'bogus'"* ]]
}

@test "none tracker: find_by_tag never finds, mutations only log" {
  TRACKER=none tracker_load
  run tracker::find_by_tag sentry-shop-4f2
  [ "$status" -eq 1 ]
  run tracker::comment TK-1 'hello'
  [ "$status" -eq 0 ]
  [[ "$output" == *"tracker[none]: comment id='TK-1'"* ]]
}

@test "github tracker loads as a stub that fails loudly" {
  TRACKER=github tracker_load
  run tracker::create_ticket 'T' 'B' 'tag'
  [ "$status" -ne 0 ]
  [[ "$output" == *"not implemented in v1"* ]]
}

@test "clickup tracker: DRY_RUN logs the exact request, executes nothing" {
  TRACKER=clickup tracker_load
  out="$(tracker::create_ticket 'Title' 'Body' 'sentry-shop-4f2' 2>"$TEST_TMP/stderr.log")"
  printf '%s' "$out" | jq -e '.id == "dry-run-ticket"'
  grep -Fq 'DRY_RUN: curl -X POST' "$TEST_TMP/stderr.log"
  grep -Fq '/list/901100/task' "$TEST_TMP/stderr.log"
  run tracker::comment 86d3p8vyr 'note'
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY_RUN: curl -X POST"* ]]
  [ ! -s "$FAKE_CURL_LOG" ] # no real curl call was made
}

@test "clickup tracker: create_ticket parses id/url from the API response" {
  export DRY_RUN=0
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/list/901100/task|$FIX/clickup_task_created.json|0
EOF
  out="$(tracker::create_ticket 'Title' 'Body' 'sentry-shop-4f2')"
  printf '%s' "$out" | jq -e '
    .id == "86ttnew01" and .url == "https://app.clickup.com/t/86ttnew01"'
  grep -Fq 'sentry-shop-4f2' "$FAKE_CURL_LOG" # tag reached the payload
}

@test "clickup tracker: find_by_tag returns the first match or exit 1" {
  export DRY_RUN=0
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/list/901100/task|$FIX/clickup_task_list.json|0
EOF
  [ "$(tracker::find_by_tag sentry-shop-4f2)" = "86d3p8vyr" ]
  cat >"$FAKE_CURL_MAP" <<EOF
/list/901100/task|$FIX/clickup_task_list_empty.json|0
EOF
  run tracker::find_by_tag sentry-shop-4f2
  [ "$status" -eq 1 ]
}

@test "clickup tracker: comment posts comment_text to the task" {
  export DRY_RUN=0
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/task/86d3p8vyr/comment||0
EOF
  tracker::comment 86d3p8vyr 'autopilot escalated: oscillation'
  grep -Fq '/task/86d3p8vyr/comment' "$FAKE_CURL_LOG"
  grep -Fq 'comment_text' "$FAKE_CURL_LOG"
}
