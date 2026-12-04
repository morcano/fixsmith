#!/usr/bin/env bash
# End-to-end DRY_RUN walkthrough of the whole pipeline (phase A → phase B →
# report) against the fixtures bundled with the test suite. No tokens, no
# network, no real repositories: claude/gh/curl are faked (test/bin) and
# every side effect is logged instead of executed (DRY_RUN=1).
#
# usage: examples/demo.sh          (sandbox is kept for inspection)
#        FIXSMITH_DEMO_KEEP=0 examples/demo.sh   (sandbox removed on exit)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIX="$ROOT/test/fixtures"
DEMO="$(mktemp -d "${TMPDIR:-/tmp}/fixsmith-demo.XXXXXX")"
if [ "${FIXSMITH_DEMO_KEEP:-1}" = "0" ]; then
  trap 'rm -rf "$DEMO"' EXIT
fi

say() { printf '\n== %s ==\n' "$*"; }

say "fixsmith DRY_RUN demo — sandbox: $DEMO"

# --- fake external world: shims on PATH + canned API/model responses --------
export PATH="$ROOT/test/bin:$PATH"
export DRY_RUN=1 STATE_ROOT="$DEMO/state" TRACKER=none
export GITHUB_ORG=acme GITHUB_REPO=shop BASE_BRANCH=main BRANCH_PREFIX=fix/ PR_TITLE_PREFIX='[Auto] '
export CONF_THRESHOLD=0.8 MAX_ROUNDS=3 POLL_INTERVAL_SEC=0 REVIEW_TIMEOUT_MIN=1
export CALL_TIMEOUT=30s BUDGET_USD_PER_CALL=0.50 BUDGET_USD_PER_RUN=3.00 MODEL=demo
export LINT_CMD=true TEST_CMD=true
export SENTRY_AUTH_TOKEN=demo-token SENTRY_ORG=acme
export FAKE_CURL_MAP="$DEMO/curl.map" FAKE_CLAUDE_MAP="$DEMO/claude.map" FAKE_GH_MAP="$DEMO/gh.map"

printf '[]' >"$DEMO/none.json"
cat >"$FAKE_CURL_MAP" <<EOF
/shortids/SHOP-4F2/|$FIX/sentry_shortid.json|0
/issues/1234501/events/latest/|$FIX/sentry_event_latest.json|0
/issues/1234501/|$FIX/sentry_issue.json|0
EOF
cat >"$FAKE_GH_MAP" <<EOF
pr list|$DEMO/none.json|0
pr view 42|$FIX/gh_pr_view_ready.json|0
graphql|$FIX/gh_review_threads.json|0
issues/42/comments|$FIX/gh_issue_comments.json|0
pulls/42/comments|$FIX/gh_inline_comments.json|0
EOF
cat >"$DEMO/edit.sh" <<'EOF'
echo "null guard added" >>app.txt
EOF
cat >"$FAKE_CLAUDE_MAP" <<EOF
investigating a production incident|$FIX/envelope_verdict_pass.json
once:triaging CodeRabbit review findings|$FIX/envelope_lanes_fix_a.json
triaging CodeRabbit review findings|$FIX/envelope_lanes_done.json
Apply the fix described|$FIX/envelope_resolve_ok.json|$DEMO/edit.sh
narrative for the incident-fix report|$FIX/envelope_report.json
EOF

# --- a demo target repo: seed → bare origin → clone (origin/main exists) ----
say "creating a throwaway target repo"
git init -q "$DEMO/seed"
(
  cd "$DEMO/seed" &&
    git config user.email demo@example.com && git config user.name "Demo" &&
    echo 'app v1' >app.txt && git add app.txt && git commit -q -m init &&
    git branch -q -M main
)
git clone -q --bare "$DEMO/seed" "$DEMO/origin.git"
git clone -q "$DEMO/origin.git" "$DEMO/project" 2>/dev/null
(cd "$DEMO/project" && git config user.email demo@example.com && git config user.name "Demo")
export PROJECT_PATH="$DEMO/project"

say "phase A: fetch → investigate → gate → ticket → fix → draft PR (side effects logged)"
"$ROOT/bin/pipeline.sh" phase-a SHOP-4F2

say "injecting PR #42 (a real phase A records the PR it created; DRY_RUN cannot)"
# shellcheck source=bin/lib.sh
source "$ROOT/bin/lib.sh"
rr_init sentry-shop-4f2
rr_set '.pr' '{"number": 42, "url": "https://github.com/acme/shop/pull/42"}'

say "phase B: wait for CodeRabbit → triage → fix round → clean exit"
"$ROOT/bin/pipeline.sh" phase-b SHOP-4F2

say "report: render + deliver"
"$ROOT/bin/pipeline.sh" report SHOP-4F2

say "final status"
"$ROOT/bin/pipeline.sh" status SHOP-4F2

say "artifacts"
echo "run record: $STATE_ROOT/sentry-shop-4f2/run.json"
echo "report:     $STATE_ROOT/sentry-shop-4f2/report.html"
if [ "${FIXSMITH_DEMO_KEEP:-1}" = "0" ]; then
  echo "sandbox will be removed (FIXSMITH_DEMO_KEEP=0)"
else
  echo "sandbox kept for inspection: $DEMO (delete when done)"
fi
