#!/usr/bin/env bash
# ClickUp tracker adapter (SPEC §4) — curl + personal token header.
# Sourced by tracker_load — functions only, no side effects on source.
# Mutations are DRY_RUN-aware: the exact request (sans the Authorization
# header — tokens never reach logs) is logged instead of executed.
#
# Endpoint paths verified against developer.clickup.com on 2026-07-14:
#   POST {api}/list/{list_id}/task           create (body: name, description, tags[])
#   PUT  {api}/task/{task_id}                update (body: status, ...)
#   POST {api}/task/{task_id}/comment        body: comment_text
#   POST {api}/task/{task_id}/attachment     multipart/form-data, field "attachment"
#   GET  {api}/list/{list_id}/task?tags[]=X  find by tag
# Verified against developer.clickup.com on 2026-12-07:
#   GET  {api}/task/{task_id}?include_markdown_description=true  → markdown_description
#   PUT  {api}/task/{task_id}                body: markdown_content (wins over description)
#   GET  {api}/group?team_id=T&group_ids=G   → groups[].members[].id (user groups)
#   POST {api}/task/{task_id}/comment        body: comment[] of {text} and
#                                            {type: "tag", user: {id}} segments
#   POST {api}/list/{list_id}/task           body also takes assignees[] (user ids)
#   GET  {api}/folder/{folder_id}/list       → lists[] with start_date / due_date
#                                            (ms timestamps; a sprint is a list)
#   GET  {api}/team/{team_id}/task?project_ids[]=F&tags[]=X  find by tag in a folder
# The comment API documents no mention of a user group as such (plain "@name"
# text notifies nobody), so tracker::notify mentions each member of the group
# (SPEC §12).
# Auth: "Authorization: $CLICKUP_TOKEN" (personal token, no Bearer prefix).

clickup__api_base() { printf '%s' "${CLICKUP_API_BASE:-https://api.clickup.com/api/v2}"; }

# Every request has a deadline (CLICKUP_TIMEOUT_SEC, default 30): several calls
# run after the PR exists, where a hung connection would hold the run.
clickup__curl() { # <method> <path> [json-body]
  : "${CLICKUP_TOKEN:?clickup tracker: CLICKUP_TOKEN must be set}"
  local method="$1" path="$2" body="${3:-}"
  if [ -n "$body" ]; then
    curl -sS -f --max-time "${CLICKUP_TIMEOUT_SEC:-30}" -X "$method" "$(clickup__api_base)$path" \
      -H "Authorization: $CLICKUP_TOKEN" \
      -H "Content-Type: application/json" \
      --data "$body"
  else
    curl -sS -f --max-time "${CLICKUP_TIMEOUT_SEC:-30}" -X "$method" "$(clickup__api_base)$path" \
      -H "Authorization: $CLICKUP_TOKEN"
  fi
}

# clickup__csv <value> → JSON array of the comma-separated items, trimmed,
# empty ones dropped (tags may contain spaces, so only commas separate).
clickup__csv() {
  jq -cn --arg v "$1" '[$v | split(",")[] | gsub("^\\s+|\\s+$"; "") | select(. != "")]'
}

# clickup__current_sprint_list → id of the list in CLICKUP_SPRINT_FOLDER_ID whose
# start_date..due_date spans now (the latest-started one if several do), or
# nothing when no list does. Exit 1 when the folder cannot be read.
clickup__current_sprint_list() {
  local resp now
  resp="$(clickup__curl GET "/folder/$CLICKUP_SPRINT_FOLDER_ID/list?archived=false")" || return 1
  now="$(date +%s)000"
  printf '%s' "$resp" | jq -r --argjson now "$now" '
    [.lists[]?
     | select(.start_date != null and .due_date != null)
     | select((.start_date | tonumber) <= $now and $now <= (.due_date | tonumber))]
    | sort_by(.start_date | tonumber) | last | .id // empty'
}

# clickup__target_list → the list a new ticket goes to: the current sprint when
# CLICKUP_SPRINT_FOLDER_ID is set and one is running, else CLICKUP_LIST_ID.
clickup__target_list() {
  local id=""
  if [ -n "${CLICKUP_SPRINT_FOLDER_ID:-}" ]; then
    if id="$(clickup__current_sprint_list)" && [ -n "$id" ]; then
      printf '%s\n' "$id"
      return 0
    fi
    [ -n "${CLICKUP_LIST_ID:-}" ] ||
      die "clickup tracker: no sprint in folder $CLICKUP_SPRINT_FOLDER_ID spans today (or it could not be read) and CLICKUP_LIST_ID is not set as a fallback"
    log "WARN: clickup tracker: no sprint in folder $CLICKUP_SPRINT_FOLDER_ID spans today (or it could not be read) — using CLICKUP_LIST_ID"
  fi
  : "${CLICKUP_LIST_ID:?clickup tracker: CLICKUP_LIST_ID must be set}"
  printf '%s\n' "$CLICKUP_LIST_ID"
}

# Extra tags come from TICKET_TAGS (comma-separated; the <tag> argument, the
# incident key, is always first). Assignees come from CLICKUP_ASSIGNEES
# (comma-separated numeric user ids).
tracker::create_ticket() { # <title> <body> <tag> → {"id","url"}
  [ $# -eq 3 ] || die "usage: tracker::create_ticket <title> <body> <tag>"
  local payload resp list tags assignees
  tags="$(clickup__csv "${TICKET_TAGS:-}")"
  assignees="$(clickup__csv "${CLICKUP_ASSIGNEES:-}")"
  printf '%s' "$assignees" | jq -e 'all(.[]; test("^[0-9]+$"))' >/dev/null ||
    die "clickup tracker: CLICKUP_ASSIGNEES must be comma-separated numeric user ids (got '${CLICKUP_ASSIGNEES}')"
  # In a subshell ($(...)): a die inside it only ends the substitution.
  list="$(clickup__target_list)" || die "clickup tracker: no list to create the ticket in"
  [ -n "$list" ] || die "clickup tracker: no list to create the ticket in"
  payload="$(jq -n --arg name "$1" --arg desc "$2" --arg tag "$3" \
    --argjson tags "$tags" --argjson assignees "$assignees" \
    '{name: $name, description: $desc, tags: ([$tag] + ($tags - [$tag]))}
     + (if ($assignees | length) > 0 then {assignees: ($assignees | map(tonumber))} else {} end)')"
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "DRY_RUN: curl -X POST $(clickup__api_base)/list/$list/task --data $payload"
    printf '{"id": "dry-run-ticket", "url": "https://dry.run/ticket"}\n'
    return 0
  fi
  resp="$(clickup__curl POST "/list/$list/task" "$payload")" ||
    die "clickup tracker: create_ticket failed"
  printf '%s' "$resp" | jq -e '.id != null' >/dev/null 2>&1 ||
    die "clickup tracker: unexpected create_ticket response: $(printf '%s' "$resp" | head -c 200)"
  printf '%s' "$resp" | jq '{id: (.id | tostring), url: (.url // "")}'
}

tracker::update_ticket() { # <id> <status>
  [ $# -eq 2 ] || die "usage: tracker::update_ticket <id> <status>"
  local payload
  payload="$(jq -n --arg status "$2" '{status: $status}')"
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "DRY_RUN: curl -X PUT $(clickup__api_base)/task/$1 --data $payload"
    return 0
  fi
  clickup__curl PUT "/task/$1" "$payload" >/dev/null ||
    die "clickup tracker: update_ticket $1 failed"
}

tracker::comment() { # <id> <body>
  [ $# -eq 2 ] || die "usage: tracker::comment <id> <body>"
  local payload
  payload="$(jq -n --arg text "$2" '{comment_text: $text}')"
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "DRY_RUN: curl -X POST $(clickup__api_base)/task/$1/comment --data $payload"
    return 0
  fi
  clickup__curl POST "/task/$1/comment" "$payload" >/dev/null ||
    die "clickup tracker: comment on $1 failed"
}

tracker::attach_file() { # <id> <file-path>
  [ $# -eq 2 ] || die "usage: tracker::attach_file <id> <file>"
  [ -f "$2" ] || die "tracker::attach_file: no such file: $2"
  : "${CLICKUP_TOKEN:?clickup tracker: CLICKUP_TOKEN must be set}"
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "DRY_RUN: curl -X POST $(clickup__api_base)/task/$1/attachment -F attachment=@$2"
    return 0
  fi
  curl -sS -f -X POST "$(clickup__api_base)/task/$1/attachment" \
    -H "Authorization: $CLICKUP_TOKEN" \
    -F "attachment=@$2" >/dev/null ||
    die "clickup tracker: attach_file on $1 failed"
}

# Looks in CLICKUP_LIST_ID and, with CLICKUP_SPRINT_FOLDER_ID, in every list of
# that folder (earlier sprints included) through the workspace task filter.
# Exit 1 = looked and found nothing; exit 2 = could not look (bad config, failed
# request) — callers must not read that as "no ticket".
tracker::find_by_tag() { # <tag> → task id on stdout | exit 1 absent | exit 2 error
  [ $# -eq 1 ] || die "usage: tracker::find_by_tag <tag>"
  local resp id=""
  if [ -z "${CLICKUP_TOKEN:-}" ]; then
    log "clickup tracker: CLICKUP_TOKEN must be set"
    return 2
  fi
  if [ -z "${CLICKUP_SPRINT_FOLDER_ID:-}" ] && [ -z "${CLICKUP_LIST_ID:-}" ]; then
    log "clickup tracker: CLICKUP_LIST_ID must be set"
    return 2
  fi
  if [ -n "${CLICKUP_SPRINT_FOLDER_ID:-}" ] && [ -z "${CLICKUP_TEAM_ID:-}" ]; then
    log "clickup tracker: CLICKUP_SPRINT_FOLDER_ID needs CLICKUP_TEAM_ID (the workspace id) to find tickets across sprints"
    return 2
  fi
  if [ -n "${CLICKUP_LIST_ID:-}" ]; then
    resp="$(clickup__curl GET "/list/$CLICKUP_LIST_ID/task?tags%5B%5D=$1")" || {
      log "clickup tracker: find_by_tag query failed"
      return 2
    }
    id="$(printf '%s' "$resp" | jq -r '.tasks[0].id // empty')" || return 2
  fi
  if [ -z "$id" ] && [ -n "${CLICKUP_SPRINT_FOLDER_ID:-}" ]; then
    resp="$(clickup__curl GET "/team/$CLICKUP_TEAM_ID/task?project_ids%5B%5D=$CLICKUP_SPRINT_FOLDER_ID&tags%5B%5D=$1")" || {
      log "clickup tracker: find_by_tag query in folder $CLICKUP_SPRINT_FOLDER_ID failed"
      return 2
    }
    id="$(printf '%s' "$resp" | jq -r '.tasks[0].id // empty')" || return 2
  fi
  [ -n "$id" ] || return 1
  printf '%s\n' "$id"
}

tracker::link_pr() { # <id> <pr-url> — put the PR link at the top of the description
  [ $# -eq 2 ] || die "usage: tracker::link_pr <id> <pr-url>"
  local resp desc payload
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "DRY_RUN: curl -X PUT $(clickup__api_base)/task/$1 --data {\"markdown_content\": \"Pull request: $2 + current description\"}"
    return 0
  fi
  resp="$(clickup__curl GET "/task/$1?include_markdown_description=true")" || {
    log "clickup tracker: link_pr could not read task $1"
    return 1
  }
  desc="$(printf '%s' "$resp" | jq -r '.markdown_description // .description // ""')" || return 1
  # The exact line link_pr writes: a substring match would take PR 420 for PR 42.
  # A here-string, not a pipe: grep -q stops at the first match, and under
  # pipefail a writer cut off mid-description would read as "not linked".
  if grep -Fxq -- "Pull request: $2" <<<"$desc"; then
    log "clickup tracker: task $1 already links $2"
    return 0
  fi
  payload="$(jq -cn --arg url "$2" --arg desc "$desc" \
    '{markdown_content: ("Pull request: " + $url + (if $desc == "" then "" else "\n\n" + $desc end))}')"
  clickup__curl PUT "/task/$1" "$payload" >/dev/null || {
    log "clickup tracker: link_pr could not update task $1"
    return 1
  }
}

# tracker::notify <id> <text> — comment on the task, mentioning every member of
# the user group CLICKUP_NOTIFY_GROUP_ID (a group id, not its @handle). No group
# configured → nothing to do.
tracker::notify() {
  [ $# -eq 2 ] || die "usage: tracker::notify <id> <text>"
  local group="${CLICKUP_NOTIFY_GROUP_ID:-}" resp members payload
  if [ -z "$group" ]; then
    log "clickup tracker: notify skipped (CLICKUP_NOTIFY_GROUP_ID is empty)"
    return 0
  fi
  if [ -z "${CLICKUP_TEAM_ID:-}" ]; then
    log "clickup tracker: notify needs CLICKUP_TEAM_ID (the workspace id) to read the group"
    return 1
  fi
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "DRY_RUN: curl -X POST $(clickup__api_base)/task/$1/comment --data {\"comment\": [<mention each member of group $group>, {\"text\": \"$2\"}]}"
    return 0
  fi
  resp="$(clickup__curl GET "/group?team_id=$CLICKUP_TEAM_ID&group_ids=$group")" || {
    log "clickup tracker: notify could not read group $group"
    return 1
  }
  members="$(printf '%s' "$resp" | jq -c --arg g "$group" \
    '[.groups[]? | select(.id == $g) | .members[]?.id] | unique')" || return 1
  if [ "$(printf '%s' "$members" | jq 'length')" = "0" ]; then
    log "clickup tracker: group $group not found in workspace $CLICKUP_TEAM_ID, or it has no members"
    return 1
  fi
  payload="$(jq -cn --argjson m "$members" --arg text "$2" \
    '{comment: ([$m[] | {type: "tag", user: {id: .}}, {text: " "}] + [{text: $text}]), notify_all: false}')"
  clickup__curl POST "/task/$1/comment" "$payload" >/dev/null || {
    log "clickup tracker: notify comment on $1 failed"
    return 1
  }
}
