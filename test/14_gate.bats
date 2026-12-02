#!/usr/bin/env bats
# gate_decide / risk_policy_text (SPEC §5 step 5): fix | suggest | escalate
# tiers, hard-block vs advisory risk flags, per-project configuration.

load helpers

setup() {
  fixsmith_test_setup
  export CONF_THRESHOLD=0.8
  unset HARD_BLOCK_FLAGS SUGGEST_MODE SUGGEST_THRESHOLD
}
teardown() { fixsmith_test_teardown; }

verdict() { # <auto_fixable> <confidence> <risk_flags-json> [files-json]
  jq -cn --argjson a "$1" --argjson c "$2" --argjson r "$3" --argjson f "${4:-[\"app.txt\"]}" \
    '{incident_key: "k", pr_title: "t", root_cause: "rc", confidence: $c,
      auto_fixable: $a, files: $f, risk_flags: $r, fix_plan: "p"}'
}

tier() { gate_decide "$1" | jq -r '.tier'; }

@test "gate: auto-fixable, confident, unflagged → fix" {
  [ "$(tier "$(verdict true 0.9 '[]')")" = "fix" ]
}

@test "gate: advisory flags do not block a fix and are reported" {
  out="$(gate_decide "$(verdict true 0.9 '["auth","external_api"]')")"
  [ "$(jq -r '.tier' <<<"$out")" = "fix" ]
  [ "$(jq -c '.advisory_flags' <<<"$out")" = '["auth","external_api"]' ]
  [ "$(jq -c '.blocked_flags' <<<"$out")" = '[]' ]
}

@test "gate: a default hard-blocked flag escalates however confident" {
  out="$(gate_decide "$(verdict true 0.99 '["payments","auth"]')")"
  [ "$(jq -r '.tier' <<<"$out")" = "escalate" ]
  [[ "$(jq -r '.reason' <<<"$out")" == "hard-blocked risk flags: payments; risk flags (advisory): auth" ]]
}

@test "gate: not auto-fixable but located and above the floor → suggest" {
  out="$(gate_decide "$(verdict false 0.55 '["auth"]')")"
  [ "$(jq -r '.tier' <<<"$out")" = "suggest" ]
  [[ "$(jq -r '.reason' <<<"$out")" == "not auto-fixable; confidence 0.55 < threshold 0.8; risk flags (advisory): auth" ]]
}

@test "gate: the suggestion floor is inclusive (0.4 at the default floor)" {
  [ "$(tier "$(verdict false 0.4 '[]')")" = "suggest" ]
}

@test "gate: below the suggestion floor escalates with the floor in the reason" {
  out="$(gate_decide "$(verdict false 0.15 '[]')")"
  [ "$(jq -r '.tier' <<<"$out")" = "escalate" ]
  [[ "$(jq -r '.reason' <<<"$out")" == *"below suggestion floor 0.4"* ]]
}

@test "gate: code not located never becomes a suggestion" {
  out="$(gate_decide "$(verdict false 0.6 '[]' '[]')")"
  [ "$(jq -r '.tier' <<<"$out")" = "escalate" ]
  [[ "$(jq -r '.reason' <<<"$out")" == *"code not located"* ]]
}

@test "gate: SUGGEST_MODE=off restores the strict two-way gate" {
  export SUGGEST_MODE=off
  out="$(gate_decide "$(verdict false 0.55 '[]')")"
  [ "$(jq -r '.tier' <<<"$out")" = "escalate" ]
  [ "$(jq -r '.reason' <<<"$out")" = "not auto-fixable; confidence 0.55 < threshold 0.8" ]
}

@test "gate: SUGGEST_THRESHOLD moves the floor" {
  export SUGGEST_THRESHOLD=0.6
  [ "$(tier "$(verdict false 0.55 '[]')")" = "escalate" ]
}

@test "gate: HARD_BLOCK_FLAGS is configurable (commas or spaces)" {
  export HARD_BLOCK_FLAGS="auth,external_api"
  [ "$(tier "$(verdict true 0.9 '["auth"]')")" = "escalate" ]
  [ "$(tier "$(verdict true 0.9 '["payments"]')")" = "fix" ]
}

@test "gate: HARD_BLOCK_FLAGS set but empty blocks nothing" {
  export HARD_BLOCK_FLAGS=""
  [ "$(tier "$(verdict true 0.9 '["payments","migration"]')")" = "fix" ]
}

@test "gate: an unknown HARD_BLOCK_FLAGS entry fails loudly" {
  export HARD_BLOCK_FLAGS="payment"
  run gate_decide "$(verdict true 0.9 '[]')"
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown risk flag 'payment'"* ]]
}

@test "gate: an unknown SUGGEST_MODE fails loudly" {
  export SUGGEST_MODE=comment
  run gate_decide "$(verdict false 0.5 '[]')"
  [ "$status" -ne 0 ]
  [[ "$output" == *"SUGGEST_MODE must be"* ]]
}

@test "risk policy: names this run's hard-blocked and advisory flags" {
  out="$(risk_policy_text)"
  [[ "$out" == *"- auth: authentication"* ]]
  [[ "$out" == *"Hard-blocked flags: migration, payments, secrets."* ]]
  [[ "$out" == *"Advisory flags: auth, external_api."* ]]
  export HARD_BLOCK_FLAGS=""
  out="$(risk_policy_text)"
  [[ "$out" == *"Hard-blocked flags: none."* ]]
}
