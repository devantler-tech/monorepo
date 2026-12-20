#!/usr/bin/env bash
# Codex goal continuations can open drafts without passing the scheduled
# selection stage (monorepo#5336). Keep the live count and ordinary draft write
# together, and serialize callers in the host's monorepo worktrees.
set -euo pipefail

here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=$(CDPATH='' cd -- "$here/../.." && pwd -P)

unknown() {
  printf 'open-codex-draft: %s\n' "$1" >&2
  exit 2
}

if [[ $# != 5 ]]; then
  unknown 'usage: open-codex-draft.sh devantler-tech/REPO BASE codex/HEAD TITLE BODY_FILE'
fi

repo=$1 base=$2 head=$3 title=$4 body_file=$5
[[ "$repo" =~ ^devantler-tech/[a-zA-Z0-9._-]+$ && "${repo##*/}" != . && "${repo##*/}" != .. ]] ||
  unknown 'expected a Devantler Tech repository'
[[ "$head" == codex/?* ]] || unknown 'expected a branch in the Codex writer namespace'
git check-ref-format "refs/heads/$head" ||
  unknown 'expected a branch in the Codex writer namespace'
git check-ref-format "refs/heads/$base" || unknown 'invalid base branch'
[[ -n "$title" && -f "$body_file" && -r "$body_file" ]] || unknown 'a title and a readable body file are required'

# Keep caller-provided fixture and repository overrides out of the write path.
unset AGENT_INSTANCES_FILE LANE_FORGE_READ LANE_DRAFTS_JSON
unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE
export GH_HOST=github.com

# shellcheck source-path=SCRIPTDIR
# shellcheck source=branch-op-lock.sh
source "$here/branch-op-lock.sh"

open_draft() {
  local actor count receipt status=0
  actor=$(gh api user --jq .login) || return 2
  jq -e --arg login "$actor" '
    .instances["codex-local"] |
    .namespace == "codex" and ([.authors.rest, (.furtherAuthors // [])[].rest] | index($login) != null)
  ' "$root/.claude/plugin-consumption/agent-instances.json" >/dev/null ||
    unknown 'the current GitHub identity is not registered for Codex'

  count=$(bash "$here/lane-draft-count.sh" --lane codex) || status=$?
  printf '%s\n' "$count" >&2
  ((status == 0)) || return "$status"
  receipt=${count##*$'\n'}
  [[ "$receipt" =~ ^lane=codex\ drafts=[0-9]+\ cap=[0-9]+\ verdict=WITHIN$ ]] ||
    unknown 'the draft count did not return a valid admission'
  gh pr create --draft --repo "github.com/$repo" --base="$base" --head="$head" \
    --title="$title" --body-file="$body_file"
}

branch_op_lock_run "$root" --timeout-sec 15 -- open_draft
