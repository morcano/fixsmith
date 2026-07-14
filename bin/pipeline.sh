#!/usr/bin/env bash
# fixsmith entry point (SPEC §5). Phase 2 implements ref parsing and the
# `status` subcommand; run/phase-a/phase-b/report land in Phases 3-5.
set -euo pipefail

BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib.sh
source "$BIN_DIR/lib.sh"

usage() {
  cat >&2 <<'EOF'
usage: pipeline.sh <run | phase-a | phase-b | report | status> <ref> [--source sentry|clickup]

<ref> is a Sentry short ID (PROJ-123) or a ClickUp task URL/ID; the source is
auto-detected by shape (--source overrides, e.g. for ClickUp custom task IDs).
EOF
  exit 64
}

# env_load — load .env from the repo root. The explicit environment wins: a
# variable that is already set (even to empty) is never overwritten, so
# `DRY_RUN=1 ./bin/pipeline.sh …` beats a DRY_RUN=0 line in .env.
env_load() {
  local env_file line name
  env_file="$(fixsmith_root)/.env"
  [ -f "$env_file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *=*) ;;
      *) continue ;;
    esac
    name="${line%%=*}"
    [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    [ -z "${!name+x}" ] || continue
    # Same trust level as `source .env`, but per-line so set vars survive.
    eval "export $line"
  done <"$env_file"
}

cmd_status() { # <key> — print a run.json summary (SPEC §5)
  local key="$1" run_file state_dir
  run_file="$(rr_path "$key")"
  state_dir="$(dirname "$run_file")"
  if [ -f "$run_file" ]; then
    jq -r '
      "key:      " + .incident.key,
      "status:   " + .status,
      "ticket:   " + (if .ticket.id != "" then .ticket.id + " " + .ticket.url else "-" end),
      "pr:       " + (if .pr.number != 0 then "#" + (.pr.number | tostring) + " " + .pr.url else "-" end),
      "rounds:   " + (.rounds | length | tostring),
      "budget:   $" + (.budget.usd_spent | tostring) + " over " + (.budget.calls | tostring) + " call(s)",
      "escalate: " + (if .escalation == null then "-" else .escalation.reason end)
    ' "$run_file"
  elif [ -f "$state_dir/incident.json" ]; then
    log "status: incident fetched for $key but no run started yet"
    jq -r '
      "key:      " + .key,
      "title:    " + .title,
      "url:      " + .url
    ' "$state_dir/incident.json"
  else
    die "status: no state found for $key (expected $run_file)"
  fi
}

main() {
  [ $# -ge 1 ] || usage
  local cmd="$1"
  shift
  env_load

  local ref="" source_override=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --source)
        [ $# -ge 2 ] || die "--source requires a value (sentry|clickup)"
        source_override="$2"
        shift 2
        ;;
      -*)
        die "unknown option: $1"
        ;;
      *)
        [ -z "$ref" ] || die "unexpected argument: $1"
        ref="$1"
        shift
        ;;
    esac
  done
  [ -n "$ref" ] || usage

  local src external_id key
  if [ -n "$source_override" ]; then
    case "$source_override" in
      sentry | clickup) src="$source_override" ;;
      *) die "unknown --source: $source_override (sentry|clickup)" ;;
    esac
  else
    src="$(src_detect "$ref")"
  fi
  external_id="$(src_external_id "$src" "$ref")"
  key="$(incident_key "$src" "$external_id")"

  case "$cmd" in
    status)
      cmd_status "$key"
      ;;
    run | phase-a | phase-b | report)
      die "pipeline.sh $cmd: not implemented yet (lands in Phases 3-5; key would be $key)"
      ;;
    *)
      usage
      ;;
  esac
}

main "$@"
