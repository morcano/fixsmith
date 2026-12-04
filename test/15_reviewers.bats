#!/usr/bin/env bats
# gh_pr_request_reviewers (SPEC §5 step 10): PR_REVIEWERS parsing, one request
# per reviewer, best-effort failures, team handling, DRY_RUN.

load helpers

setup() {
  fixsmith_test_setup
  export GITHUB_ORG=acme GITHUB_REPO=shop
  export DRY_RUN=0
  export FAKE_GH_MAP="$TEST_TMP/gh.map"
}
teardown() { fixsmith_test_teardown; }

@test "reviewers: users and a team are requested one call each" {
  printf 'requested_reviewers||0\n' >"$FAKE_GH_MAP"
  run gh_pr_request_reviewers 42 "alice, @bob  acme/backend"
  [ "$status" -eq 0 ]
  [ "$(grep -c requested_reviewers "$FAKE_GH_LOG")" -eq 3 ]
  grep -Fxq 'gh api -X POST repos/acme/shop/pulls/42/requested_reviewers -f reviewers[]=alice' "$FAKE_GH_LOG"
  grep -Fxq 'gh api -X POST repos/acme/shop/pulls/42/requested_reviewers -f reviewers[]=bob' "$FAKE_GH_LOG"
  grep -Fxq 'gh api -X POST repos/acme/shop/pulls/42/requested_reviewers -f team_reviewers[]=backend' "$FAKE_GH_LOG"
  [[ "$output" == *"requested review from acme/backend on PR #42"* ]]
}

@test "reviewers: a refused reviewer (e.g. the PR author) warns and the rest still go" {
  printf '%s\n' 'reviewers[]=fixsmith-bot||1' 'requested_reviewers||0' >"$FAKE_GH_MAP"
  run gh_pr_request_reviewers 42 "fixsmith-bot,carol"
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN: could not request review from 'fixsmith-bot'"* ]]
  [[ "$output" == *"requested review from carol on PR #42"* ]]
}

@test "reviewers: a team outside GITHUB_ORG and malformed names are skipped" {
  printf 'requested_reviewers||0\n' >"$FAKE_GH_MAP"
  run gh_pr_request_reviewers 42 "other/backend,a.b,ACME/Backend"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipping reviewer team 'other/backend'"* ]]
  [[ "$output" == *"skipping malformed reviewer 'a.b'"* ]]
  [ "$(grep -c requested_reviewers "$FAKE_GH_LOG")" -eq 1 ]
  grep -Fq 'team_reviewers[]=Backend' "$FAKE_GH_LOG"
}

@test "reviewers: no PR number outside DRY_RUN → warn, no gh call" {
  run gh_pr_request_reviewers 0 "alice"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no PR number"* ]]
  [ ! -s "$FAKE_GH_LOG" ]
}

@test "reviewers: DRY_RUN logs the request instead of executing it" {
  export DRY_RUN=1
  run gh_pr_request_reviewers 0 "alice"
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY_RUN: gh api -X POST repos/acme/shop/pulls/0/requested_reviewers -f reviewers\[\]=alice"* ]]
  [ ! -s "$FAKE_GH_LOG" ]
}

@test "reviewers: names on several lines are all requested" {
  printf 'requested_reviewers||0\n' >"$FAKE_GH_MAP"
  run gh_pr_request_reviewers 42 $'alice\nbob,\r\n\tcarol'
  [ "$status" -eq 0 ]
  [ "$(grep -c requested_reviewers "$FAKE_GH_LOG")" -eq 3 ]
  grep -Fq 'reviewers[]=carol' "$FAKE_GH_LOG"
}
