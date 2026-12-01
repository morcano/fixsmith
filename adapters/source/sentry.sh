#!/usr/bin/env bash
# Sentry source adapter (SPEC §5 Incident sources → incident.json, §6.0).
# usage: adapters/source/sentry.sh <short-id | issue-id | issue-url>
#        → incident.json on stdout
# Short IDs (SHOP-4F2) are the canonical ref; numeric ids and issue URLs are
# accepted for enrichment calls from the clickup adapter.
#
# Endpoint paths verified against docs.sentry.io on 2026-07-14:
#   GET {api}/organizations/{org}/shortids/{short_id}/  → groupId, group, shortId
#   GET {api}/organizations/{org}/issues/{issue_id}/    → shortId, title, culprit,
#                                                         permalink, metadata
#   GET {api}/organizations/{org}/issues/{issue_id}/events/{event_id}/
#       (event_id accepts "latest"; stacktrace frames use camelCase keys:
#        function, filename, absPath, lineNo, colNo)
# List mode (`--list`, for `pipeline.sh scan`), verified 2026-07-15:
#   GET {api}/projects/{org}/{project}/issues/?query=&limit=&sort=date
#       (limit max 100; response items carry shortId; docs mark this endpoint
#        deprecated in favor of the org-scoped one, which filters by numeric
#        project id — the slug-based endpoint matches our config, see SPEC §12)
# Auth: "Authorization: Bearer $SENTRY_AUTH_TOKEN" (scope event:read).
set -euo pipefail

SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib.sh
source "$SOURCE_DIR/../../bin/lib.sh"

API_BASE="${SENTRY_API_BASE:-https://sentry.io/api/0}"

sentry_get() { # <path> — authenticated GET; curl -f makes HTTP errors fatal
  curl -sS -f -H "Authorization: Bearer $SENTRY_AUTH_TOKEN" "$API_BASE$1"
}

sentry_list() { # <query> <limit> → JSON array of short IDs, newest first
  : "${SENTRY_PROJECT:?sentry adapter: SENTRY_PROJECT must be set for --list}"
  local query="$1" limit="$2" enc resp
  [[ "$limit" =~ ^[0-9]+$ ]] || die "sentry adapter: --list limit must be a number, got: $limit"
  enc="$(jq -rn --arg q "$query" '$q | @uri')"
  resp="$(sentry_get "/projects/$SENTRY_ORG/$SENTRY_PROJECT/issues/?query=$enc&limit=$limit&sort=date")" ||
    die "sentry adapter: issue list failed for query '$query'"
  # cap client-side too — never trust the server to honor limit
  printf '%s' "$resp" | jq --argjson n "$limit" '[.[] | .shortId] | .[0:$n]'
}

main() {
  if [ "${1:-}" = "--list" ]; then
    shift
    : "${SENTRY_AUTH_TOKEN:?sentry adapter: SENTRY_AUTH_TOKEN must be set}"
    : "${SENTRY_ORG:?sentry adapter: SENTRY_ORG must be set}"
    sentry_list "${1:-is:unresolved}" "${2:-5}"
    return 0
  fi
  [ $# -eq 1 ] || die "usage: adapters/source/sentry.sh <short-id | issue-id | issue-url> | --list [query] [limit]"
  : "${SENTRY_AUTH_TOKEN:?sentry adapter: SENTRY_AUTH_TOKEN must be set}"
  : "${SENTRY_ORG:?sentry adapter: SENTRY_ORG must be set}"
  local ref="$1" issue_id resolved issue event sid key

  case "$ref" in
    http://* | https://*)
      issue_id="$(printf '%s' "$ref" | sed -E 's#.*/issues/([0-9]+).*#\1#')"
      if ! [[ "$issue_id" =~ ^[0-9]+$ ]]; then
        # short-ID link (…/issues/PROJ-4F2), the form triage posts use
        local url_short
        url_short="$(_sentry_url_short_id "$ref")" ||
          die "sentry adapter: cannot extract an issue id from URL: $ref"
        resolved="$(sentry_get "/organizations/$SENTRY_ORG/shortids/$(src_external_id sentry "$url_short")/")" ||
          die "sentry adapter: short ID lookup failed for $url_short"
        issue_id="$(printf '%s' "$resolved" | jq -r '.groupId // empty')"
        [ -n "$issue_id" ] || die "sentry adapter: short ID lookup returned no groupId for $url_short"
      fi
      ;;
    *[!0-9]*)
      local short
      short="$(src_external_id sentry "$ref")"
      resolved="$(sentry_get "/organizations/$SENTRY_ORG/shortids/$short/")" ||
        die "sentry adapter: short ID lookup failed for $short"
      issue_id="$(printf '%s' "$resolved" | jq -r '.groupId // empty')"
      [ -n "$issue_id" ] || die "sentry adapter: short ID lookup returned no groupId for $short"
      ;;
    *)
      issue_id="$ref"
      ;;
  esac

  issue="$(sentry_get "/organizations/$SENTRY_ORG/issues/$issue_id/")" ||
    die "sentry adapter: issue fetch failed for id $issue_id"
  event="$(sentry_get "/organizations/$SENTRY_ORG/issues/$issue_id/events/latest/")" ||
    die "sentry adapter: latest event fetch failed for id $issue_id"

  sid="$(printf '%s' "$issue" | jq -r '.shortId // empty')"
  [ -n "$sid" ] || die "sentry adapter: issue response has no shortId"
  key="$(incident_key sentry "$sid")"

  jq -n --argjson issue "$issue" --argjson event "$event" --arg key "$key" '
    def render_traces:
      [.entries[]? | select(.type == "exception") | .data.values[]?
        | ((.type // "Error") + ": " + (.value // "")) as $head
        | ([(.stacktrace.frames // [])[]
            | "  at " + (.function // "?") + " ("
              + (.filename // .absPath // "?") + ":"
              + ((.lineNo // "?") | tostring) + ")"] | join("\n")) as $frames
        | if $frames == "" then $head else $head + "\n" + $frames end];
    {
      source: "sentry",
      external_id: $issue.shortId,
      key: $key,
      url: ($issue.permalink // ""),
      title: ($issue.title // ""),
      description: ([($event.message // ""),
                     ($issue.metadata.value // ""),
                     (if ($issue.culprit // "") != "" then "Culprit: " + $issue.culprit else "" end)]
                    | map(select(length > 0)) | join("\n")),
      stack_traces: ($event | render_traces),
      links: {sentry: ([($issue.permalink // "")] | map(select(length > 0))), other: []}
    }'
}

main "$@"
