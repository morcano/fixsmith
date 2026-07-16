#!/usr/bin/env bash
# fixsmith installer:
#   ./install.sh                    dependency doctor (SPEC §10)
#   ./install.sh --hooks [TARGET]   copy the PreToolUse deny-hook into the
#                                   target repo (SPEC §3 optional backstop);
#                                   TARGET defaults to PROJECT_PATH from .env
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

env_value() { # <name> — read a NAME=value line from .env (quotes stripped)
  [ -f "$ROOT/.env" ] || return 0
  sed -n "s/^$1=//p" "$ROOT/.env" | tail -1 | tr -d '"'
}

# ------------------------------------------------------------------ doctor --

doctor() {
  local FAIL=0

  ok() { printf 'OK    %s\n' "$1"; }

  miss() { # <what> <hint>
    printf 'MISS  %s\n      hint: %s\n' "$1" "$2"
    FAIL=1
  }

  check_cmd() { # <cmd> <hint>
    if command -v "$1" >/dev/null 2>&1; then
      ok "$1"
    else
      miss "$1" "$2"
    fi
  }

  if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
    ok "bash >= 4 (found ${BASH_VERSION})"
  else
    miss "bash >= 4 (found ${BASH_VERSION})" \
      "install a newer bash (macOS: brew install bash; Windows: use WSL2)"
  fi

  check_cmd git "install git: https://git-scm.com or your package manager"
  check_cmd jq "apt-get install jq / brew install jq"
  check_cmd curl "apt-get install curl / brew install curl"
  check_cmd envsubst "install gettext: apt-get install gettext-base / brew install gettext"

  if ! command -v claude >/dev/null 2>&1; then
    miss "claude" "npm install -g @anthropic-ai/claude-code, then run 'claude' once to authenticate"
  else
    # Live auth preflight: a stale token surfaces here instead of mid-run.
    local probe
    if probe="$(claude -p ok --output-format json --max-turns 1 2>/dev/null)" &&
      printf '%s' "$probe" | jq -e '.is_error != true' >/dev/null 2>&1; then
      ok "claude (authenticated)"
    else
      miss "claude authentication" "run 'claude' once and '/login' to refresh your subscription token"
    fi
  fi

  if command -v gh >/dev/null 2>&1; then
    if gh auth status >/dev/null 2>&1; then
      ok "gh (authenticated)"
    else
      miss "gh authentication" "run 'gh auth login'"
    fi
  else
    miss "gh" "install GitHub CLI: https://cli.github.com, then 'gh auth login'"
  fi

  echo
  if [ "$FAIL" -ne 0 ]; then
    echo "install.sh: some dependencies are missing — follow the hints above and re-run." >&2
    exit 1
  fi
  echo "install.sh: all dependencies OK."
}

# ------------------------------------------------------------------- hooks --

install_hooks() { # [target-repo]
  local target="${1:-}" patterns="" g p out
  local -a globs

  if [ -z "$target" ]; then
    target="${PROJECT_PATH:-}"
  fi
  if [ -z "$target" ]; then
    target="$(env_value PROJECT_PATH)"
  fi
  if [ -z "$target" ]; then
    echo "usage: ./install.sh --hooks <target-repo>   (or set PROJECT_PATH in .env)" >&2
    exit 64
  fi
  [ -d "$target" ] || {
    echo "install.sh: target repo not found: $target" >&2
    exit 1
  }

  if [ -z "${PROTECTED_PATHS:-}" ]; then
    PROTECTED_PATHS="$(env_value PROTECTED_PATHS)"
  fi
  : "${PROTECTED_PATHS:=app/Billing/** database/migrations/** app/Auth/**}"

  # Globs become sh `case` patterns: ** → * (case * already crosses "/"),
  # plus a */-prefixed variant so absolute paths match too.
  read -r -a globs <<<"$PROTECTED_PATHS"
  for g in "${globs[@]}"; do
    p="${g//\*\*/*}"
    patterns="${patterns:+$patterns|}$p|*/$p"
  done

  out="$target/.claude/settings.local.json"
  if [ -e "$out" ]; then
    echo "install.sh: $out already exists — merge templates/settings.hooks.json into it manually" >&2
    exit 1
  fi
  mkdir -p "$target/.claude"
  # shellcheck disable=SC2016 # envsubst placeholder list, not shell expansion
  PROTECTED_CASE_PATTERNS="$patterns" envsubst '${PROTECTED_CASE_PATTERNS}' \
    <"$ROOT/templates/settings.hooks.json" >"$out"
  echo "install.sh: PreToolUse deny-hook installed at $out"
  echo "            protected globs: $PROTECTED_PATHS"
}

# -------------------------------------------------------------------- main --

case "${1:-}" in
  "")
    doctor
    ;;
  --hooks)
    shift
    install_hooks "${1:-}"
    ;;
  *)
    echo "usage: ./install.sh [--hooks [TARGET]]" >&2
    exit 64
    ;;
esac
