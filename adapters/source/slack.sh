#!/usr/bin/env bash
# Slack triage-post source (optional; SPEC §12 2026-12-01): discovery only.
# usage: adapters/source/slack.sh --list <limit> → JSON array of refs on stdout
#        adapters/source/slack.sh --post <limit> → {"ts": "<post ts>", "refs": [...]}
#        adapters/source/slack.sh --reply <thread-ts> [blocks-json]
#                                         (message text on stdin; with a Block
#                                         Kit array it is the notification
#                                         fallback and the blocks are shown)
#
# --reply is the one write: it posts a threaded reply under the triage post
# (chat.postMessage, needs chat:write) and honours DRY_RUN=1 by logging it.
#
# Some teams already triage incidents into a daily Slack post (a person, a bot
# or a scheduled Claude task writing "these are today's issues"). This adapter
# reads the newest such post in SLACK_TRIAGE_CHANNEL and returns the incident
# links in it, in the order the post lists them — the post's ranking is the
# priority. It never fetches incidents itself: each ref is a Sentry short-ID
# issue URL or a ClickUp task URL, which `pipeline.sh phase-a` routes to the
# sentry/clickup adapters by shape. Nothing here knows any org, channel or post
# wording; all of it is configuration:
#
#   SLACK_BOT_TOKEN              token with channels:history (groups:history
#                                for a private channel)
#   SLACK_TRIAGE_CHANNEL         channel id (C0123…), required
#   SLACK_TRIAGE_LOOKBACK_HOURS  only posts this recent are considered (24)
#   SLACK_TRIAGE_MATCH           optional regex a post must match to count as
#                                the triage post (e.g. "daily triage")
#   SLACK_TRIAGE_STOP_AT         optional regex; links after its first match
#                                are ignored (e.g. a "Low priority" or "Held
#                                back" section the team does not want fixed)
#
# Endpoint verified against api.slack.com on 2026-12-01:
#   GET https://slack.com/api/conversations.history?channel=&oldest=&limit=
#       → {ok, messages[]: {ts, text, attachments[]?: {text, fallback}}},
#         newest first; ok=false carries .error. Links arrive in Slack's
#         <url|label> markup.
set -euo pipefail

SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib.sh
source "$SOURCE_DIR/../../bin/lib.sh"

API_BASE="${SLACK_API_BASE:-https://slack.com/api}"

slack_get() { # <path?query> — authenticated GET
  curl -sS -f -H "Authorization: Bearer $SLACK_BOT_TOKEN" "$API_BASE$1"
}

# triage_post — stdin: conversations.history response → {ts, text} of the
# newest matching post (message text + attachment text, cut at
# SLACK_TRIAGE_STOP_AT), or {ts: "", text: ""} when none matches.
triage_post() {
  jq -c --arg match "${SLACK_TRIAGE_MATCH:-}" --arg stop "${SLACK_TRIAGE_STOP_AT:-}" '
    [.messages[]?
      | select((.subtype // "") | IN("", "bot_message", "thread_broadcast"))
      | {ts: (.ts // ""), text: ([.text // ""] + [.attachments[]? | (.text // .fallback // "")] | join("\n"))}
      | select(.text | test("sentry\\.io/|app\\.clickup\\.com/"))
      | select($match == "" or (.text | test($match; "i")))]
    | first // {ts: "", text: ""}
    | if $stop == "" then . else .text |= sub("(?s)(" + $stop + ").*$"; ""; "i") end'
}

list_post() { # <limit> → {ts, refs}
  local limit="$1" oldest resp post ts text url key out='[]' seen=" "
  [[ "$limit" =~ ^[0-9]+$ ]] || die "slack adapter: --list limit must be a number, got: $limit"
  local hours="${SLACK_TRIAGE_LOOKBACK_HOURS:-24}"
  [[ "$hours" =~ ^[0-9]+$ ]] || die "slack adapter: SLACK_TRIAGE_LOOKBACK_HOURS must be a number, got: $hours"
  oldest=$(($(date +%s) - hours * 3600))
  resp="$(slack_get "/conversations.history?channel=$SLACK_TRIAGE_CHANNEL&oldest=$oldest&limit=100")" ||
    die "slack adapter: conversations.history failed for $SLACK_TRIAGE_CHANNEL"
  printf '%s' "$resp" | jq -e '.ok == true' >/dev/null ||
    die "slack adapter: Slack API error: $(printf '%s' "$resp" | jq -r '.error // "unknown"')"
  post="$(printf '%s' "$resp" | triage_post)"
  ts="$(printf '%s' "$post" | jq -r '.ts')"
  text="$(printf '%s' "$post" | jq -r '.text')"
  if [ -z "$text" ]; then
    log "slack adapter: no triage post with incident links in the last ${hours}h"
    printf '{"ts":"","refs":[]}\n'
    return 0
  fi
  # Slack markup is <url|label>; a URL ends at whitespace, | or >.
  while IFS= read -r url; do
    [ -n "$url" ] || continue
    case "$(_url_host "$url")/${url#*://*/}" in
      app.clickup.com/t/*)
        # a task link: …/t/<id> or …/t/<team>/<id>; anything else is not a ref
        key="$(src_external_id clickup "$url" 2>/dev/null)" || continue
        [[ "$key" =~ ^[A-Za-z0-9]+$ ]] || continue
        key="clickup-$key"
        ;;
      app.clickup.com/*) continue ;;                                # not a task link
      *) key="sentry-$(_sentry_url_short_id "$url")" || continue ;; # numeric ids: skip
    esac
    key="$(printf '%s' "$key" | tr '[:upper:]' '[:lower:]')"
    case "$seen" in *" $key "*) continue ;; esac
    seen+="$key "
    out="$(printf '%s' "$out" | jq --arg u "$url" '. + [$u]')"
  done < <(printf '%s' "$text" | grep -Eo 'https?://[^[:space:]|>]+' || true)
  printf '%s' "$out" | jq -c --arg ts "$ts" --argjson n "$limit" '{ts: $ts, refs: .[0:$n]}'
}

# reply <thread-ts> [blocks-json] — stdin: message text → a reply in the triage
# post's thread. With a Block Kit array (at most 50 blocks, Slack's limit per
# message) the blocks are what the channel sees and the text is the fallback
# for notifications and clients that cannot render blocks.
reply() {
  local thread_ts="$1" blocks="${2:-[]}" text payload resp
  [[ "$thread_ts" =~ ^[0-9]+\.[0-9]+$ ]] || die "slack adapter: --reply needs a message ts, got: $thread_ts"
  text="$(cat)"
  [ -n "$text" ] || die "slack adapter: --reply got an empty message"
  printf '%s' "$blocks" | jq -e 'type == "array" and length <= 50' >/dev/null 2>&1 ||
    die "slack adapter: --reply blocks must be a JSON array of at most 50 blocks"
  payload="$(jq -nc --arg c "$SLACK_TRIAGE_CHANNEL" --arg t "$thread_ts" --arg x "$text" \
    --argjson b "$blocks" \
    '{channel: $c, thread_ts: $t, text: $x, unfurl_links: false, unfurl_media: false}
     + (if ($b | length) > 0 then {blocks: $b} else {} end)')"
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "DRY_RUN: curl -X POST $API_BASE/chat.postMessage --data $payload"
    return 0
  fi
  resp="$(curl -sS -f -X POST -H "Authorization: Bearer $SLACK_BOT_TOKEN" \
    -H 'Content-Type: application/json; charset=utf-8' \
    --data "$payload" "$API_BASE/chat.postMessage")" ||
    die "slack adapter: chat.postMessage failed for $SLACK_TRIAGE_CHANNEL"
  printf '%s' "$resp" | jq -e '.ok == true' >/dev/null ||
    die "slack adapter: Slack API error: $(printf '%s' "$resp" | jq -r '.error // "unknown"')"
}

main() {
  : "${SLACK_BOT_TOKEN:?slack adapter: SLACK_BOT_TOKEN must be set}"
  : "${SLACK_TRIAGE_CHANNEL:?slack adapter: SLACK_TRIAGE_CHANNEL must be set}"
  case "${1:-}" in
    --list) list_post "${2:-5}" | jq -c '.refs' ;;
    --post) list_post "${2:-5}" ;;
    --reply)
      [ $# -eq 2 ] || [ $# -eq 3 ] ||
        die "usage: adapters/source/slack.sh --reply <thread-ts> [blocks-json] (text on stdin)"
      reply "$2" "${3:-[]}"
      ;;
    *) die "usage: adapters/source/slack.sh --list|--post [limit] | --reply <thread-ts> [blocks-json]" ;;
  esac
}

main "$@"
