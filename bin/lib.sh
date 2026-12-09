#!/usr/bin/env bash
# fixsmith helper library — functions only, prefixed by domain (rr_* run
# record, gh_*, tracker::*, cc). Sourcing this file must have zero side
# effects (CLAUDE.md), so it sets no shell options and runs no top-level
# code; executable callers own `set -euo pipefail` and configuration.
# Internal helpers use a leading underscore as their "domain".
#
# Portability notes (target: Linux/macOS/WSL2):
#   - sha1/sha256: GNU sha*sum preferred, BSD `shasum` fallback (macOS).
#   - timeout: GNU coreutils `timeout` preferred, `gtimeout` fallback
#     (macOS: brew install coreutils); with neither, runs unbounded + warns.

# ---------------------------------------------------------------- logging ---

# Colour is opt-out and decided once, on first use rather than at source time
# (this file must stay side-effect-free on source). Disabled unless stderr is a
# terminal, so redirecting a sweep to a file or a cron log stays plain text and
# greppable. Honours the NO_COLOR convention (https://no-color.org) and TERM=dumb;
# FIXSMITH_COLOR=1 forces it on (for a pager/CI that lies about being a tty), 0 off.
_log_color_enabled() {
  if [ -z "${_LOG_COLOR:-}" ]; then
    case "${FIXSMITH_COLOR:-}" in
      1) _LOG_COLOR=1 ;;
      0) _LOG_COLOR=0 ;;
      *)
        if [ -z "${NO_COLOR:-}" ] && [ -t 2 ] && [ "${TERM:-dumb}" != "dumb" ]; then
          _LOG_COLOR=1
        else
          _LOG_COLOR=0
        fi
        ;;
    esac
  fi
  [ "$_LOG_COLOR" = "1" ]
}

# Severity is already carried by the message prefix (die/escalate/WARN callers
# established that vocabulary), so log() reads it rather than making every call
# site pass a level. Unprefixed lines stay uncoloured — routine progress should
# not compete with a real warning for attention.
log() {
  local ts msg sgr="" dim="" off=""
  ts="$(date '+%Y-%m-%dT%H:%M:%S')"
  msg="$*"
  if _log_color_enabled; then
    off=$'\033[0m'
    dim=$'\033[2m'
    case "$msg" in
      "FATAL: "*) sgr=$'\033[1;31m' ;;    # bold red — the run is over
      "ESCALATE: "*) sgr=$'\033[1;33m' ;; # bold yellow — needs a human
      "WARN: "*) sgr=$'\033[33m' ;;       # yellow — degraded, still going
      "cc: "*) sgr=$'\033[36m' ;;         # cyan — model call boundaries
      *) sgr="" ;;
    esac
  fi
  printf '%s[%s]%s %s%s%s\n' "$dim" "$ts" "$off" "$sgr" "$msg" "${sgr:+$off}" >&2
}

die() {
  log "FATAL: $*"
  exit 1
}

# Central DRY_RUN choke point: every side-effect helper (git push, gh
# mutations, tracker curl) must go through here. DRY_RUN=1 logs the exact
# command (shell-quoted, reproducible) instead of executing it.
side_effect() {
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "DRY_RUN: $(printf '%q ' "$@")"
  else
    "$@"
  fi
}

fixsmith_root() { # repo root; override with FIXSMITH_ROOT if cwd has moved
  if [ -n "${FIXSMITH_ROOT:-}" ]; then
    printf '%s' "$FIXSMITH_ROOT"
  else
    (cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
  fi
}

require_env() { # <var>... — die when any is unset or empty
  local v
  for v in "$@"; do
    [ -n "${!v:-}" ] || die "required configuration is unset: $v (see .env.example)"
  done
}

_abspath() { # <path> → absolute path (textual, no symlink resolution)
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s/%s\n' "$(pwd)" "$1" ;;
  esac
}

# ---------------------------------------------------------------- hashing ---

_sha1() {
  if command -v sha1sum >/dev/null 2>&1; then
    sha1sum | awk '{print $1}'
  else
    shasum -a 1 | awk '{print $1}'
  fi
}

_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

_timeout() { # <duration> <cmd...>
  if command -v timeout >/dev/null 2>&1; then
    timeout "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$@"
  else
    log "WARN: no timeout/gtimeout binary; running without a time limit"
    shift
    "$@"
  fi
}

# fingerprint <path> <line> <body> → "path:line:sha1(normalized body)" (§6.2).
# Body is normalized (newlines/tabs → spaces, runs collapsed, ends trimmed)
# so cosmetic re-rendering of a finding keeps a stable identity.
fingerprint() {
  [ $# -eq 3 ] || die "usage: fingerprint <path> <line> <body>"
  local norm sha
  norm="$(printf '%s' "$3" | tr '\r\n\t' '   ' | tr -s ' ' | sed -e 's/^ //' -e 's/ $//')"
  sha="$(printf '%s' "$norm" | _sha1)"
  printf '%s:%s:%s\n' "$1" "$2" "$sha"
}

# digest — stdin: newline-separated fingerprints → sha256 of the sorted set.
# Order-independent: used for the oscillation guard (SPEC §5 Phase B).
digest() {
  LC_ALL=C sort | _sha256
}

# ------------------------------------------------------------ ref / source --

# _sentry_url_short_id <url> → the short ID a Sentry issue URL carries in its
# /issues/<id> segment, or exit 1 when that segment is missing or numeric.
# Links in Sentry digests and Slack triage posts use the short-ID form
# (…sentry.io/issues/PROJ-4F2); a numeric group id would yield a second key for
# the same issue and defeat idempotency, so it is never accepted here (SPEC §12).
_sentry_url_short_id() {
  local url="$1" host path seg org=""
  host="$(_url_host "$url")"
  case "$host" in
    sentry.io | *.sentry.io) ;;
    *) return 1 ;;
  esac
  # Drop query and fragment first, so "?next=/issues/X" is never read as a
  # path; then require a path after the authority.
  path="${url%%#*}"
  path="${path%%\?*}"
  path="${path#*://}"
  case "$path" in
    */*) path="/${path#*/}" ;;
    *) return 1 ;;
  esac
  case "$path" in
    */issues/*) ;;
    *) return 1 ;;
  esac
  seg="${path#*/issues/}"
  seg="${seg%%/*}"
  [[ "$seg" =~ ^[A-Za-z][A-Za-z0-9_-]*-[A-Za-z0-9]+$ ]] || return 1
  # A short ID is only unique within its organization. When the link names one
  # (…/organizations/<org>/… or <org>.sentry.io) and it is not ours, the same
  # short ID could resolve to an unrelated issue under SENTRY_ORG — refuse it.
  # Both places can name an org (<org>.sentry.io/organizations/<org>/…); each
  # one named must match. Region and apex hosts name none.
  local -a orgs=()
  case "$host" in
    sentry.io | us.sentry.io | de.sentry.io | www.sentry.io) ;;
    *.sentry.io) orgs+=("${host%.sentry.io}") ;;
  esac
  case "$path" in
    /organizations/*)
      org="${path#/organizations/}"
      orgs+=("${org%%/*}")
      ;;
  esac
  if [ -n "${SENTRY_ORG:-}" ]; then
    for org in ${orgs[@]+"${orgs[@]}"}; do # empty-array safe under set -u on bash < 4.4
      if [ "$org" != "$SENTRY_ORG" ]; then
        log "WARN: Sentry link belongs to organization '$org', not SENTRY_ORG '$SENTRY_ORG' — ignoring: $url"
        return 1
      fi
    done
  fi
  printf '%s\n' "$seg"
}

# _url_host <url> → lowercase host of an http(s) URL (no port, no userinfo), so
# source detection reads the host, never a look-alike in the path or query.
_url_host() {
  local h="${1#*://}"
  h="${h%%[/?#]*}"
  h="${h##*@}"
  h="${h%%:*}"
  printf '%s\n' "$h" | tr '[:upper:]' '[:lower:]'
}

# src_detect <ref> → sentry|clickup (SPEC §5: auto-detect by shape).
# Sentry refs are short IDs, or issue URLs that carry the short ID (the form
# the daily triage posts link to). Numeric-id Sentry URLs are rejected so that
# one issue never yields two keys and breaks idempotency.
# ClickUp custom task IDs (BUG-123) collide with the sentry shape — callers
# must pass --source clickup for those (SPEC §12).
src_detect() {
  [ $# -eq 1 ] || die "usage: src_detect <ref>"
  local ref="$1"
  case "$ref" in
    http://* | https://*)
      if [ "$(_url_host "$ref")" = "app.clickup.com" ]; then
        printf 'clickup\n'
        return 0
      fi
      if _sentry_url_short_id "$ref" >/dev/null; then
        printf 'sentry\n'
        return 0
      fi
      die "src_detect: unsupported URL (for Sentry pass the short ID or a /issues/<SHORT-ID> link): $ref"
      ;;
  esac
  if [[ "$ref" =~ ^[A-Za-z][A-Za-z0-9_-]*-[A-Za-z0-9]+$ ]]; then
    printf 'sentry\n'
  elif [[ "$ref" =~ ^#?[A-Za-z0-9]+$ ]]; then
    printf 'clickup\n'
  else
    die "src_detect: cannot auto-detect source for ref: $ref (use --source sentry|clickup)"
  fi
}

# src_external_id <source> <ref> → canonical external id (§6.0): sentry short
# IDs are uppercased; ClickUp URLs/#ids are reduced to the bare task id.
src_external_id() {
  [ $# -eq 2 ] || die "usage: src_external_id <source> <ref>"
  local source="$1" ref="$2" id
  case "$source" in
    sentry)
      case "$ref" in
        http://* | https://*)
          ref="$(_sentry_url_short_id "$ref")" ||
            die "src_external_id: no short ID in Sentry URL (numeric ids are not accepted): $ref"
          ;;
      esac
      printf '%s\n' "$ref" | tr '[:lower:]' '[:upper:]'
      ;;
    clickup)
      id="$ref"
      case "$id" in
        http://* | https://*)
          id="${id%%\?*}" # drop query string
          id="${id%/}"    # drop trailing slash
          id="${id##*/}"  # keep last path segment
          ;;
      esac
      id="${id#\#}"
      [ -n "$id" ] || die "src_external_id: cannot extract a ClickUp task id from: $ref"
      printf '%s\n' "$id"
      ;;
    *)
      die "src_external_id: unknown source: $source"
      ;;
  esac
}

# incident_key <source> <external_id> → global idempotency key (§6.0):
# lowercase "<source>-<external_id>"; anything outside [a-z0-9-] becomes '-'
# (the key names the state dir, branch suffix, ticket tag, and PR marker).
incident_key() {
  [ $# -eq 2 ] || die "usage: incident_key <source> <external_id>"
  printf '%s-%s\n' "$1" "$2" | tr '[:upper:]' '[:lower:]' | tr -c '[:alnum:]\n-' '-'
}

# ------------------------------------------------- run-record (state IO) ----

# All state IO goes through these helpers (CLAUDE.md); never edit run.json
# ad hoc. rr_init sets the global RR_FILE that the other rr_* helpers use.

rr_path() { # <key> → state/<key>/run.json
  [ $# -eq 1 ] || die "usage: rr_path <key>"
  printf '%s/%s/run.json' "${STATE_ROOT:-$(fixsmith_root)/state}" "$1"
}

rr__file() {
  [ -n "${RR_FILE:-}" ] || die "run-record helpers require rr_init first"
  [ -f "$RR_FILE" ] || die "run record missing: $RR_FILE"
  printf '%s' "$RR_FILE"
}

rr__update() { # <jq args...> — atomic in-place edit via temp file + mv
  local file tmp
  file="$(rr__file)"
  tmp="$(mktemp "${file}.tmp.XXXXXX")"
  if jq "$@" "$file" >"$tmp"; then
    mv "$tmp" "$file"
  else
    rm -f "$tmp"
    die "run-record update failed: jq $*"
  fi
}

# rr_init <key> [incident.json] — create state/<key>/run.json (§6.3 skeleton)
# unless it already exists (idempotent: never clobbers). With an incident.json
# argument, the §6.0 identity fields are copied into .incident.
rr_init() {
  if [ $# -lt 1 ] || [ $# -gt 2 ]; then
    die "usage: rr_init <key> [incident-json-path]"
  fi
  local key="$1" incident_file="${2:-}" incident
  RR_FILE="$(rr_path "$key")"
  mkdir -p "$(dirname "$RR_FILE")"
  if [ -e "$RR_FILE" ]; then
    jq -e . "$RR_FILE" >/dev/null || die "rr_init: $RR_FILE exists but is not valid JSON"
    return 0
  fi
  if [ -n "$incident_file" ]; then
    incident="$(jq -e '{source, external_id, key, url}' "$incident_file")" ||
      die "rr_init: cannot read incident fields from $incident_file"
  else
    incident="$(jq -n --arg key "$key" '{source: "", external_id: "", key: $key, url: ""}')"
  fi
  jq -n --argjson incident "$incident" '{
    incident: $incident,
    status: "phase_a",
    verdict: {},
    ticket: {id: "", url: "", title: ""},
    pr: {number: 0, url: ""},
    rounds: [],
    escalation: null,
    gate: null,
    duplicate_of: null,
    report: {path: "", delivered: false},
    budget: {usd_spent: 0, calls: 0}
  }' >"$RR_FILE"
}

rr_get() { # <jq-path> → raw value on stdout
  [ $# -eq 1 ] || die "usage: rr_get <jq-path>"
  jq -r "$1" "$(rr__file)"
}

# rr_set <jq-path> <value> — value is used as JSON when it parses as JSON
# (numbers, objects, null, quoted strings), otherwise as a plain string.
rr_set() {
  [ $# -eq 2 ] || die "usage: rr_set <jq-path> <value>"
  if printf '%s' "$2" | jq -e 'true' >/dev/null 2>&1; then
    rr__update --argjson v "$2" "$1 = \$v"
  else
    rr__update --arg v "$2" "$1 = \$v"
  fi
}

rr_append_round() { # <round-json> — append one §6.3 round record
  [ $# -eq 1 ] || die "usage: rr_append_round <round-json>"
  printf '%s' "$1" | jq -e 'type == "object"' >/dev/null 2>&1 ||
    die "rr_append_round: not a JSON object: $1"
  rr__update --argjson round "$1" ".rounds += [\$round]"
}

rr_add_cost() { # <usd> — accumulate one judgment call's cost (SPEC §7)
  [ $# -eq 1 ] || die "usage: rr_add_cost <usd>"
  rr__update --argjson c "$1" ".budget.usd_spent += \$c | .budget.calls += 1"
}

# rr_open_pr_runs <exclude-key> <open-prs-json> → JSON array of the other runs
# whose fixsmith PR is still open: [{key, status, pr_title, root_cause, files,
# pr}]. Investigate gets this list so it can recognise an incident whose root
# cause an open PR already fixes (§5 step 4a) — separate Sentry issues often
# share one bug. <open-prs-json> is gh_open_prs' output, fetched once by the
# caller: a run counts only while its PR number is on that list, so a PR a
# human closed drops out, and no lookup happens here (one per past run grew
# without bound, and a failed one silently read as "not open" — SPEC §12).
# Escalated runs count too: a review-loop escalation leaves its PR open.
rr_open_pr_runs() {
  [ $# -eq 2 ] || die "usage: rr_open_pr_runs <exclude-key> <open-prs-json>"
  local state_root f out="[]" entry
  state_root="${STATE_ROOT:-$(fixsmith_root)/state}"
  for f in "$state_root"/*/run.json; do
    [ -f "$f" ] || continue
    entry="$(jq -c --arg ex "$1" --argjson open "$2" '
      select(.incident.key != $ex)
      | select(.status | IN("awaiting_review", "resolving", "reporting", "done", "suggested", "escalated"))
      | select((.pr.number // 0) != 0)
      | select(.pr.number as $n | any($open[]; .number == $n))
      | {key: .incident.key, status, pr_title: (.verdict.pr_title // ""),
         root_cause: (.verdict.root_cause // ""), files: (.verdict.files // []), pr: .pr}' "$f")" ||
      continue
    [ -n "$entry" ] || continue
    out="$(jq -cn --argjson a "$out" --argjson e "$entry" '$a + [$e]')"
  done
  printf '%s' "$out"
}

rr_budget_exceeded() { # exit 0 iff budget.usd_spent > BUDGET_USD_PER_RUN
  # A cap of 0 disables the rail (SPEC §7): on subscription auth .total_cost_usd
  # is notional API-equivalent cost, not money spent, so capping on it is wrong.
  local cap="${BUDGET_USD_PER_RUN:?BUDGET_USD_PER_RUN must be set}"
  budget_cap_enabled "$cap" || return 1
  jq -e --argjson cap "$cap" \
    '.budget.usd_spent > $cap' "$(rr__file)" >/dev/null
}

# exit 0 iff <cap> is a budget rail that should be enforced (i.e. not 0/empty).
budget_cap_enabled() {
  [ $# -eq 1 ] || die "usage: budget_cap_enabled <cap>"
  case "$1" in
    "" | 0 | 0.0 | 0.00) return 1 ;;
    *) return 0 ;;
  esac
}

# ---------------------------------------------------------------- worktree --

# Worktrees of the target repo live at state/<KEY>/wt (SPEC §5 step 3).

wt_path() { # <key> → absolute worktree path
  [ $# -eq 1 ] || die "usage: wt_path <key>"
  printf '%s/wt\n' "$(_abspath "$(dirname "$(rr_path "$1")")")"
}

wt_create() { # <key> <branch> — worktree add -b from origin/$BASE_BRANCH; echoes path
  [ $# -eq 2 ] || die "usage: wt_create <key> <branch>"
  : "${PROJECT_PATH:?wt_create: PROJECT_PATH must be set}"
  : "${BASE_BRANCH:?wt_create: BASE_BRANCH must be set}"
  local wt
  wt="$(wt_path "$1")"
  [ -e "$wt" ] && die "wt_create: worktree path already exists: $wt"
  git -C "$PROJECT_PATH" worktree add -b "$2" "$wt" "origin/$BASE_BRANCH" >/dev/null ||
    die "wt_create: git worktree add failed for branch $2"
  printf '%s\n' "$wt"
}

# wt_ensure <key> <branch> — reuse the existing worktree or re-attach one to
# the (already existing) branch; echoes the path. Used by resumable phase-b.
wt_ensure() {
  [ $# -eq 2 ] || die "usage: wt_ensure <key> <branch>"
  : "${PROJECT_PATH:?wt_ensure: PROJECT_PATH must be set}"
  local wt
  wt="$(wt_path "$1")"
  if [ -d "$wt" ]; then
    printf '%s\n' "$wt"
    return 0
  fi
  git -C "$PROJECT_PATH" worktree add "$wt" "$2" >/dev/null ||
    die "wt_ensure: cannot attach a worktree to branch $2"
  printf '%s\n' "$wt"
}

# wt_cleanup <key> <branch> — remove the worktree; also delete the run's own
# branch, but ONLY while it has no commits beyond origin/$BASE_BRANCH (the
# gate-fail path, before anything was committed) — see SPEC §12. A branch
# with unique commits is never deleted.
wt_cleanup() {
  [ $# -eq 2 ] || die "usage: wt_cleanup <key> <branch>"
  local wt
  wt="$(wt_path "$1")"
  if [ -d "$wt" ]; then
    git -C "$PROJECT_PATH" worktree remove --force "$wt" >/dev/null 2>&1 ||
      log "WARN: could not remove worktree $wt"
  fi
  if git -C "$PROJECT_PATH" show-ref --verify --quiet "refs/heads/$2"; then
    # No commits beyond the base — which may have advanced since the branch was cut.
    if git -C "$PROJECT_PATH" merge-base --is-ancestor "refs/heads/$2" "origin/$BASE_BRANCH"; then
      git -C "$PROJECT_PATH" branch -D "$2" >/dev/null 2>&1 ||
        log "WARN: could not delete branch $2"
    else
      log "wt_cleanup: keeping branch $2 (it has unique commits)"
    fi
  fi
}

# --------------------------------------------------------------- gh / esc ---

gh_repo() { # → org/repo for -R; validated up front by require_env in phase-a
  printf '%s/%s' "${GITHUB_ORG:-}" "${GITHUB_REPO:-}"
}

gh_pr_list_open() { # <head-branch> → count of open PRs (read-only, DRY_RUN-safe)
  [ $# -eq 1 ] || die "usage: gh_pr_list_open <head-branch>"
  gh pr list -R "$(gh_repo)" --head "$1" --state open --json number --jq 'length'
}

# gh_open_prs → JSON array [{number, headRefName}] of the repo's open PRs
# (read-only, DRY_RUN-safe). Exits non-zero when the lookup fails or returns
# anything but a list, so a caller never mistakes "GitHub did not answer" for
# an answer. Capped at gh_open_prs_limit (1000) open PRs; a caller that gets a
# full list must not read absence from it as "no PR" (phase A step 1 falls back
# to a per-branch lookup).
gh_open_prs_limit() { printf '%s' "${GH_OPEN_PRS_LIMIT:-1000}"; }

gh_open_prs() {
  local out
  out="$(gh pr list -R "$(gh_repo)" --state open --json number,headRefName --limit "$(gh_open_prs_limit)")" || return 1
  printf '%s' "$out" | jq -ce 'if type == "array" then . else error("not a list") end' 2>/dev/null
}

# gh_pr_state <pr-number> → OPEN | CLOSED | MERGED, or an empty line when the
# lookup fails (read-only). Callers treat empty as "unknown", never as closed.
gh_pr_state() {
  [ $# -eq 1 ] || die "usage: gh_pr_state <pr-number>"
  gh pr view --json state "$1" -R "$(gh_repo)" 2>/dev/null | jq -r '.state // ""' 2>/dev/null || true
}

gh_pr_create() { # <base> <head> <title> <body> → PR URL on stdout ("" in DRY_RUN)
  [ $# -eq 4 ] || die "usage: gh_pr_create <base> <head> <title> <body>"
  side_effect gh pr create --draft --base "$1" --head "$2" \
    --title "$3" --body "$4" -R "$(gh_repo)"
}

# gh_pr_add_label <pr-number-or-url> <label> — best-effort: creates the label
# when the repo lacks it (--force makes that idempotent), then applies it. A
# failure only warns: a missing label must never fail an otherwise good run.
gh_pr_add_label() {
  [ $# -eq 2 ] || die "usage: gh_pr_add_label <pr-number-or-url> <label>"
  side_effect gh label create "$2" --force --color FBCA04 -R "$(gh_repo)" >/dev/null ||
    log "WARN: could not create label '$2'"
  side_effect gh pr edit "$1" --add-label "$2" -R "$(gh_repo)" >/dev/null ||
    log "WARN: could not add label '$2' to PR $1"
}

# gh_pr_request_reviewers <pr-number> <list> — best-effort review requests
# (SPEC §5 step 10). <list> holds GitHub logins and/or `org/team` slugs,
# separated by commas or whitespace; a leading `@` is ignored. Each reviewer is
# requested on its own (REST requested_reviewers), because GitHub rejects the
# whole request when any one name fails — e.g. the PR author, who cannot review
# their own PR, or a user without access to the repo. A failure only warns.
gh_pr_request_reviewers() {
  [ $# -eq 2 ] || die "usage: gh_pr_request_reviewers <pr-number> <list>"
  local pr="$1" r org slug field value
  local -a names
  if ! [[ "$pr" =~ ^[0-9]+$ ]] || { [ "$pr" = "0" ] && [ "${DRY_RUN:-0}" != "1" ]; }; then
    log "WARN: no PR number, skipping reviewer requests"
    return 0
  fi
  local list="${2//[,$'\n'$'\r'$'\t']/ }" # commas and line breaks → spaces
  read -r -a names <<<"$list"
  for r in ${names[@]+"${names[@]}"}; do
    r="${r#@}"
    [ -n "$r" ] || continue
    if [[ "$r" =~ ^([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)$ ]]; then
      org="${BASH_REMATCH[1]}" slug="${BASH_REMATCH[2]}"
      # Teams belong to the repo's org; the API takes the bare slug.
      if [ "$(printf '%s' "$org" | tr '[:upper:]' '[:lower:]')" != \
        "$(printf '%s' "${GITHUB_ORG:-}" | tr '[:upper:]' '[:lower:]')" ]; then
        log "WARN: skipping reviewer team '$r': not in $GITHUB_ORG"
        continue
      fi
      field='team_reviewers[]' value="$slug"
    elif [[ "$r" =~ ^[A-Za-z0-9-]+$ ]]; then
      field='reviewers[]' value="$r"
    else
      log "WARN: skipping malformed reviewer '$r' (want a login or org/team)"
      continue
    fi
    if side_effect gh api -X POST "repos/$(gh_repo)/pulls/$pr/requested_reviewers" \
      -f "$field=$value" >/dev/null; then
      [ "${DRY_RUN:-0}" = "1" ] || log "requested review from $r on PR #$pr"
    else
      log "WARN: could not request review from '$r' on PR #$pr (the PR author, or no repo access?)"
    fi
  done
}

gh_pr_comment() { # <pr-number-or-url> <body>
  [ $# -eq 2 ] || die "usage: gh_pr_comment <pr-number-or-url> <body>"
  side_effect gh pr comment "$1" --body "$2" -R "$(gh_repo)"
}

# escalate <reason> — terminal, loud (SPEC §5): record reason in run.json,
# set status=escalated, note the ticket (when a tracker adapter is loaded and
# a ticket is bound), comment on the PR (when one exists). Exits 2 — a
# controlled-escalation code, distinct from die's 1 (SPEC §12).
escalate() {
  [ $# -eq 1 ] || die "usage: escalate <reason>"
  escalate__record "$1"
  exit 2
}

# escalate__record <reason> — everything escalate does except exiting. Split out
# for the phase-A crash trap (SPEC §12), which must record an escalation while
# preserving the original exit code: a crash stays a crash to the caller, but the
# run record must not be left mid-flight.
escalate__record() {
  [ $# -eq 1 ] || die "usage: escalate__record <reason>"
  local reason="$1" file ticket_id pr_number
  file="$(rr__file)"
  log "ESCALATE: $reason"
  rr_set '.escalation' "$(jq -n --arg reason "$reason" \
    --arg at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '{reason: $reason, at: $at}')"
  rr_set '.status' 'escalated'
  ticket_id="$(rr_get '.ticket.id')"
  if declare -F 'tracker::comment' >/dev/null && [ -n "$ticket_id" ]; then
    tracker::comment "$ticket_id" "⚠ autopilot escalated: $reason (run record: $file)" ||
      log "WARN: ticket note failed during escalation"
  else
    log "escalate: no tracker ticket bound; skipped ticket note"
  fi
  pr_number="$(rr_get '.pr.number')"
  if [ -n "$pr_number" ] && [ "$pr_number" != "0" ] && [ "$pr_number" != "null" ]; then
    gh_pr_comment "$pr_number" "⚠ autopilot escalated: $reason" ||
      log "WARN: PR comment failed during escalation"
  else
    log "escalate: no PR yet; skipped PR comment"
  fi
}

# phase_a_crash_trap <key> <branch> — EXIT handler, armed by cmd_phase_a only
# once .status is 'phase_a' (i.e. this process owns an in-flight run).
#
# Phase A's window spans a ~$1 model call, a worktree, a commit and a PR. Before
# this trap, any abnormal exit inside it (die, SIGINT, an OOM/timeout kill) left
# .status at 'phase_a' — which step 1 reads as "a run is already in progress" and
# skips forever, with no subcommand able to re-enter it. Ordinary guard failures
# were always fine (they route through escalate); only crashes stranded a key.
#
# Converge a crash on 'escalated': the one status step 1 already re-enters. The
# original exit code is preserved deliberately — the run becomes retryable, but a
# crash still reports as a crash to `scan`, rather than being laundered into a
# tidy escalation the operator never hears about.
# Reads PHASE_A_KEY/PHASE_A_BRANCH as globals rather than taking arguments: an
# EXIT trap body is evaluated when the shell exits, by which point cmd_phase_a's
# locals are out of scope (and `set -u` turns that into a second, confusing
# failure on top of the real one).
phase_a_crash_trap() {
  local rc=$?
  trap - EXIT INT TERM                # never re-enter, whatever happens below
  phase_a_crash_recover "$rc" || true # its non-zero return must not skip the release under set -e
  run_lock_release
  return "$rc"
}

phase_a_crash_recover() { # <rc> — the conversion itself; see phase_a_crash_trap
  local rc="$1"
  [ "$rc" -eq 0 ] && return 0
  [ -n "${PHASE_A_KEY:-}" ] && [ -n "${PHASE_A_BRANCH:-}" ] || return "$rc"
  # Only a still-in-flight record is ours to convert; escalate/success already
  # moved the status on, and rr_init may never have run.
  [ -n "${RR_FILE:-}" ] && [ -f "${RR_FILE:-}" ] || return "$rc"
  [ "$(rr_get '.status' 2>/dev/null || printf '')" = "phase_a" ] || return "$rc"
  log "WARN: phase-a crashed (exit $rc) with the run still in flight — recording an escalation so $PHASE_A_KEY stays retryable"
  wt_cleanup "$PHASE_A_KEY" "$PHASE_A_BRANCH" ||
    log "WARN: worktree cleanup failed during crash recovery"
  escalate__record "phase A crashed (exit $rc) — see the log above for the cause" ||
    log "WARN: could not record the crash escalation"
  return "$rc"
}

# ------------------------------------------------------------- run lock ----

# One process per incident key. A scheduled sweep can fire while the previous
# one is still in a model call, and two processes on one key would race on the
# worktree, the branch and run.json. mkdir is the lock primitive because it is
# atomic everywhere we run (flock(1) is absent on macOS). The holder's PID is
# recorded so a lock left by a killed process is taken over, not obeyed forever.

run_lock_acquire() { # <key> — exit 0 when acquired; 1 when a live process holds it
  [ $# -eq 1 ] || die "usage: run_lock_acquire <key>"
  local dir holder
  dir="$(dirname "$(rr_path "$1")")/.lock"
  mkdir -p "$(dirname "$dir")"
  if ! mkdir "$dir" 2>/dev/null; then
    holder="$(cat "$dir/pid" 2>/dev/null || printf '')"
    if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
      # shellcheck disable=SC2034 # read by pipeline.sh for its skip message
      RUN_LOCK_HOLDER="$holder"
      return 1
    fi
    # No PID yet may just mean the holder is between its mkdir and writing the
    # PID. Only a PID-less lock older than a minute is abandoned.
    if [ -z "$holder" ] && [ -z "$(find "$dir" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
      # shellcheck disable=SC2034 # read by pipeline.sh for its skip message
      RUN_LOCK_HOLDER="starting"
      return 1
    fi
    log "WARN: taking over a stale lock on $1 (holder ${holder:-unknown} is gone)"
    rm -rf "$dir"
    mkdir "$dir" 2>/dev/null || return 1
  fi
  printf '%s\n' "$$" >"$dir/pid"
  RUN_LOCK_DIR="$dir"
}

run_lock_release() { # release the lock this process holds, if any
  [ -n "${RUN_LOCK_DIR:-}" ] || return 0
  if [ "$(cat "$RUN_LOCK_DIR/pid" 2>/dev/null || printf '')" = "$$" ]; then
    rm -rf "$RUN_LOCK_DIR"
  fi
  RUN_LOCK_DIR=""
}

# -------------------------------------------------- contract checks (§6) ----

# jq expressions used as CC_CONTRACT_JQ when calling cc(); contracts are law —
# these change together with SPEC §6 and the prompt files.

contract_jq_verdict() { # §6.1
  # pr_title is bounded by the schema (maxLength) rather than asserted here: a
  # 73-char title is not worth dying over, and pr_title_sanitize is the backstop.
  printf '%s' '(.incident_key | type == "string")
    and (.pr_title | type == "string") and (.pr_title | length > 0)
    and (.root_cause | type == "string")
    and (.confidence | type == "number") and .confidence >= 0 and .confidence <= 1
    and (.auto_fixable | type == "boolean")
    and (.files | type == "array")
    and (.risk_flags | type == "array")
    and (.fix_plan | type == "string")
    and (.duplicate_of | type == "string")'
}

contract_jq_resolve() { # resolve_finding output (SPEC §4)
  printf '%s' '(.changed | type == "boolean") and (.notes | type == "string")'
}

contract_jq_report() { # §6.4
  printf '%s' '(.problem | type == "string")
    and (.fix_summary | type == "string")
    and (.review_summary | type == "string")'
}

contract_jq_lanes() { # §6.2
  printf '%s' '(.fix_now | type == "array") and (.ack | type == "array")
    and (.escalate | type == "array")
    and all(.fix_now[]; (.fingerprint | type == "string")
      and (.path | type == "string") and (.line | type == "number")
      and (.severity | IN("critical", "major", "minor"))
      and (.fix_prompt | type == "string"))
    and all(.ack[]; (.fingerprint | type == "string")
      and (.comment_id | type == "number") and (.reply | type == "string"))
    and all(.escalate[]; (.fingerprint | type == "string")
      and (.reason | type == "string"))'
}

# pr_title_sanitize <verdict-json> <fallback> → a one-line subject, ≤72 chars.
#
# The §6.1 schema bounds pr_title, but a title reaches git and GitHub, so bash
# does not take the model's word for it: newlines would corrupt a commit subject,
# and an over-long title is GitHub's problem to truncate, not ours. Truncation
# here breaks on a word boundary and marks itself with an ellipsis, so a clipped
# title is legible as clipped rather than silently ending mid-word.
pr_title_sanitize() {
  [ $# -eq 2 ] || die "usage: pr_title_sanitize <verdict-json> <fallback>"
  local title
  title="$(printf '%s' "$1" | jq -r '.pr_title // ""' | head -n 1 |
    tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [ -n "$title" ] || title="$2"
  if [ "${#title}" -gt 72 ]; then
    title="$(printf '%s' "${title:0:71}" | sed -e 's/[[:space:]][^[:space:]]*$//' -e 's/[[:space:]]*$//')…"
  fi
  printf '%s' "$title"
}

# JSON Schemas for `claude --json-schema` (structured output). These constrain
# the *shape* of .result at the source; the contract_jq_* gates above remain the
# authority on our semantic rules (confidence bounds, risk-flag vocabulary) and
# still run on every result. Keep both in sync with SPEC §6.

contract_schema_verdict() { # §6.1
  printf '%s' '{"type":"object","additionalProperties":false,
    "required":["incident_key","pr_title","root_cause","confidence","auto_fixable","files","risk_flags","fix_plan","duplicate_of"],
    "properties":{
      "incident_key":{"type":"string"},
      "pr_title":{"type":"string","minLength":1,"maxLength":72},
      "root_cause":{"type":"string"},
      "confidence":{"type":"number","minimum":0,"maximum":1},
      "auto_fixable":{"type":"boolean"},
      "files":{"type":"array","items":{"type":"string"}},
      "risk_flags":{"type":"array","items":{"type":"string",
        "enum":["auth","payments","migration","secrets","external_api"]}},
      "fix_plan":{"type":"string"},
      "duplicate_of":{"type":"string"}}}'
}

contract_schema_resolve() { # resolve_finding output (SPEC §4)
  printf '%s' '{"type":"object","additionalProperties":false,
    "required":["changed","notes"],
    "properties":{"changed":{"type":"boolean"},"notes":{"type":"string"}}}'
}

contract_schema_report() { # §6.4
  printf '%s' '{"type":"object","additionalProperties":false,
    "required":["problem","fix_summary","review_summary"],
    "properties":{"problem":{"type":"string"},"fix_summary":{"type":"string"},
      "review_summary":{"type":"string"}}}'
}

contract_schema_lanes() { # §6.2
  printf '%s' '{"type":"object","additionalProperties":false,
    "required":["fix_now","ack","escalate"],
    "properties":{
      "fix_now":{"type":"array","items":{"type":"object","additionalProperties":false,
        "required":["fingerprint","path","line","severity","fix_prompt"],
        "properties":{"fingerprint":{"type":"string"},"path":{"type":"string"},
          "line":{"type":"number"},
          "severity":{"type":"string","enum":["critical","major","minor"]},
          "fix_prompt":{"type":"string"}}}},
      "ack":{"type":"array","items":{"type":"object","additionalProperties":false,
        "required":["fingerprint","comment_id","reply"],
        "properties":{"fingerprint":{"type":"string"},"comment_id":{"type":"number"},
          "reply":{"type":"string"}}}},
      "escalate":{"type":"array","items":{"type":"object","additionalProperties":false,
        "required":["fingerprint","reason"],
        "properties":{"fingerprint":{"type":"string"},"reason":{"type":"string"}}}}}}'
}

# ------------------------------------------------------- gate (§5 step 5) ---

# risk_flags_all → the §6.1 risk-flag vocabulary, space-separated.
# HARD_BLOCK_FLAGS must be a subset of it.
risk_flags_all() { printf '%s' "auth payments migration secrets external_api"; }

# gate_hard_block_flags → the configured hard-block flags as a JSON array.
# HARD_BLOCK_FLAGS unset → the conservative default (payments migration
# secrets); set but empty → nothing is hard-blocked. Space- or comma-separated.
# An unknown flag dies: a typo must not silently un-block an area.
gate_hard_block_flags() {
  local raw="${HARD_BLOCK_FLAGS-payments migration secrets}" flag out="[]" all
  all="$(risk_flags_all)"
  for flag in ${raw//,/ }; do
    case " $all " in
      *" $flag "*) out="$(jq -cn --argjson a "$out" --arg f "$flag" '$a + [$f] | unique')" ;;
      *) die "HARD_BLOCK_FLAGS: unknown risk flag '$flag' (allowed: $all)" ;;
    esac
  done
  printf '%s' "$out"
}

# gate_suggest_enabled — exit 0 iff the suggestion tier is on (SUGGEST_MODE).
gate_suggest_enabled() {
  case "${SUGGEST_MODE:-pr}" in
    pr) return 0 ;;
    off) return 1 ;;
    *) die "SUGGEST_MODE must be 'pr' or 'off' (got '${SUGGEST_MODE}')" ;;
  esac
}

# gate_decide <verdict-json> → {"tier","reason","blocked_flags","advisory_flags"}
#
# The deterministic phase-A gate (SPEC §5 step 5). Tiers, first match wins:
#   escalate — a risk flag on the HARD_BLOCK_FLAGS list is present;
#   fix      — auto_fixable and confidence >= CONF_THRESHOLD;
#   suggest  — SUGGEST_MODE=pr, the code was located (files non-empty) and
#              confidence >= SUGGEST_THRESHOLD: a draft PR carrying a suggested
#              patch for a human, outside the review loop;
#   escalate — everything else.
# Risk flags that are not hard-blocked are advisory: they never change the
# tier, they label the PR for careful review.
gate_decide() {
  [ $# -eq 1 ] || die "usage: gate_decide <verdict-json>"
  local hard suggest=false
  hard="$(gate_hard_block_flags)" || return 1
  gate_suggest_enabled && suggest=true
  printf '%s' "$1" | jq -c \
    --argjson thr "${CONF_THRESHOLD:?CONF_THRESHOLD must be set}" \
    --argjson sthr "${SUGGEST_THRESHOLD:-0.4}" \
    --argjson hard "$hard" --argjson suggest "$suggest" '
    ([.risk_flags[] | select(IN($hard[]))] | unique) as $blocked
    | ([.risk_flags[] | select(IN($hard[]) | not)] | unique) as $advisory
    | (if ($advisory | length) == 0 then [] else ["risk flags (advisory): \($advisory | join(", "))"] end) as $note
    | if ($blocked | length) > 0 then
        {tier: "escalate", reason: (["hard-blocked risk flags: \($blocked | join(", "))"] + $note | join("; "))}
      elif .auto_fixable and .confidence >= $thr then
        {tier: "fix", reason: ""}
      elif $suggest and (.files | length) > 0 and .confidence >= $sthr then
        {tier: "suggest", reason: ([
          (if .auto_fixable then empty else "not auto-fixable" end),
          (if .confidence >= $thr then empty else "confidence \(.confidence) < threshold \($thr)" end)
        ] + $note | join("; "))}
      else
        {tier: "escalate", reason: ([
          (if .auto_fixable then empty else "not auto-fixable" end),
          (if .confidence >= $thr then empty else "confidence \(.confidence) < threshold \($thr)" end),
          (if $suggest and .confidence < $sthr then "below suggestion floor \($sthr)" else empty end),
          (if $suggest and (.files | length) == 0 then "code not located" else empty end)
        ] + $note | join("; "))}
      end
    | . + {blocked_flags: $blocked, advisory_flags: $advisory}'
}

# risk_policy_text → the system-prompt addendum for every judgment call:
# config/risk-flags.md (flag definitions) plus this run's hard-block/advisory
# split, so prompts and the bash gate always agree on which areas are off-limits.
risk_policy_text() {
  local file hard
  file="$(fixsmith_root)/config/risk-flags.md"
  [ -f "$file" ] || die "missing risk-flag definitions: $file"
  hard="$(gate_hard_block_flags)" || return 1
  cat "$file"
  jq -rn --argjson hard "$hard" --arg all "$(risk_flags_all)" '
    ($all | split(" ")) as $all
    | ([$all[] | select(IN($hard[]) | not)]) as $adv
    | "\n## Policy for this run\n\n"
      + "Hard-blocked flags: \(if ($hard | length) == 0 then "none" else $hard | join(", ") end). "
      + "Never modify code in these areas; if a task requires it, make no change and say so in your notes.\n\n"
      + "Advisory flags: \(if ($adv | length) == 0 then "none" else $adv | join(", ") end). "
      + "You may change code in these areas when the task requires it. Keep such changes minimal; "
      + "the pull request is labelled for careful human review."'
}

# ---------------------------------------------------------------- tracker ---

# ticket_find_by_tag <tag> — exit 0 with the id in TICKET_FOUND_ID, exit 1 when
# the tracker has none. Dies when the lookup itself failed: "could not look"
# must never be read as "no ticket", or the incident gets a second ticket.
# Call it directly, not in $(...), where a die would only end the substitution.
ticket_find_by_tag() {
  local rc=0
  # shellcheck disable=SC2034 # the result: read by callers in bin/pipeline.sh
  TICKET_FOUND_ID="$(tracker::find_by_tag "$1")" || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) die "tracker lookup for a ticket tagged '$1' failed — not assuming there is none" ;;
  esac
}

# tracker_load — source adapters/tracker/${TRACKER:-none}.sh and verify it
# defines the full tracker::* interface:
#   tracker::create_ticket <title> <body> <tag>  → {"id","url"} on stdout
#   tracker::update_ticket <id> <status>
#   tracker::comment <id> <body>
#   tracker::attach_file <id> <file-path>
#   tracker::find_by_tag <tag>                   → ticket id | exit 1 if none
#                                                | exit 2+ if it could not look
#   tracker::link_pr <id> <pr-url>               PR link into the description
#   tracker::notify <id> <text>                  comment that mentions the
#                                                adapter's configured group
# link_pr and notify are best-effort: they return non-zero instead of dying.
tracker_load() {
  local name="${TRACKER:-none}" file fn
  [ "$name" = "github" ] && name="github_issues" # §9 enum → §4 file name
  file="$(fixsmith_root)/adapters/tracker/${name}.sh"
  [ -f "$file" ] || die "tracker_load: unknown tracker '$name' ($file not found)"
  # shellcheck source=/dev/null
  source "$file"
  for fn in create_ticket update_ticket comment attach_file find_by_tag link_pr notify; do
    declare -F "tracker::$fn" >/dev/null ||
      die "tracker_load: adapter '$name' is missing tracker::$fn"
  done
}

# ------------------------------------------------------------ cc() (SPEC §7)

# cc_log_context_estimate <prompt_file> <prompt> <risk_policy_text> <tools>
#
# Pre-flight, best-effort sizing of what we are about to send. This is only the
# portion cc controls: `claude -p` has no way to report assembled context before
# a call, and the harness baseline (system prompt, tool schemas, and any CLAUDE.md
# picked up from $WT) is typically far larger than the prompt itself — a bare
# no-op call measures ~45k tokens. Treat the estimate as a floor, not a total;
# cc_log_usage reports the real numbers afterwards. ~4 chars/token is a rough
# English heuristic, not a tokenizer.
cc_log_context_estimate() {
  [ $# -eq 4 ] || die "usage: cc_log_context_estimate <prompt_file> <prompt> <risk_policy_text> <tools>"
  local prompt_file="$1" prompt="$2" risk_policy="$3" tools="$4"
  local prompt_chars sys_chars total_chars est_tokens claude_md="none"
  prompt_chars="${#prompt}"
  sys_chars="${#risk_policy}"
  total_chars=$((prompt_chars + sys_chars))
  est_tokens=$((total_chars / 4))
  if [ -f "$WT/CLAUDE.md" ]; then
    claude_md="$(wc -c <"$WT/CLAUDE.md" | tr -d ' ')B"
  fi
  log "cc: $(basename "$prompt_file") — prompt ${prompt_chars}B + risk-flags ${sys_chars}B ≈ ${est_tokens} tok (floor; excludes harness baseline), wt CLAUDE.md: ${claude_md}, tools: ${tools}"
}

# cc_terminal_subtype <envelope> — exit 0 iff the envelope is parseable JSON
# whose subtype names a deterministic limit breach. These exit non-zero like a
# transport failure but will reproduce exactly on retry, so cc must not spend
# three more calls on them.
cc_terminal_subtype() {
  [ $# -eq 1 ] || die "usage: cc_terminal_subtype <envelope>"
  printf '%s' "$1" | jq -e '
    (.subtype // "") | IN("error_max_turns", "error_max_budget_usd")
  ' >/dev/null 2>&1
}

# cc_is_error_terminal <envelope> — exit 0 iff the envelope parses, has
# is_error=true, and its message is not a known self-clearing API condition
# (overload, rate limit, 5xx, network). Such envelopes arrive with a non-zero
# exit and subtype "success"; retrying them only repeats the same error.
cc_is_error_terminal() {
  [ $# -eq 1 ] || die "usage: cc_is_error_terminal <envelope>"
  printf '%s' "$1" | jq -e '
    .is_error == true
    and ((.result // "") | tostring
      | test("API Error: (429|5[0-9][0-9])|overloaded|rate.?limit|ECONNRESET|ECONNREFUSED|ConnectionRefused|Unable to connect to API|ETIMEDOUT|ENOTFOUND|socket hang up|network|timed out"; "i")
      | not)
  ' >/dev/null 2>&1
}

# cc_log_usage <prompt_file> <envelope> — post-flight, the real context numbers.
cc_log_usage() {
  [ $# -eq 2 ] || die "usage: cc_log_usage <prompt_file> <envelope>"
  local prompt_file="$1" envelope="$2" line
  line="$(printf '%s' "$envelope" | jq -r '
    (.usage // {}) as $u
    | "in=\($u.input_tokens // 0) out=\($u.output_tokens // 0)"
      + " cache_read=\($u.cache_read_input_tokens // 0)"
      + " cache_write=\($u.cache_creation_input_tokens // 0)"
      + " turns=\(.num_turns // 0) usd=\(.total_cost_usd // 0)"
  ' 2>/dev/null)" || return 0
  [ -n "$line" ] && log "cc: $(basename "$prompt_file") context — $line"
}

# cc <allowed_tools> <max_turns> <prompt_file> [VAR=value ...]
#
# Single choke point for all judgment calls. Resolves ${UPPER_SNAKE}
# placeholders via envsubst restricted to the explicit VAR list, runs claude
# headless in the worktree, retries transport failures (non-zero exit or an
# unparseable envelope) up to 3× with 30/60/90 s backoff (CC_RETRY_DELAYS
# overrides, for tests), fails hard on .is_error without retrying, accounts
# .total_cost_usd into the run record, escalates on a per-run budget breach
# (both caps are skipped when set to 0 — see SPEC §7),
# validates that .result is JSON (plus the optional CC_CONTRACT_JQ hook),
# and echoes .result. Requires rr_init to have been called.
cc() {
  [ $# -ge 3 ] || die "usage: cc <allowed_tools> <max_turns> <prompt_file> [VAR=value ...]"
  local tools="$1" turns="$2" prompt_file="$3"
  shift 3
  [ -f "$prompt_file" ] || die "cc: prompt file not found: $prompt_file"
  : "${WT:?cc: WT (worktree path) must be set}"
  : "${CALL_TIMEOUT:?cc: CALL_TIMEOUT must be set}"
  : "${BUDGET_USD_PER_CALL:?cc: BUDGET_USD_PER_CALL must be set}"
  : "${BUDGET_USD_PER_RUN:?cc: BUDGET_USD_PER_RUN must be set}"
  : "${MODEL:?cc: MODEL must be set}"

  local kv name shellformat="" prompt
  local -a env_pairs=()
  for kv in "$@"; do
    case "$kv" in
      *=*) ;;
      *) die "cc: expected VAR=value, got: $kv" ;;
    esac
    name="${kv%%=*}"
    [[ "$name" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "cc: placeholder names must be UPPER_SNAKE: $name"
    shellformat+="\${$name} "
    env_pairs+=("$kv")
  done
  if [ ${#env_pairs[@]} -gt 0 ]; then
    prompt="$(env "${env_pairs[@]}" envsubst "$shellformat" <"$prompt_file")"
  else
    prompt="$(cat "$prompt_file")"
  fi

  local risk_policy
  risk_policy="$(risk_policy_text)" || die "cc: could not build the risk-flag policy"

  cc_log_context_estimate "$prompt_file" "$prompt" "$risk_policy" "$tools"

  # Only pass --max-budget-usd when a cap is actually configured; the flag caps
  # on notional API-equivalent cost, which is not real spend on subscription auth.
  local -a budget_flag=()
  budget_cap_enabled "$BUDGET_USD_PER_CALL" &&
    budget_flag=(--max-budget-usd "$BUDGET_USD_PER_CALL")

  # Structured output. Prompts demand JSON-only, but that is a request the model
  # can decline (observed: prose + a ```json fence, failing the jq gate after the
  # call was paid for). --json-schema constrains .result at the source; the
  # CC_CONTRACT_JQ gate still runs, since a schema checks shape, not our rules.
  local -a schema_flag=()
  if [ -n "${CC_JSON_SCHEMA:-}" ]; then
    printf '%s' "$CC_JSON_SCHEMA" | jq -e . >/dev/null 2>&1 ||
      die "cc: CC_JSON_SCHEMA is not valid JSON"
    schema_flag=(--json-schema "$CC_JSON_SCHEMA")
  fi

  local -a delays
  read -r -a delays <<<"${CC_RETRY_DELAYS:-30 60 90}"
  local attempt=0 max_attempts=$((${#delays[@]} + 1)) envelope="" rc=0 delay reason
  while :; do
    attempt=$((attempt + 1))
    if envelope="$(cd "$WT" && _timeout "$CALL_TIMEOUT" claude -p "$prompt" \
      --output-format json \
      --allowedTools "$tools" \
      --max-turns "$turns" \
      ${budget_flag[@]+"${budget_flag[@]}"} \
      ${schema_flag[@]+"${schema_flag[@]}"} \
      --model "$MODEL" \
      --append-system-prompt "$risk_policy")"; then
      rc=0
    else
      rc=$?
    fi
    if [ "$rc" -eq 0 ] && printf '%s' "$envelope" | jq -e . >/dev/null 2>&1; then
      break
    fi
    # The CLI also exits non-zero with a well-formed is_error envelope (bad
    # model name, expired login, exhausted credits — subtype is still
    # "success"). Those reproduce on retry, so fall through to the is_error
    # check below; only API-side errors that clear by themselves are retried.
    if cc_is_error_terminal "$envelope"; then
      break
    fi
    # A well-formed envelope carrying a terminal subtype is a deterministic
    # verdict, not a transport blip — retrying re-runs the whole call to fail
    # identically (SPEC §7). Account its cost and stop.
    if cc_terminal_subtype "$envelope"; then
      rr_add_cost "$(printf '%s' "$envelope" | jq -r '.total_cost_usd // 0')"
      cc_log_usage "$prompt_file" "$envelope"
      die "cc: $prompt_file returned terminal $(printf '%s' "$envelope" | jq -r '.subtype') — not retrying (raise the corresponding limit)"
    fi
    if [ "$attempt" -ge "$max_attempts" ]; then
      die "cc: $prompt_file failed after $attempt attempts (last exit: $rc)"
    fi
    delay="${delays[$((attempt - 1))]}"
    reason="$(printf '%s' "$envelope" | jq -r '
      if .is_error == true then (.result | tostring)
      else (.subtype // .error.type // (.result|tostring) // empty) end' 2>/dev/null | head -c 200)"
    log "cc: transient failure (exit $rc) on $prompt_file${reason:+ — $reason} — retry $attempt/${#delays[@]} in ${delay}s"
    sleep "$delay"
  done

  # Account cost before anything else — the money is spent even on is_error.
  local cost
  cost="$(printf '%s' "$envelope" | jq -r '.total_cost_usd // 0')"
  rr_add_cost "$cost"
  cc_log_usage "$prompt_file" "$envelope"
  if printf '%s' "$envelope" | jq -e '.is_error == true' >/dev/null; then
    die "cc: claude returned is_error=true for $prompt_file: $(printf '%s' "$envelope" | jq -r '.result // empty' | head -c 300)"
  fi
  if rr_budget_exceeded; then
    escalate "budget cap exceeded: usd_spent=$(rr_get '.budget.usd_spent') > BUDGET_USD_PER_RUN=$BUDGET_USD_PER_RUN"
  fi

  # With --json-schema the CLI returns the validated object in
  # .structured_output; .result is the model's final text, which happens to be
  # the same JSON today but is not what the schema constrains. Prefer the
  # structured field and fall back to .result for schema-less calls.
  local result
  result="$(printf '%s' "$envelope" | jq -r '
    if (.structured_output | type) == "object" then (.structured_output | tojson)
    else .result end')"
  printf '%s' "$result" | jq -e . >/dev/null 2>&1 ||
    die "cc: result from $prompt_file is not valid JSON: $(printf '%s' "$result" | head -c 300)"
  if [ -n "${CC_CONTRACT_JQ:-}" ]; then
    printf '%s' "$result" | jq -e "$CC_CONTRACT_JQ" >/dev/null ||
      die "cc: result violates contract check ($CC_CONTRACT_JQ) for $prompt_file"
  fi
  printf '%s\n' "$result"
}

# ------------------------------------------------ slack triage-thread replies

# slack_triage_notice <run.json> → one compact JSON object for the run's
# current outcome, or nothing when there is nothing worth telling the channel
# yet:
#   {"id": "<notice-id>", "text": "<one-line fallback>", "blocks": [5 blocks]}
# The notice id changes only when the outcome does, so a run is announced
# once per outcome however many sweeps re-read the same post.
# The blocks are one incident's card (SPEC §6.3): a header with the title, a
# divider, one labelled link per line (incident, ticket, PR; "—" when the run
# has none), a divider, then the status. The labels come from the incident's
# source and the configured TRACKER, so nothing here names a service a
# deployment does not use; the ticket line is left out when TRACKER is none.
slack_triage_notice() {
  local run_file="$1" incident_file title=""
  incident_file="$(dirname "$run_file")/incident.json"
  if [ -f "$incident_file" ]; then
    title="$(jq -r '.title // ""' "$incident_file" 2>/dev/null)" || title=""
  fi
  jq -c --arg title "$title" --arg tracker "${TRACKER:-none}" '
    def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
    def oneline: gsub("\\s+"; " ");
    # Display names for the services with an adapter; anything else is shown
    # under its adapter name ("pagerduty" → "Pagerduty").
    def svc_name:
      {"sentry": "Sentry", "clickup": "ClickUp", "github_issues": "GitHub issue"}[.]
      // ((.[0:1] | ascii_upcase) + (.[1:] | gsub("_"; " ")));
    def link($url; $text): if $url != "" then "<\($url)|\($text | esc)>" else "—" end;
    # "owner/repo#42" for a GitHub pull URL, the URL itself otherwise.
    def pr_text:
      (capture("^https?://[^/]+/(?<repo>[^/]+/[^/]+)/pull/(?<n>[0-9]+)") | "\(.repo)#\(.n)") // .;
    (.incident.external_id // .incident.key) as $id
    | (.incident.url // "") as $url
    | (.pr.url // "") as $pr
    | (.duplicate_of.pr.url // "") as $dup
    | (if .status == "escalated" then
         {id: "escalated:\(.escalation.at // "")", pr: $pr, icon: ":no_entry_sign:", head: "Skipped",
          detail: ((.escalation.reason // "no reason recorded") | oneline | .[0:200])}
       elif .status == "duplicate" and $dup != "" then
         {id: "duplicate:\($dup)", pr: $dup, icon: ":link:", head: "Duplicate",
          detail: "same root cause as \(.duplicate_of.key), already covered by the PR above"}
       elif .status == "suggested" and $pr != "" then
         {id: "suggested:\($pr)", pr: $pr, icon: ":bulb:", head: "Suggested patch",
          detail: "needs a human to finish (\((.gate.reason // "") | if . == "" then "below the auto-fix bar" else . end | oneline | .[0:160]))"}
       elif (.status | IN("awaiting_review", "resolving", "reporting")) and $pr != "" then
         {id: "pr:\($pr)", pr: $pr, icon: ":wrench:", head: "Draft PR opened",
          detail: (if ((.gate.advisory_flags // []) | length) > 0
                   then "careful review: \(.gate.advisory_flags | join(", "))" else "in review" end)}
       elif .status == "done" and $pr != "" then
         {id: "done:\($pr)", pr: $pr, icon: ":white_check_mark:", head: "Review finished",
          detail: "PR ready for a human"}
       else empty end) as $o
    | ([ "*\(.incident.source // "incident" | svc_name):* \(link($url; $id))",
         (if $tracker != "none" then
            "*\($tracker | svc_name):* \(link(.ticket.url // ""; (.ticket.title // "") | if . == "" then "ticket" else oneline | .[0:200] end))"
          else empty end),
         "*GitHub PR:* \(link($o.pr; $o.pr | pr_text))"
       ] | join("\n")) as $links
    | {id: $o.id,
       text: "\($id | esc): \($o.head) — \($o.detail | esc)",
       blocks: [
         {type: "header", text: {type: "plain_text", emoji: true,
           text: (($id + (if $title != "" then " — " + $title else "" end)) | oneline | .[0:150])}},
         {type: "divider"},
         {type: "section", text: {type: "mrkdwn", text: $links}},
         {type: "divider"},
         {type: "section", text: {type: "mrkdwn", text: "\($o.icon) *\($o.head)* — \($o.detail | esc)"}}
       ]}
  ' "$run_file"
}

# slack_triage_reply <post-ts> <ref...> — reply in the triage post's thread
# with one card per incident whose outcome changed since the last reply
# (SLACK_TRIAGE_REPLY=1). Slack accepts at most 50 blocks per message and a
# card is 5, so a reply carries at most 10 cards and more go out as further
# replies. Each run records the notice it was announced with (.notify.slack)
# once its message is posted, so re-reading the post every sweep never repeats
# a card and a failed message is retried by the next sweep.
slack_triage_reply() {
  local ts="$1" ref src key run_file notice id n=0
  shift
  local -a keys=() ids=() notices=()
  for ref in "$@"; do
    src="$(src_detect "$ref")"
    key="$(incident_key "$src" "$(src_external_id "$src" "$ref")")"
    run_file="$(rr_path "$key")"
    [ -f "$run_file" ] || continue
    notice="$(slack_triage_notice "$run_file")"
    [ -n "$notice" ] || continue
    id="$(printf '%s' "$notice" | jq -r '.id')"
    [ "$(jq -r '.notify.slack // ""' "$run_file")" != "$id" ] || continue
    keys+=("$key")
    ids+=("$id")
    notices+=("$notice")
    n=$((n + 1))
  done
  if [ "$n" -eq 0 ]; then
    log "scan: nothing new to post to the triage thread"
    return 0
  fi
  local start=0 end i text blocks per=10
  while [ "$start" -lt "$n" ]; do
    end=$((start + per))
    [ "$end" -le "$n" ] || end="$n"
    text="$(printf '%s\n' "${notices[@]:start:end-start}" | jq -rs '"fixsmith update:\n" + (map(.text) | join("\n"))')"
    blocks="$(printf '%s\n' "${notices[@]:start:end-start}" | jq -cs 'map(.blocks) | add')"
    printf '%s' "$text" |
      "$(fixsmith_root)/adapters/source/slack.sh" --reply "$ts" "$blocks" || return 1
    if [ "${DRY_RUN:-0}" != "1" ]; then
      for ((i = start; i < end; i++)); do
        rr_init "${keys[$i]}"
        rr_set '.notify.slack' "$(jq -n --arg v "${ids[$i]}" '$v')"
      done
    fi
    start="$end"
  done
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "scan: DRY_RUN — not marking $n incident(s) as announced"
    return 0
  fi
  log "scan: posted $n update(s) to the triage thread"
}
