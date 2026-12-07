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
# The comment API documents no mention of a user group as such (plain "@name"
# text notifies nobody), so tracker::notify mentions each member of the group
# (SPEC §12).
# Auth: "Authorization: $CLICKUP_TOKEN" (personal token, no Bearer prefix).

clickup__api_base() { printf '%s' "${CLICKUP_API_BASE:-https://api.clickup.com/api/v2}"; }

clickup__curl() { # <method> <path> [json-body]
  : "${CLICKUP_TOKEN:?clickup tracker: CLICKUP_TOKEN must be set}"
  local method="$1" path="$2" body="${3:-}"
  if [ -n "$body" ]; then
    curl -sS -f -X "$method" "$(clickup__api_base)$path" \
      -H "Authorization: $CLICKUP_TOKEN" \
      -H "Content-Type: application/json" \
      --data "$body"
  else
    curl -sS -f -X "$method" "$(clickup__api_base)$path" \
      -H "Authorization: $CLICKUP_TOKEN"
  fi
}

tracker::create_ticket() { # <title> <body> <tag> → {"id","url"}
  [ $# -eq 3 ] || die "usage: tracker::create_ticket <title> <body> <tag>"
  : "${CLICKUP_LIST_ID:?clickup tracker: CLICKUP_LIST_ID must be set}"
  local payload resp
  payload="$(jq -n --arg name "$1" --arg desc "$2" --arg tag "$3" \
    '{name: $name, description: $desc, tags: [$tag]}')"
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "DRY_RUN: curl -X POST $(clickup__api_base)/list/$CLICKUP_LIST_ID/task --data $payload"
    printf '{"id": "dry-run-ticket", "url": "https://dry.run/ticket"}\n'
    return 0
  fi
  resp="$(clickup__curl POST "/list/$CLICKUP_LIST_ID/task" "$payload")" ||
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

tracker::find_by_tag() { # <tag> → task id on stdout | exit 1 when absent
  [ $# -eq 1 ] || die "usage: tracker::find_by_tag <tag>"
  : "${CLICKUP_LIST_ID:?clickup tracker: CLICKUP_LIST_ID must be set}"
  local resp id
  resp="$(clickup__curl GET "/list/$CLICKUP_LIST_ID/task?tags%5B%5D=$1")" ||
    die "clickup tracker: find_by_tag query failed"
  id="$(printf '%s' "$resp" | jq -r '.tasks[0].id // empty')"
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
  case "$desc" in
    *"$2"*)
      log "clickup tracker: task $1 already links $2"
      return 0
      ;;
  esac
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
