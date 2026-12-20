#!/usr/bin/env bash
# Route the raw shell draft form observed in Codex goals (monorepo#5336).
# The hook recognises direct calls with literal arguments or unique top-level
# assignments. The reviewed entry point owns admission for ordinary drafts.
set -euo pipefail

command_text=$(jq -er '
  select(.hook_event_name == "PreToolUse" and .tool_name == "Bash")
  | .tool_input.command | strings | select(contains("gh") and contains("create"))
' 2>/dev/null) || exit 0

# Parse shell syntax without running it. Other commands and deployments without
# the parser continue to use the normal instruction and admission paths.
command -v shfmt >/dev/null 2>&1 || exit 0
here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
if printf '%s\n' "$command_text" | shfmt -ln bash -tojson 2>/dev/null |
  jq -e -f "$here/codex-pr-cli-admission.jq" >/dev/null 2>&1; then
  printf '%s\n' 'Use .claude/scripts/open-codex-draft.sh for ordinary Codex drafts. See the GitHub artifacts guide for exceptions.' >&2
  exit 2
fi
