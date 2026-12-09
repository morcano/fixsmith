#!/usr/bin/env bats
# scan subcommand (v1.1): bounded discovery sweep over Sentry issues.

load helpers

FIX="$BATS_TEST_DIRNAME/fixtures"
PIPELINE="$BATS_TEST_DIRNAME/../bin/pipeline.sh"

setup() {
  fixsmith_test_setup
  fixsmith_make_target_repo
  export GITHUB_ORG=acme GITHUB_REPO=shop
  export BRANCH_PREFIX=fix/ CONF_THRESHOLD=0.8 TRACKER=none PR_TITLE_PREFIX='[Auto] '
  export SENTRY_AUTH_TOKEN=fake-sentry-token SENTRY_ORG=acme SENTRY_PROJECT=shop
  export LINT_CMD=true TEST_CMD=true
  export FAKE_CURL_MAP="$TEST_TMP/curl.map"
  export FAKE_CLAUDE_MAP="$TEST_TMP/claude.map"
  export FAKE_GH_STDOUT="$TEST_TMP/gh.stdout"
  printf '[]' >"$FAKE_GH_STDOUT"

  # list endpoint + full fixtures for SHOP-4F2 (SHOP-9AA has none on purpose)
  cat >"$FAKE_CURL_MAP" <<EOF
/projects/acme/shop/issues/|$FIX/sentry_issue_list.json|0
/shortids/SHOP-4F2/|$FIX/sentry_shortid.json|0
/issues/1234501/events/latest/|$FIX/sentry_event_latest.json|0
/issues/1234501/|$FIX/sentry_issue.json|0
EOF
  cat >"$TEST_TMP/edit.sh" <<'EOF'
echo "null guard added" >>app.txt
EOF
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_pass.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$TEST_TMP/edit.sh
EOF
}

teardown() { fixsmith_test_teardown; }

seed_handled_9aa() { # SHOP-9AA already went through phase A earlier
  mkdir -p "$STATE_ROOT/sentry-shop-9aa"
  cat >"$STATE_ROOT/sentry-shop-9aa/incident.json" <<'EOF'
{"source":"sentry","external_id":"SHOP-9AA","key":"sentry-shop-9aa","url":"https://acme.sentry.io/issues/1234777/","title":"Second unresolved issue","description":"d","stack_traces":[],"links":{"sentry":[],"other":[]}}
EOF
  rr_init sentry-shop-9aa "$STATE_ROOT/sentry-shop-9aa/incident.json"
  rr_set '.status' 'awaiting_review'
}

@test "scan processes new issues and skips already-handled ones" {
  seed_handled_9aa
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [[ "$output" != *"processing SHOP-9AA"* ]] # no phase-a child for a handled run
  [[ "$output" == *"sweep complete — ok: 1, escalated: 0, failed: 0"*"already handled: 1"* ]]
  [[ "$output" == *"pending review → ./bin/pipeline.sh phase-b SHOP-4F2"* ]]
  [[ "$output" == *"pending review → ./bin/pipeline.sh phase-b SHOP-9AA"* ]]
}

@test "scan caps the sweep at SCAN_MAX_PER_SWEEP (request + client-side)" {
  export SCAN_MAX_PER_SWEEP=1
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  grep -Fq 'limit=100' "$TEST_TMP/curl.log" # the cap bounds work, not the list
  [ -f "$STATE_ROOT/sentry-shop-4f2/run.json" ]
  [ ! -e "$STATE_ROOT/sentry-shop-9aa" ]
  [[ "$output" == *"SCAN_MAX_PER_SWEEP=1 reached — 1 more issue(s) wait for the next sweep"* ]]
}

@test "scan cap counts only incidents it works on: handled ones never starve the queue" {
  export SCAN_MAX_PER_SWEEP=1
  # the handled incident heads the list; the new one sits behind it
  printf '[{"shortId":"SHOP-9AA"},{"shortId":"SHOP-4F2"}]' >"$TEST_TMP/list.json"
  sed -i.bak "s#^/projects/acme/shop/issues/|.*#/projects/acme/shop/issues/|$TEST_TMP/list.json|0#" "$FAKE_CURL_MAP"
  seed_handled_9aa
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [[ "$output" == *"sweep complete — ok: 1,"*"already handled: 1"* ]]
  [[ "$output" != *"wait for the next sweep"* ]]
}

@test "scan reports a truncated list when SCAN_LIST_LIMIT is reached" {
  export SCAN_MAX_PER_SWEEP=1 SCAN_LIST_LIMIT=2
  seed_handled_9aa
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  grep -Fq 'limit=2' "$TEST_TMP/curl.log"
  [[ "$output" == *"listed the first 2 issue(s)"*"SCAN_LIST_LIMIT=2 reached, more may match"* ]]
  [[ "$output" != *"2 issue(s) matched"* ]]
}

@test "scan reports a true total only when the cap is not reached" {
  export SCAN_MAX_PER_SWEEP=50 # fixture lists 2 issues → short batch
  seed_handled_9aa             # 9aa is skipped; the list still returns both refs
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 issue(s) matched"* ]]
  [[ "$output" == *"(this is the full set)"* ]]
  [[ "$output" != *"more may match"* ]]
}

@test "scan honors SCAN_QUERY (url-encoded into the list request)" {
  export SCAN_QUERY="is:unresolved is:unassigned"
  seed_handled_9aa
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  grep -Fq 'query=is%3Aunresolved%20is%3Aunassigned' "$TEST_TMP/curl.log"
}

@test "scan continues past an escalation and exits 0" {
  cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_fail.json
EOF
  seed_handled_9aa
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "escalated" ]
  [[ "$output" == *"sweep complete — ok: 0, escalated: 1, failed: 0"* ]]
}

@test "scan continues past a hard failure but exits 1" {
  # reversed order: the broken issue (no fixtures for SHOP-9AA) comes first
  printf '[{"shortId":"SHOP-9AA"},{"shortId":"SHOP-4F2"}]' | jq . >"$TEST_TMP/list.json"
  cat >"$FAKE_CURL_MAP" <<EOF
/projects/acme/shop/issues/|$TEST_TMP/list.json|0
/shortids/SHOP-4F2/|$FIX/sentry_shortid.json|0
/issues/1234501/events/latest/|$FIX/sentry_event_latest.json|0
/issues/1234501/|$FIX/sentry_issue.json|0
EOF
  run "$PIPELINE" scan
  [ "$status" -eq 1 ]
  [[ "$output" == *"scan: phase-a failed for SHOP-9AA"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ] # the sweep went on
  [[ "$output" == *"sweep complete — ok: 1, escalated: 0, failed: 1"* ]]
}

@test "scan with an empty result set is a clean no-op" {
  printf '[]' >"$TEST_TMP/empty.json"
  cat >"$FAKE_CURL_MAP" <<EOF
/projects/acme/shop/issues/|$TEST_TMP/empty.json|0
EOF
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to do"* ]]
}

@test "scan rejects a ref argument and sources it cannot list" {
  run "$PIPELINE" scan SHOP-4F2
  [ "$status" -eq 1 ]
  [[ "$output" == *"scan takes no <ref>"* ]]
  run "$PIPELINE" scan --source clickup
  [ "$status" -eq 1 ]
  [[ "$output" == *"unsupported source 'clickup'"* ]]
}

# --- slack triage-post source -----------------------------------------------

slack_setup() {
  export SLACK_BOT_TOKEN=xoxb-fake SLACK_TRIAGE_CHANNEL=C0FAKE
  cat >"$FAKE_CURL_MAP" <<EOF2
conversations.history|$FIX/slack_history.json|0
/shortids/SHOP-4F2/|$FIX/sentry_shortid.json|0
/issues/1234501/events/latest/|$FIX/sentry_event_latest.json|0
/issues/1234501/|$FIX/sentry_issue.json|0
EOF2
}

@test "slack adapter lists the newest triage post's links in order, deduped" {
  slack_setup
  out="$("$BATS_TEST_DIRNAME/../adapters/source/slack.sh" --list 10)"
  # newest post with links wins; numeric sentry ids are skipped; order kept
  printf '%s' "$out" | jq -e '. == [
    "https://acme.sentry.io/issues/SHOP-4F2",
    "https://acme.sentry.io/issues/SHOP-9AA/?referrer=slack",
    "https://app.clickup.com/t/86d3p8vyr",
    "https://acme.sentry.io/issues/SHOP-LOW",
    "https://acme.sentry.io/issues/SHOP-OLD"]'
  grep -Fq 'channel=C0FAKE' "$TEST_TMP/curl.log"
  grep -Fq 'Bearer xoxb-fake' "$TEST_TMP/curl.log"
}

@test "slack adapter honors SLACK_TRIAGE_STOP_AT and SLACK_TRIAGE_MATCH" {
  slack_setup
  export SLACK_TRIAGE_STOP_AT='Low items|Held back'
  out="$("$BATS_TEST_DIRNAME/../adapters/source/slack.sh" --list 10)"
  printf '%s' "$out" | jq -e 'length == 3 and (map(test("SHOP-LOW|SHOP-OLD")) | any | not)'
  export SLACK_TRIAGE_MATCH='no post says this'
  out="$("$BATS_TEST_DIRNAME/../adapters/source/slack.sh" --list 10)"
  [ "$out" = "[]" ]
}

@test "slack adapter surfaces a Slack API error" {
  slack_setup
  cat >"$FAKE_CURL_MAP" <<EOF2
conversations.history|$FIX/slack_error.json|0
EOF2
  run "$BATS_TEST_DIRNAME/../adapters/source/slack.sh" --list 5
  [ "$status" -ne 0 ]
  [[ "$output" == *"not_in_channel"* ]]
}

@test "scan --source slack runs phase-a on the post's links up to the cap" {
  slack_setup
  export SCAN_MAX_PER_SWEEP=1
  run "$PIPELINE" scan --source slack
  [ "$status" -eq 0 ]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ ! -e "$STATE_ROOT/sentry-shop-9aa" ]
  [[ "$output" == *"the triage post in C0FAKE"* ]]
}

@test "SCAN_SOURCE=slack makes slack the default scan source" {
  slack_setup
  export SCAN_SOURCE=slack SCAN_MAX_PER_SWEEP=1
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  [[ "$output" == *"the triage post in C0FAKE"* ]]
}

@test "scan skips runs that already escalated unless SCAN_RETRY_ESCALATED=1" {
  slack_setup
  export SCAN_MAX_PER_SWEEP=1
  mkdir -p "$STATE_ROOT/sentry-shop-4f2"
  cp "$FIX/incident_sentry.json" "$STATE_ROOT/sentry-shop-4f2/incident.json"
  rr_init sentry-shop-4f2 "$STATE_ROOT/sentry-shop-4f2/incident.json"
  rr_set '.status' 'escalated'
  rr_set '.escalation' '{"reason": "phase A gate failed: risk flags: payments", "at": "2999-01-01T00:00:00Z"}'
  SCAN_MAX_PER_SWEEP=0 run "$PIPELINE" scan --source slack
  [ "$status" -eq 0 ]
  [[ "$output" == *"already escalated (phase A gate failed"* ]]
  [[ "$output" == *"skipped (escalated earlier): 1"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.budget.calls')" = "0" ] # no model call spent on it

  SCAN_RETRY_ESCALATED=1 run "$PIPELINE" scan --source slack
  [ "$status" -eq 0 ]
  [ "$(rr_get '.status')" = "awaiting_review" ]
}

# --- replies in the triage thread (SLACK_TRIAGE_REPLY=1) ----------------------

seed_run() { # <key> <status> <jq-edit>
  mkdir -p "$STATE_ROOT/$1"
  jq --arg k "$1" '.key = $k' "$FIX/incident_sentry.json" >"$STATE_ROOT/$1/incident.json"
  rr_init "$1" "$STATE_ROOT/$1/incident.json"
  rr_set '.status' "$2"
  rr__update "$3"
}

reply_setup() {
  slack_setup
  export SLACK_TRIAGE_REPLY=1 SLACK_TRIAGE_CHANNEL=C0FAKE
  printf 'chat.postMessage|%s|0\n' "$FIX/slack_post_ok.json" >>"$FAKE_CURL_MAP"
}

@test "triage-thread reply announces a skipped incident once, in the post's thread" {
  reply_setup
  export DRY_RUN=0 SCAN_MAX_PER_SWEEP=0 # only the seeded run matters here
  seed_run sentry-shop-4f2 escalated \
    '.escalation = {reason: "phase A gate failed: risk flags: payments", at: "2999-01-01T00:00:00Z"} | .incident.external_id = "SHOP-4F2" | .incident.url = "https://acme.sentry.io/issues/SHOP-4F2"'
  run "$PIPELINE" scan --source slack
  [ "$status" -eq 0 ]
  [[ "$output" == *"posted 1 update(s) to the triage thread"* ]]
  grep -F 'chat.postMessage' "$TEST_TMP/curl.log" | grep -Fq '"thread_ts":"3000000000.000008"'
  grep -F 'chat.postMessage' "$TEST_TMP/curl.log" | grep -Fq 'Skipped* — phase A gate failed: risk flags: payments'
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.notify.slack')" = "escalated:2999-01-01T00:00:00Z" ]
  # the next sweep re-reads the same post but has nothing new to say
  : >"$TEST_TMP/curl.log"
  run "$PIPELINE" scan --source slack
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing new to post to the triage thread"* ]]
  ! grep -Fq 'chat.postMessage' "$TEST_TMP/curl.log"
}

notice() { slack_triage_notice "$STATE_ROOT/sentry-shop-4f2/run.json"; }
notice_links() { notice | jq -r '.blocks[2].text.text'; }
notice_status() { notice | jq -r '.blocks[4].text.text'; }

@test "triage-thread notice is one card: title, divider, links, divider, status" {
  seed_run sentry-shop-4f2 awaiting_review \
    '.pr = {number: 42, url: "https://github.com/acme/shop/pull/42"} | .incident.external_id = "SHOP-4F2"
     | .incident.url = "https://acme.sentry.io/issues/SHOP-4F2"
     | .ticket = {id: "86ttnew01", url: "https://app.clickup.com/t/86ttnew01", title: "[autopilot] Crash on <empty> cart"}'
  export TRACKER=clickup
  [ "$(notice | jq -r '.id')" = "pr:https://github.com/acme/shop/pull/42" ]
  [ "$(notice | jq -c '[.blocks[].type]')" = '["header","divider","section","divider","section"]' ]
  [ "$(notice | jq -r '.blocks[0].text.type')" = "plain_text" ]
  [ "$(notice | jq -r '.blocks[0].text.text')" = "SHOP-4F2 — TypeError: Cannot read properties of undefined (reading 'total')" ]
  expected="*Sentry:* <https://acme.sentry.io/issues/SHOP-4F2|SHOP-4F2>
*ClickUp:* <https://app.clickup.com/t/86ttnew01|[autopilot] Crash on &lt;empty&gt; cart>
*GitHub PR:* <https://github.com/acme/shop/pull/42|acme/shop#42>"
  [ "$(notice_links)" = "$expected" ]
  [ "$(notice_status)" = ":wrench: *Draft PR opened* — in review" ]
  [ "$(notice | jq -r '.text')" = "SHOP-4F2: Draft PR opened — in review" ]
}

@test "triage-thread notice covers a finished review and says nothing mid-investigation" {
  seed_run sentry-shop-4f2 done \
    '.pr = {number: 42, url: "https://github.com/acme/shop/pull/42"} | .incident.external_id = "SHOP-4F2"'
  [ "$(notice | jq -r '.id')" = "done:https://github.com/acme/shop/pull/42" ]
  [ "$(notice_status)" = ":white_check_mark: *Review finished* — PR ready for a human" ]
  rr_set '.status' 'phase_a'
  [ -z "$(notice)" ]
}

@test "triage-thread notice shows a dash for a missing link and omits the ticket line without a tracker" {
  seed_run sentry-shop-4f2 escalated \
    '.escalation = {reason: "phase A gate failed: confidence 0.2 < threshold 0.6", at: "2999-01-01T00:00:00Z"}
     | .incident.external_id = "SHOP-4F2" | .incident.url = "https://acme.sentry.io/issues/SHOP-4F2"'
  export TRACKER=clickup
  expected="*Sentry:* <https://acme.sentry.io/issues/SHOP-4F2|SHOP-4F2>
*ClickUp:* —
*GitHub PR:* —"
  [ "$(notice_links)" = "$expected" ]
  [ "$(notice_status)" = ":no_entry_sign: *Skipped* — phase A gate failed: confidence 0.2 &lt; threshold 0.6" ]
  export TRACKER=none
  [ "$(notice_links | wc -l | tr -d ' ')" = "2" ]
  [[ "$(notice_links)" != *"None"* ]]
  # a ticket without a link (TRACKER=none writes a local id) is a dash too
  export TRACKER=github_issues
  rr__update '.ticket = {id: "none-sentry-shop-4f2", url: ""}'
  [[ "$(notice_links)" == *"*GitHub issue:* —"* ]]
}

@test "triage-thread notice labels the incident line by its source" {
  seed_run sentry-shop-4f2 escalated \
    '.escalation = {reason: "gate failed", at: "2999-01-01T00:00:00Z"} | .incident.source = "clickup"
     | .incident.external_id = "86abc" | .incident.url = "https://app.clickup.com/t/86abc"'
  [[ "$(notice_links)" == "*ClickUp:* <https://app.clickup.com/t/86abc|86abc>"* ]]
  rr__update '.incident.source = "pager_duty"'
  [[ "$(notice_links)" == "*Pager duty:* "* ]]
}

@test "triage-thread notice links a duplicate to the PR that covers it" {
  seed_run sentry-shop-4f2 duplicate \
    '.incident.external_id = "SHOP-4F2" | .duplicate_of = {key: "sentry-shop-9z9", pr: {number: 77, url: "https://github.com/acme/shop/pull/77"}}'
  [ "$(notice | jq -r '.id')" = "duplicate:https://github.com/acme/shop/pull/77" ]
  [[ "$(notice_links)" == *"*GitHub PR:* <https://github.com/acme/shop/pull/77|acme/shop#77>" ]]
  [ "$(notice_status)" = ":link: *Duplicate* — same root cause as sentry-shop-9z9, already covered by the PR above" ]
}

@test "triage-thread notice names advisory flags and suggested patches" {
  seed_run sentry-shop-4f2 awaiting_review \
    '.pr = {number: 42, url: "https://github.com/acme/shop/pull/42"} | .incident.external_id = "SHOP-4F2"
     | .gate = {tier: "fix", reason: "", blocked_flags: [], advisory_flags: ["auth"]}'
  [ "$(notice_status)" = ":wrench: *Draft PR opened* — careful review: auth" ]
  rr_set '.status' 'suggested'
  rr_set '.gate' '{"tier": "suggest", "reason": "not auto-fixable; confidence 0.55 < threshold 0.8", "blocked_flags": [], "advisory_flags": []}'
  [ "$(notice | jq -r '.id')" = "suggested:https://github.com/acme/shop/pull/42" ]
  [ "$(notice_status)" = ":bulb: *Suggested patch* — needs a human to finish (not auto-fixable; confidence 0.55 &lt; threshold 0.8)" ]
}

@test "triage-thread reply splits more than ten cards over several messages" {
  reply_setup
  export DRY_RUN=0 SCAN_MAX_PER_SWEEP=0
  refs=()
  for i in 01 02 03 04 05 06 07 08 09 10 11 12; do
    seed_run "sentry-shop-$i" escalated \
      ".escalation = {reason: \"gate failed\", at: \"2999-01-01T00:00:00Z\"} | .incident.external_id = \"SHOP-$i\""
    refs+=("SHOP-$i")
  done
  run slack_triage_reply 3000000000.000008 "${refs[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"posted 12 update(s) to the triage thread"* ]]
  [ "$(grep -c 'chat.postMessage' "$TEST_TMP/curl.log")" -eq 2 ]
  # every message stays within Slack's 50-block limit
  while IFS= read -r line; do
    payload="{${line#*--data \{}"
    payload="${payload% http*}"
    [ "$(printf '%s' "$payload" | jq '.blocks | length')" -le 50 ]
  done < <(grep 'chat.postMessage' "$TEST_TMP/curl.log")
  RR_FILE="$STATE_ROOT/sentry-shop-12/run.json"
  [ "$(rr_get '.notify.slack')" = "escalated:2999-01-01T00:00:00Z" ]
}

@test "triage-thread reply is off by default and only logged under DRY_RUN" {
  slack_setup
  printf 'chat.postMessage|%s|0\n' "$FIX/slack_post_ok.json" >>"$FAKE_CURL_MAP"
  export SCAN_MAX_PER_SWEEP=0 # only the seeded run matters here
  seed_run sentry-shop-4f2 escalated '.escalation = {reason: "gate failed", at: "2999-01-01T00:00:00Z"}'
  run "$PIPELINE" scan --source slack
  [ "$status" -eq 0 ]
  ! grep -Fq 'chat.postMessage' "$TEST_TMP/curl.log"
  export SLACK_TRIAGE_REPLY=1 # DRY_RUN=1 from the test setup
  run "$PIPELINE" scan --source slack
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY_RUN: curl -X POST"*"chat.postMessage"*'"blocks":[{"type":"header"'* ]]
  ! grep -Fq 'chat.postMessage' "$TEST_TMP/curl.log"
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.notify.slack // ""')" = "" ]
}

@test "a failed triage-thread reply warns without failing the sweep" {
  reply_setup
  export DRY_RUN=0 SCAN_MAX_PER_SWEEP=0 # only the seeded run matters here
  cat >"$FAKE_CURL_MAP" <<EOF2
conversations.history|$FIX/slack_history.json|0
chat.postMessage|$FIX/slack_error.json|0
EOF2
  seed_run sentry-shop-4f2 escalated '.escalation = {reason: "gate failed", at: "2999-01-01T00:00:00Z"}'
  run "$PIPELINE" scan --source slack
  [ "$status" -eq 0 ]
  [[ "$output" == *"posting the summary to the triage thread failed"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.notify.slack // ""')" = "" ]
}

# --- duplicates follow the PR that covers them --------------------------------

seed_duplicate_4f2() { # SHOP-4F2 was linked to PR #77 of sentry-shop-9z9
  seed_run sentry-shop-4f2 duplicate \
    '.incident.external_id = "SHOP-4F2" | .duplicate_of = {key: "sentry-shop-9z9", pr: {number: 77, url: "https://github.com/acme/shop/pull/77"}}'
  export FAKE_GH_MAP="$TEST_TMP/gh.map" SCAN_MAX_PER_SWEEP=1
  printf '[{"shortId":"SHOP-4F2"}]' >"$TEST_TMP/list.json"
  sed -i.bak "s#^/projects/acme/shop/issues/|.*#/projects/acme/shop/issues/|$TEST_TMP/list.json|0#" "$FAKE_CURL_MAP"
}

@test "scan leaves a duplicate linked while its covering PR is open, even with SCAN_RETRY_ESCALATED=1" {
  seed_duplicate_4f2
  printf '{"state":"OPEN"}' >"$TEST_TMP/open.json"
  printf '%s\n' "--json state 77|$TEST_TMP/open.json|0" "headRefName|$FIX/gh_open_prs_none.json|0" >"$FAKE_GH_MAP"
  SCAN_RETRY_ESCALATED=1 run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  [[ "$output" == *"already duplicate (sentry-shop-9z9, PR #77 OPEN) — skipping"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "duplicate" ]
  [ "$(rr_get '.budget.calls')" = "0" ] # no model call, no second comment on the PR
}

@test "scan investigates a duplicate again once its covering PR was closed unmerged" {
  seed_duplicate_4f2
  printf '%s\n' "--json state 77|$FIX/gh_pr_view_closed.json|0" "headRefName|$FIX/gh_open_prs_none.json|0" >"$FAKE_GH_MAP"
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  [[ "$output" == *"closed without merging — investigating it again"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "awaiting_review" ]
  [ "$(rr_get '.duplicate_of')" = "null" ]
}

@test "scan keeps a duplicate linked when its covering PR merged or cannot be read" {
  seed_duplicate_4f2
  printf '%s\n' "--json state 77|$FIX/gh_pr_view_merged.json|0" >"$FAKE_GH_MAP"
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  [[ "$output" == *"PR #77 MERGED) — skipping"* ]]
  printf '%s\n' "--json state 77||1" >"$FAKE_GH_MAP"
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN: scan: could not read the state of PR #77"* ]]
  RR_FILE="$STATE_ROOT/sentry-shop-4f2/run.json"
  [ "$(rr_get '.status')" = "duplicate" ]
}
