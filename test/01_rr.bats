#!/usr/bin/env bats
# Run-record helpers: init, get/set, rounds, cost accounting (§6.3).

load helpers

setup() { fixsmith_test_setup; }
teardown() { fixsmith_test_teardown; }

@test "rr_init creates the §6.3 skeleton keyed by incident" {
  rr_init test-key-1
  [ -f "$STATE_ROOT/test-key-1/run.json" ]
  [ "$(rr_get '.status')" = "phase_a" ]
  [ "$(rr_get '.incident.key')" = "test-key-1" ]
  [ "$(rr_get '.budget.usd_spent')" = "0" ]
  [ "$(rr_get '.budget.calls')" = "0" ]
  [ "$(rr_get '.rounds | length')" = "0" ]
  [ "$(rr_get '.escalation')" = "null" ]
}

@test "rr_init copies §6.0 identity fields from incident.json" {
  cat >"$TEST_TMP/incident.json" <<'EOF'
{"source":"sentry","external_id":"PROJ-4F2","key":"sentry-proj-4f2","url":"https://sentry.example/4f2","title":"t","description":"d","stack_traces":[],"links":{"sentry":[],"other":[]}}
EOF
  rr_init sentry-proj-4f2 "$TEST_TMP/incident.json"
  [ "$(rr_get '.incident.source')" = "sentry" ]
  [ "$(rr_get '.incident.external_id')" = "PROJ-4F2" ]
  [ "$(rr_get '.incident.key')" = "sentry-proj-4f2" ]
  [ "$(rr_get '.incident.url')" = "https://sentry.example/4f2" ]
}

@test "rr_init is idempotent — re-init never clobbers existing state" {
  rr_init test-key-1
  rr_set '.status' 'resolving'
  rr_init test-key-1
  [ "$(rr_get '.status')" = "resolving" ]
}

@test "rr_set round-trips strings, JSON objects, numbers, and null" {
  rr_init k
  rr_set '.status' 'awaiting_review'
  [ "$(rr_get '.status')" = "awaiting_review" ]
  rr_set '.pr' '{"number": 12, "url": "https://github.example/pr/12"}'
  [ "$(rr_get '.pr.number')" = "12" ]
  [ "$(rr_get '.pr.url')" = "https://github.example/pr/12" ]
  rr_set '.verdict.confidence' '0.9'
  [ "$(rr_get '.verdict.confidence')" = "0.9" ]
  rr_set '.escalation' 'null'
  [ "$(rr_get '.escalation')" = "null" ]
}

@test "rr_append_round grows .rounds and keeps prior entries" {
  rr_init k
  rr_append_round '{"n":1,"digest":"aaa","fixed":2,"acked":1,"commit":"c1"}'
  rr_append_round '{"n":2,"digest":"bbb","fixed":0,"acked":0,"commit":"c2"}'
  [ "$(rr_get '.rounds | length')" = "2" ]
  [ "$(rr_get '.rounds[0].n')" = "1" ]
  [ "$(rr_get '.rounds[1].digest')" = "bbb" ]
}

@test "rr_append_round rejects non-object input" {
  rr_init k
  run rr_append_round 'not json'
  [ "$status" -ne 0 ]
  [ "$(rr_get '.rounds | length')" = "0" ]
}

@test "rr helpers refuse to run before rr_init" {
  run rr_get '.status'
  [ "$status" -ne 0 ]
  [[ "$output" == *"rr_init first"* ]]
}

@test "rr_add_cost accumulates spend and call count" {
  rr_init k
  rr_add_cost 0.25
  rr_add_cost 0.5
  [ "$(rr_get '.budget.calls')" = "2" ]
  [ "$(rr_get '.budget.usd_spent')" = "0.75" ]
}

@test "rr_budget_exceeded flips only above the per-run cap" {
  rr_init k
  export BUDGET_USD_PER_RUN=1.00
  rr_add_cost 1.00
  run rr_budget_exceeded # exactly at the cap: not exceeded (spec: strictly >)
  [ "$status" -ne 0 ]
  rr_add_cost 0.25
  run rr_budget_exceeded
  [ "$status" -eq 0 ]
}
