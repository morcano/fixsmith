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
    'tracker::comment' 'tracker::attach_file' 'tracker::find_by_tag' \
    'tracker::link_pr' 'tracker::notify'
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

@test "none tracker: link_pr and notify only log" {
  TRACKER=none tracker_load
  run tracker::link_pr TK-1 'https://github.com/acme/shop/pull/42'
  [ "$status" -eq 0 ]
  [[ "$output" == *"tracker[none]: link_pr id='TK-1' pr='https://github.com/acme/shop/pull/42'"* ]]
  run tracker::notify TK-1 'Please review/approve'
  [ "$status" -eq 0 ]
  [[ "$output" == *"tracker[none]: notify id='TK-1'"* ]]
}

@test "clickup tracker: link_pr puts the PR link above the current description" {
  export DRY_RUN=0
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/task/86ttnew01?include_markdown_description=true|$FIX/clickup_task_markdown.json|0
/task/86ttnew01||0
EOF
  tracker::link_pr 86ttnew01 'https://github.com/acme/shop/pull/42'
  put="$(grep -F -- '-X PUT' "$FAKE_CURL_LOG")"
  [[ "$put" == *'"markdown_content":"Pull request: https://github.com/acme/shop/pull/42\n\nIncident: https://acme.sentry.io/issues/SHOP-4F2'* ]]
}

@test "clickup tracker: link_pr leaves a description that already has the link" {
  export DRY_RUN=0
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/task/86ttnew01?include_markdown_description=true|$FIX/clickup_task_markdown_linked.json|0
EOF
  run tracker::link_pr 86ttnew01 'https://github.com/acme/shop/pull/42'
  [ "$status" -eq 0 ]
  [[ "$output" == *"already links https://github.com/acme/shop/pull/42"* ]]
  ! grep -Fq -- '-X PUT' "$FAKE_CURL_LOG"
}

@test "clickup tracker: link_pr is not fooled by another PR whose URL starts the same" {
  export DRY_RUN=0
  TRACKER=clickup tracker_load
  jq '.markdown_description |= sub("pull/42"; "pull/420")' \
    "$FIX/clickup_task_markdown_linked.json" >"$TEST_TMP/task.json"
  cat >"$FAKE_CURL_MAP" <<EOF
/task/86ttnew01?include_markdown_description=true|$TEST_TMP/task.json|0
/task/86ttnew01||0
EOF
  tracker::link_pr 86ttnew01 'https://github.com/acme/shop/pull/42'
  grep -F -- '-X PUT' "$FAKE_CURL_LOG" | grep -Fq 'Pull request: https://github.com/acme/shop/pull/42\n\nPull request: https://github.com/acme/shop/pull/420'
}

@test "clickup tracker: link_pr returns non-zero instead of dying when the API fails" {
  export DRY_RUN=0
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/task/86ttnew01||22
EOF
  rc=0
  tracker::link_pr 86ttnew01 'https://github.com/acme/shop/pull/42' 2>/dev/null || rc=$?
  [ "$rc" -eq 1 ] # still here: the shell was not exited
}

@test "clickup tracker: notify mentions every member of the configured group" {
  export DRY_RUN=0 CLICKUP_TEAM_ID=9001
  export CLICKUP_NOTIFY_GROUP_ID=4bfdfcec-6f4f-40a7-b0d6-22660d51d213
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/group?team_id=9001&group_ids=4bfdfcec-6f4f-40a7-b0d6-22660d51d213|$FIX/clickup_groups.json|0
/task/86ttnew01/comment||0
EOF
  tracker::notify 86ttnew01 'Please review/approve'
  post="$(grep -F '/task/86ttnew01/comment' "$FAKE_CURL_LOG")"
  body="{${post#*--data \{}"
  printf '%s' "$body" | jq -e '
    .notify_all == false
    and ([.comment[] | select(.type == "tag") | .user.id] == [301, 302])
    and (.comment[-1].text == "Please review/approve")'
}

@test "clickup tracker: notify does nothing without a group, and needs the workspace id" {
  export DRY_RUN=0
  unset CLICKUP_NOTIFY_GROUP_ID CLICKUP_TEAM_ID
  TRACKER=clickup tracker_load
  run tracker::notify 86ttnew01 'Please review/approve'
  [ "$status" -eq 0 ]
  [[ "$output" == *"notify skipped"* ]]
  export CLICKUP_NOTIFY_GROUP_ID=4bfdfcec-6f4f-40a7-b0d6-22660d51d213
  run tracker::notify 86ttnew01 'Please review/approve'
  [ "$status" -eq 1 ]
  [[ "$output" == *"needs CLICKUP_TEAM_ID"* ]]
  [ ! -s "$FAKE_CURL_LOG" ]
}

@test "clickup tracker: notify fails softly on an unknown or empty group" {
  export DRY_RUN=0 CLICKUP_TEAM_ID=9001 CLICKUP_NOTIFY_GROUP_ID=no-such-group
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/group?team_id=9001|$FIX/clickup_groups_empty.json|0
EOF
  run tracker::notify 86ttnew01 'Please review/approve'
  [ "$status" -eq 1 ]
  [[ "$output" == *"not found in workspace 9001"* ]]
  ! grep -Fq '/comment' "$FAKE_CURL_LOG"
}

@test "clickup tracker: link_pr and notify are only logged under DRY_RUN" {
  export CLICKUP_TEAM_ID=9001 CLICKUP_NOTIFY_GROUP_ID=4bfdfcec-6f4f-40a7-b0d6-22660d51d213
  TRACKER=clickup tracker_load
  run tracker::link_pr 86ttnew01 'https://github.com/acme/shop/pull/42'
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY_RUN: curl -X PUT"*"/task/86ttnew01"* ]]
  run tracker::notify 86ttnew01 'Please review/approve'
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY_RUN: curl -X POST"*"/task/86ttnew01/comment"* ]]
  [ ! -s "$FAKE_CURL_LOG" ]
}

# sprint_lists <current-start-offset-days> <current-due-offset-days> — a sprint
# folder with a past, a "current" and a future sprint plus an undated list;
# dates are relative to now, so the fixture never goes stale.
sprint_lists() {
  local now
  now="$(date +%s)"
  jq -n --argjson now "$now" --argjson s "$1" --argjson d "$2" '
    def ms(days): (($now + days * 86400) * 1000) | tostring;
    {lists: [
      {id: "901182", name: "Sprint 82", start_date: ms(-40), due_date: ms(-8)},
      {id: "901183", name: "Sprint 83", start_date: ms($s), due_date: ms($d)},
      {id: "901184", name: "Sprint 84", start_date: ms(20), due_date: ms(40)},
      {id: "901199", name: "Undated", start_date: null, due_date: null}
    ]}' >"$TEST_TMP/sprints.json"
}

@test "clickup tracker: create_ticket adds TICKET_TAGS and CLICKUP_ASSIGNEES" {
  export DRY_RUN=0 TICKET_TAGS='fixsmith, needs review ,sentry-shop-4f2,' CLICKUP_ASSIGNEES='301, 302'
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/list/901100/task|$FIX/clickup_task_created.json|0
EOF
  tracker::create_ticket 'Title' 'Body' 'sentry-shop-4f2' >/dev/null
  post="$(tr '\n' ' ' <"$FAKE_CURL_LOG")"
  printf '%s' "{${post#*--data \{}" | jq -e '
    .tags == ["sentry-shop-4f2", "fixsmith", "needs review"] and .assignees == [301, 302]'
}

@test "clickup tracker: no extra tags or assignees by default" {
  TRACKER=clickup tracker_load
  run tracker::create_ticket 'Title' 'Body' 'sentry-shop-4f2'
  [ "$status" -eq 0 ]
  [[ "$output" != *"assignees"* ]]
  [[ "$output" == *'"sentry-shop-4f2"'* ]]
}

@test "clickup tracker: a non-numeric CLICKUP_ASSIGNEES fails loudly" {
  export CLICKUP_ASSIGNEES='ada@example.com'
  TRACKER=clickup tracker_load
  run tracker::create_ticket 'Title' 'Body' 'sentry-shop-4f2'
  [ "$status" -ne 0 ]
  [[ "$output" == *"CLICKUP_ASSIGNEES must be comma-separated numeric user ids"* ]]
}

@test "clickup tracker: CLICKUP_SPRINT_FOLDER_ID creates the ticket in the current sprint" {
  export DRY_RUN=0 CLICKUP_SPRINT_FOLDER_ID=7700
  sprint_lists -7 7
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/folder/7700/list|$TEST_TMP/sprints.json|0
/list/901183/task|$FIX/clickup_task_created.json|0
EOF
  out="$(tracker::create_ticket 'Title' 'Body' 'sentry-shop-4f2')"
  printf '%s' "$out" | jq -e '.id == "86ttnew01"'
  grep -Fq -- '-X POST https://api.clickup.com/api/v2/list/901183/task' "$FAKE_CURL_LOG"
}

@test "clickup tracker: no running sprint falls back to CLICKUP_LIST_ID, or fails without one" {
  export DRY_RUN=0 CLICKUP_SPRINT_FOLDER_ID=7700
  sprint_lists 3 10 # nothing spans today
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/folder/7700/list|$TEST_TMP/sprints.json|0
/list/901100/task|$FIX/clickup_task_created.json|0
EOF
  tracker::create_ticket 'Title' 'Body' 'sentry-shop-4f2' >/dev/null 2>"$TEST_TMP/stderr.log"
  grep -Fq 'using CLICKUP_LIST_ID' "$TEST_TMP/stderr.log"
  grep -Fq -- '/list/901100/task' "$FAKE_CURL_LOG"
  unset CLICKUP_LIST_ID
  run tracker::create_ticket 'Title' 'Body' 'sentry-shop-4f2'
  [ "$status" -ne 0 ]
  [[ "$output" == *"CLICKUP_LIST_ID is not set as a fallback"* ]]
}

@test "clickup tracker: an unreadable sprint folder falls back to CLICKUP_LIST_ID" {
  export CLICKUP_SPRINT_FOLDER_ID=7700
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/folder/7700/list||22
EOF
  run tracker::create_ticket 'Title' 'Body' 'sentry-shop-4f2'
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY_RUN: curl -X POST"*"/list/901100/task"* ]]
}

@test "clickup tracker: find_by_tag also searches the sprint folder" {
  export DRY_RUN=0 CLICKUP_SPRINT_FOLDER_ID=7700 CLICKUP_TEAM_ID=9001
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/list/901100/task|$FIX/clickup_task_list_empty.json|0
/team/9001/task?project_ids%5B%5D=7700&tags%5B%5D=sentry-shop-4f2|$FIX/clickup_task_list.json|0
EOF
  [ "$(tracker::find_by_tag sentry-shop-4f2)" = "86d3p8vyr" ]
  unset CLICKUP_TEAM_ID
  run tracker::find_by_tag sentry-shop-4f2
  [ "$status" -eq 2 ]
  [[ "$output" == *"needs CLICKUP_TEAM_ID"* ]]
}

@test "clickup tracker: a failed tag lookup is an error (2), not an absent ticket (1)" {
  export DRY_RUN=0 CLICKUP_SPRINT_FOLDER_ID=7700 CLICKUP_TEAM_ID=9001
  TRACKER=clickup tracker_load
  cat >"$FAKE_CURL_MAP" <<EOF
/list/901100/task|$FIX/clickup_task_list_empty.json|0
/team/9001/task||22
EOF
  run tracker::find_by_tag sentry-shop-4f2
  [ "$status" -eq 2 ]
  # ticket_find_by_tag turns that into a stop instead of "no ticket"
  run ticket_find_by_tag sentry-shop-4f2
  [ "$status" -ne 0 ]
  [[ "$output" == *"not assuming there is none"* ]]
  cat >"$FAKE_CURL_MAP" <<EOF
/list/901100/task|$FIX/clickup_task_list_empty.json|0
/team/9001/task|$FIX/clickup_task_list_empty.json|0
EOF
  run ticket_find_by_tag sentry-shop-4f2
  [ "$status" -eq 1 ]
}
