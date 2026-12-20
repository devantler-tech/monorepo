#!/usr/bin/env bash
# test-inputs: .codex/hooks.json .claude/guides/github-artifacts.md
set -euo pipefail

here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root="$here/../.."
hook="$here/codex-pr-connector-hook.sh"

jq -e '
  [.hooks.PreToolUse[]? as $entry | $entry.hooks[] |
    select(.type == "command" and (.command | endswith("/.claude/scripts/codex-pr-connector-hook.sh\""))) |
    $entry.matcher] == ["^mcp__codex_apps__github[._]create_pull_request$"]
' "$root/.codex/hooks.json" >/dev/null ||
  { printf '%s\n' 'The GitHub connector creation hook is missing or matches other tools.' >&2; exit 1; }

payload() {
  jq -nc --arg repo "$1" --arg head "$2" --arg field "${3:-head}" '
    {
      hook_event_name: "PreToolUse",
      tool_name: "mcp__codex_apps__github_create_pull_request",
      tool_input: {repository_full_name: $repo, ($field): $head}
    }
  '
}

check_result() {
  local expected=$1 message=$2 input=$3 result status=0
  result=$(printf '%s\n' "$input" | bash "$hook" 2>&1) || status=$?
  if [[ "$status" != "$expected" || "$result" != "$message" ]]; then
    printf 'Expected status %s and message %s, got status %s and message %s\n' \
      "$expected" "$message" "$status" "$result" >&2
    exit 1
  fi
}

deny='Use .claude/scripts/open-codex-draft.sh for ordinary Codex drafts. See the GitHub artifacts guide for exceptions.'
uncertain='Could not identify the target of the GitHub connector pull request.'
check_result 2 "$deny" "$(payload devantler-tech/platform codex/repair)"
check_result 2 "$deny" "$(payload Devantler-Tech/platform devantler-tech:codex/repair)"
check_result 2 "$deny" "$(payload devantler-tech/platform refs/heads/codex/repair head_branch)"
check_result 0 '' "$(payload devantler-tech/platform claude/repair)"
check_result 0 '' "$(payload example-owner/platform codex/repair)"
check_result 2 "$uncertain" "$(payload devantler-tech/platform '')"
check_result 2 "$uncertain" '{'

grep -Fq 'Use the guarded command when the GitHub connector offers to create the pull request.' \
  "$root/.claude/guides/github-artifacts.md"
printf 'GitHub connector routing hook tests passed.\n'
