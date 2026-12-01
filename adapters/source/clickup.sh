#!/usr/bin/env bash
# ClickUp source adapter (SPEC §5 Incident sources → incident.json, §6.0):
# task + description + comments; embedded Sentry issue links are pulled via
# the sentry adapter. Enrichment is best-effort by design: a stale link or
# missing SENTRY_* config logs a WARN and the incident ships without traces —
# the investigate gate then handles the reduced confidence (SPEC §12).
# usage: adapters/source/clickup.sh <task-id | task-url> → incident.json on stdout
#
# Endpoint paths verified against developer.clickup.com on 2026-07-14:
#   GET {api}/task/{task_id}          → id, name, description, text_content, url
#   GET {api}/task/{task_id}/comment  → comments[]: comment_text, user, date
# Auth: "Authorization: $CLICKUP_TOKEN" (personal token, no Bearer prefix).
# ClickUp custom task IDs (custom_task_ids/team_id params) are unsupported in v1.
set -euo pipefail

SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib.sh
source "$SOURCE_DIR/../../bin/lib.sh"

API_BASE="${CLICKUP_API_BASE:-https://api.clickup.com/api/v2}"

clickup_get() { # <path> — authenticated GET; curl -f makes HTTP errors fatal
  curl -sS -f -H "Authorization: $CLICKUP_TOKEN" "$API_BASE$1"
}

main() {
  [ $# -eq 1 ] || die "usage: adapters/source/clickup.sh <task-id | task-url>"
  : "${CLICKUP_TOKEN:?clickup adapter: CLICKUP_TOKEN must be set}"
  local ref="$1" task_id task comments text sentry_links links_json traces key

  task_id="$(src_external_id clickup "$ref")"
  task="$(clickup_get "/task/$task_id")" ||
    die "clickup adapter: task fetch failed for $task_id"
  comments="$(clickup_get "/task/$task_id/comment")" ||
    die "clickup adapter: comment fetch failed for $task_id"

  text="$(printf '%s\n%s' \
    "$(printf '%s' "$task" | jq -r '.description // .text_content // ""')" \
    "$(printf '%s' "$comments" | jq -r '[.comments[]?.comment_text // ""] | join("\n")')")"
  sentry_links="$(printf '%s' "$text" |
    grep -Eo 'https?://[A-Za-z0-9.-]*sentry\.io/[A-Za-z0-9/._-]*issues/([0-9]+|[A-Za-z][A-Za-z0-9_-]*-[A-Za-z0-9]+)' | sort -u || true)"

  traces='[]'
  if [ -n "$sentry_links" ]; then
    if [ -n "${SENTRY_AUTH_TOKEN:-}" ] && [ -n "${SENTRY_ORG:-}" ]; then
      local link enriched
      while IFS= read -r link; do
        if enriched="$("$SOURCE_DIR/sentry.sh" "$link")"; then
          traces="$(jq -n --argjson a "$traces" \
            --argjson b "$(printf '%s' "$enriched" | jq '.stack_traces')" '$a + $b')"
        else
          log "WARN: clickup adapter: sentry enrichment failed for $link — continuing without it"
        fi
      done <<<"$sentry_links"
    else
      log "WARN: clickup adapter: sentry links found but SENTRY_AUTH_TOKEN/SENTRY_ORG unset — skipping enrichment"
    fi
  fi

  links_json="$(printf '%s' "$sentry_links" | jq -R -s 'split("\n") | map(select(length > 0))')"
  key="$(incident_key clickup "$(printf '%s' "$task" | jq -r '.id')")"

  jq -n --argjson task "$task" --argjson comments "$comments" \
    --argjson traces "$traces" --argjson sentry_links "$links_json" --arg key "$key" '
    {
      source: "clickup",
      external_id: ($task.id | tostring),
      key: $key,
      url: ($task.url // ""),
      title: ($task.name // ""),
      description: (
        ($task.description // $task.text_content // "") as $desc
        | ([$comments.comments[]? | ((.user.username // "someone") + ": " + (.comment_text // ""))]
          | join("\n")) as $cmts
        | if $cmts == "" then $desc else $desc + "\n\n--- ticket comments ---\n" + $cmts end
      ),
      stack_traces: $traces,
      links: {sentry: $sentry_links, other: []}
    }'
}

main "$@"
