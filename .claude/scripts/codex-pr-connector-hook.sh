#!/usr/bin/env bash
# Codex can open a PR through the GitHub connector without reaching shell draft
# admission. Route portfolio requests in the Codex writer namespace through the
# reviewed draft entry point (monorepo#5336).
set -euo pipefail

deny() {
  printf '%s\n' "$1" >&2
  exit 2
}

decision=$(jq -ers '
  def branch_name: strings | sub("^[^:]+:"; "") | sub("^refs/heads/"; "") | select(length > 0);

  if length != 1 or .[0].hook_event_name != "PreToolUse" then error("invalid hook input")
  else .[0].tool_input end
  | if type != "object" or (.repository_full_name | type) != "string" then error("missing repository")
    elif (.repository_full_name | ascii_downcase | startswith("devantler-tech/") | not) then "allow"
    else [.head, .head_branch | branch_name] as $branches
      | if $branches == [] then error("missing head")
        elif any($branches[]; startswith("codex/")) then "deny"
        else "allow" end
    end
' 2>/dev/null) || deny 'Could not identify the target of the GitHub connector pull request.'

case "$decision" in
allow) exit 0 ;;
deny) deny 'Use .claude/scripts/open-codex-draft.sh for ordinary Codex drafts. See the GitHub artifacts guide for exceptions.' ;;
*) deny 'Could not identify the target of the GitHub connector pull request.' ;;
esac
