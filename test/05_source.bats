#!/usr/bin/env bats
# Source adapters (§6.0): ref auto-detection, sentry + clickup happy paths,
# 404s, and Sentry-link enrichment (SPEC §5 Incident sources).

load helpers

FIX="$BATS_TEST_DIRNAME/fixtures"
SENTRY_SH="$BATS_TEST_DIRNAME/../adapters/source/sentry.sh"
CLICKUP_SH="$BATS_TEST_DIRNAME/../adapters/source/clickup.sh"

setup() {
  fixsmith_test_setup
  export FAKE_CURL_MAP="$TEST_TMP/curl.map"
  export SENTRY_AUTH_TOKEN=fake-sentry-token
  export SENTRY_ORG=acme
  export CLICKUP_TOKEN=fake-clickup-token
}

teardown() { fixsmith_test_teardown; }

@test "src_detect: ref auto-detection table" {
  [ "$(src_detect PROJ-123)" = sentry ]
  [ "$(src_detect SHOP-4F2)" = sentry ]
  # project slugs with hyphens, as in the triage posts (SPEC §12)
  [ "$(src_detect WEB-PRODUCTION-5DT)" = sentry ]
  [ "$(src_detect api-production-27a)" = sentry ]
  [ "$(src_detect 86d3p8vyr)" = clickup ]
  [ "$(src_detect '#86d3p8vyr')" = clickup ]
  [ "$(src_detect 'https://app.clickup.com/t/86d3p8vyr')" = clickup ]
  run src_detect 'https://acme.sentry.io/issues/1234501/'
  [ "$status" -ne 0 ] # numeric-id sentry URLs are rejected (SPEC §12)
  # short-ID links, as the daily triage posts write them (SPEC §12)
  [ "$(src_detect 'https://acme.sentry.io/issues/WEB-PRODUCTION-5DT')" = sentry ]
  [ "$(src_detect 'https://sentry.io/organizations/acme/issues/SHOP-4F2/?project=1')" = sentry ]
  run src_detect 'not a ref!!'
  [ "$status" -ne 0 ]
}

@test "source detection reads the URL host, never a look-alike in the query" {
  [ "$(src_detect 'https://acme.sentry.io/issues/SHOP-4F2?referrer=https://app.clickup.com/t/86d3p8vyr')" = sentry ]
  [ "$(src_external_id sentry 'https://acme.sentry.io/issues/SHOP-4F2?referrer=https://app.clickup.com/t/x')" = SHOP-4F2 ]
  run src_detect 'https://evil.example/app.clickup.com/t/86d3p8vyr'
  [ "$status" -ne 0 ]
  run src_detect 'https://evil.example/?u=acme.sentry.io/issues/SHOP-4F2'
  [ "$status" -ne 0 ]
}

@test "a Sentry link from another organization is refused when SENTRY_ORG is set" {
  export SENTRY_ORG=acme
  [ "$(src_external_id sentry 'https://acme.sentry.io/issues/SHOP-4F2')" = SHOP-4F2 ]
  [ "$(src_external_id sentry 'https://sentry.io/organizations/acme/issues/SHOP-4F2/')" = SHOP-4F2 ]
  [ "$(src_external_id sentry 'https://us.sentry.io/issues/SHOP-4F2/')" = SHOP-4F2 ] # no org named
  run src_external_id sentry 'https://other.sentry.io/issues/SHOP-4F2'
  [ "$status" -ne 0 ]
  [[ "$output" == *"organization 'other', not SENTRY_ORG 'acme'"* ]]
  run src_external_id sentry 'https://sentry.io/organizations/other/issues/SHOP-4F2/'
  [ "$status" -ne 0 ]
  # an org in the host and another in the path: both must match
  [ "$(src_external_id sentry 'https://acme.sentry.io/organizations/acme/issues/SHOP-4F2/')" = SHOP-4F2 ]
  run src_external_id sentry 'https://other.sentry.io/organizations/acme/issues/SHOP-4F2/'
  [ "$status" -ne 0 ]
  [[ "$output" == *"organization 'other'"* ]]
  run src_external_id sentry 'https://acme.sentry.io/organizations/other/issues/SHOP-4F2/'
  [ "$status" -ne 0 ]
}

@test "a Sentry issue path inside the query string or fragment is not an issue link" {
  run src_external_id sentry 'https://sentry.io?next=/issues/SHOP-4F2'
  [ "$status" -ne 0 ]
  run src_external_id sentry 'https://acme.sentry.io/?next=/issues/SHOP-4F2'
  [ "$status" -ne 0 ]
  run src_external_id sentry 'https://acme.sentry.io/#/issues/SHOP-4F2'
  [ "$status" -ne 0 ]
  [ "$(src_external_id sentry 'https://acme.sentry.io/issues/SHOP-4F2?query=value')" = SHOP-4F2 ]
}

@test "src_external_id and incident_key produce canonical §6.0 values" {
  [ "$(src_external_id sentry shop-4f2)" = SHOP-4F2 ]
  # a short-ID URL and the bare short ID name the same incident key
  [ "$(src_external_id sentry 'https://acme.sentry.io/issues/web-production-5dt/')" = WEB-PRODUCTION-5DT ]
  [ "$(src_external_id sentry 'https://acme.sentry.io/issues/SHOP-4F2?referrer=slack#x')" = SHOP-4F2 ]
  run src_external_id sentry 'https://acme.sentry.io/issues/1234501/'
  [ "$status" -ne 0 ]
  [ "$(src_external_id clickup 'https://app.clickup.com/t/86d3p8vyr?comment=1')" = 86d3p8vyr ]
  [ "$(src_external_id clickup 'https://app.clickup.com/t/86d3p8vyr/')" = 86d3p8vyr ]
  [ "$(src_external_id clickup '#86d3p8vyr')" = 86d3p8vyr ]
  [ "$(incident_key sentry SHOP-4F2)" = sentry-shop-4f2 ]
  [ "$(incident_key clickup 86d3p8vyr)" = clickup-86d3p8vyr ]
}

@test "sentry adapter: short-ID happy path produces a §6.0 incident" {
  cat >"$FAKE_CURL_MAP" <<EOF
/shortids/SHOP-4F2/|$FIX/sentry_shortid.json|0
/issues/1234501/events/latest/|$FIX/sentry_event_latest.json|0
/issues/1234501/|$FIX/sentry_issue.json|0
EOF
  out="$("$SENTRY_SH" SHOP-4F2)"
  printf '%s' "$out" | jq -e '
    .source == "sentry"
    and .external_id == "SHOP-4F2"
    and .key == "sentry-shop-4f2"
    and .url == "https://acme.sentry.io/issues/1234501/"
    and (.stack_traces | length) == 1
    and (.links.sentry | length) == 1'
  [[ "$(printf '%s' "$out" | jq -r '.stack_traces[0]')" == *"renderTotal (app/checkout/summary.js:42)"* ]]
  grep -Fq 'Bearer fake-sentry-token' "$FAKE_CURL_LOG"
}

@test "sentry adapter: lowercase short id is canonicalized before lookup" {
  cat >"$FAKE_CURL_MAP" <<EOF
/shortids/SHOP-4F2/|$FIX/sentry_shortid.json|0
/issues/1234501/events/latest/|$FIX/sentry_event_latest.json|0
/issues/1234501/|$FIX/sentry_issue.json|0
EOF
  out="$("$SENTRY_SH" shop-4f2)"
  printf '%s' "$out" | jq -e '.key == "sentry-shop-4f2"'
}

@test "sentry adapter: issue-URL ref (enrichment mode) skips short-ID lookup" {
  cat >"$FAKE_CURL_MAP" <<EOF
/issues/1234501/events/latest/|$FIX/sentry_event_latest.json|0
/issues/1234501/|$FIX/sentry_issue.json|0
EOF
  out="$("$SENTRY_SH" 'https://acme.sentry.io/issues/1234501/')"
  printf '%s' "$out" | jq -e '.key == "sentry-shop-4f2" and (.stack_traces | length) == 1'
}

@test "sentry adapter: short-ID issue URL (triage-post link) resolves via short-ID lookup" {
  cat >"$FAKE_CURL_MAP" <<EOF
/shortids/SHOP-4F2/|$FIX/sentry_shortid.json|0
/issues/1234501/events/latest/|$FIX/sentry_event_latest.json|0
/issues/1234501/|$FIX/sentry_issue.json|0
EOF
  out="$("$SENTRY_SH" 'https://acme.sentry.io/issues/shop-4f2/?referrer=slack')"
  printf '%s' "$out" | jq -e '.key == "sentry-shop-4f2" and (.stack_traces | length) == 1'
}

@test "sentry adapter: 404 on short-ID lookup dies loudly" {
  cat >"$FAKE_CURL_MAP" <<EOF
/shortids/NOPE-1/||22
EOF
  run "$SENTRY_SH" NOPE-1
  [ "$status" -ne 0 ]
  [[ "$output" == *"short ID lookup failed for NOPE-1"* ]]
}

@test "clickup adapter: happy path without sentry links" {
  cat >"$FAKE_CURL_MAP" <<EOF
/task/86d3p8vyr/comment|$FIX/clickup_comments.json|0
/task/86d3p8vyr|$FIX/clickup_task.json|0
EOF
  out="$("$CLICKUP_SH" 'https://app.clickup.com/t/86d3p8vyr')"
  printf '%s' "$out" | jq -e '
    .source == "clickup"
    and .external_id == "86d3p8vyr"
    and .key == "clickup-86d3p8vyr"
    and .title == "Checkout crashes on empty cart"
    and (.stack_traces | length) == 0
    and (.links.sentry | length) == 0'
  [[ "$(printf '%s' "$out" | jq -r '.description')" == *"qa.anna: Repro confirmed on mobile Safari"* ]]
}

@test "clickup adapter: embedded sentry link enriches stack traces" {
  cat >"$FAKE_CURL_MAP" <<EOF
/task/86d3p8vyr/comment|$FIX/clickup_comments.json|0
/task/86d3p8vyr|$FIX/clickup_task_sentry.json|0
/issues/1234501/events/latest/|$FIX/sentry_event_latest.json|0
/issues/1234501/|$FIX/sentry_issue.json|0
EOF
  out="$("$CLICKUP_SH" 86d3p8vyr)"
  printf '%s' "$out" | jq -e '
    (.stack_traces | length) == 1
    and (.links.sentry | length) == 1
    and (.links.sentry[0] | contains("1234501"))'
  [[ "$(printf '%s' "$out" | jq -r '.stack_traces[0]')" == *"summary.js:42"* ]]
}

@test "clickup adapter: enrichment is skipped loudly without SENTRY_* config" {
  unset SENTRY_AUTH_TOKEN
  cat >"$FAKE_CURL_MAP" <<EOF
/task/86d3p8vyr/comment|$FIX/clickup_comments.json|0
/task/86d3p8vyr|$FIX/clickup_task_sentry.json|0
EOF
  out="$("$CLICKUP_SH" 86d3p8vyr 2>"$TEST_TMP/stderr.log")"
  printf '%s' "$out" | jq -e '(.stack_traces | length) == 0 and (.links.sentry | length) == 1'
  grep -Fq 'skipping enrichment' "$TEST_TMP/stderr.log"
}

@test "clickup adapter: a dead sentry link warns but keeps the incident" {
  cat >"$FAKE_CURL_MAP" <<EOF
/task/86d3p8vyr/comment|$FIX/clickup_comments.json|0
/task/86d3p8vyr|$FIX/clickup_task_sentry.json|0
/issues/1234501/||22
EOF
  out="$("$CLICKUP_SH" 86d3p8vyr 2>"$TEST_TMP/stderr.log")"
  printf '%s' "$out" | jq -e '(.stack_traces | length) == 0 and .key == "clickup-86d3p8vyr"'
  grep -Fq 'enrichment failed' "$TEST_TMP/stderr.log"
}

@test "clickup adapter: 404 on task fetch dies loudly" {
  cat >"$FAKE_CURL_MAP" <<EOF
/task/deadbeef||22
EOF
  run "$CLICKUP_SH" deadbeef
  [ "$status" -ne 0 ]
  [[ "$output" == *"task fetch failed for deadbeef"* ]]
}
