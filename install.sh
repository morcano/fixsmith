#!/usr/bin/env bash
# fixsmith dependency doctor (SPEC §10): verifies bash>=4, git, jq, curl,
# gh (authenticated), envsubst, claude — printing a fix hint for every miss.
# Exits 0 when everything is present, 1 otherwise.
set -euo pipefail

FAIL=0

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
check_cmd claude "npm install -g @anthropic-ai/claude-code, then run 'claude' once to authenticate"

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
