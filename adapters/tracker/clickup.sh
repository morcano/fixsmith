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
