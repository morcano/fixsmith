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
  printf '0' >"$FAKE_GH_STDOUT"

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
  [[ "$output" == *"run.json for sentry-shop-9aa has status 'awaiting_review' — nothing to do"* ]]
  [[ "$output" == *"sweep complete — ok: 2, escalated: 0, failed: 0"* ]]
  [[ "$output" == *"pending review → ./bin/pipeline.sh phase-b SHOP-4F2"* ]]
  [[ "$output" == *"pending review → ./bin/pipeline.sh phase-b SHOP-9AA"* ]]
}

@test "scan caps the sweep at SCAN_MAX_PER_SWEEP (request + client-side)" {
  export SCAN_MAX_PER_SWEEP=1
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  grep -Fq 'limit=1' "$TEST_TMP/curl.log"
  [ -f "$STATE_ROOT/sentry-shop-4f2/run.json" ]
  [ ! -e "$STATE_ROOT/sentry-shop-9aa" ]
  # a full batch means truncation — it must not be reported as a match total
  [[ "$output" == *"taking the 1 newest issue(s)"* ]]
  [[ "$output" == *"SCAN_MAX_PER_SWEEP=1 reached, more may match"* ]]
  [[ "$output" != *"1 issue(s) matched"* ]]
}

@test "scan reports a true total only when the cap is not reached" {
  export SCAN_MAX_PER_SWEEP=50 # fixture lists 2 issues → short batch
  seed_handled_9aa             # 9aa is skipped; the list still returns both refs
  run "$PIPELINE" scan
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 issue(s) matched"* ]]
  [[ "$output" == *"not reached — this is the full set"* ]]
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
  [[ "$output" == *"sweep complete — ok: 1, escalated: 1, failed: 0"* ]]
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

@test "scan rejects a ref argument and non-sentry sources" {
  run "$PIPELINE" scan SHOP-4F2
  [ "$status" -eq 1 ]
  [[ "$output" == *"scan takes no <ref>"* ]]
  run "$PIPELINE" scan --source clickup
  [ "$status" -eq 1 ]
  [[ "$output" == *"only sentry is supported"* ]]
}
