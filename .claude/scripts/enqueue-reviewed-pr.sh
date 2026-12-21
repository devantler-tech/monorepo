#!/usr/bin/env bash
# monorepo#5531: append the inspected revision to the required queue.
# The caller must complete the review and CI gates in merge-policy.md before --apply.
set -euo pipefail

unknown() {
  printf 'enqueue-reviewed-pr: %s\n' "$1" >&2
  exit 2
}

refused() {
  printf 'enqueue-reviewed-pr: %s\n' "$1" >&2
  exit 1
}

[[ $# == 4 && ( "$1" == --inspect || "$1" == --apply ) ]] ||
  unknown 'usage: enqueue-reviewed-pr.sh --inspect|--apply devantler-tech/REPO PR HEAD_SHA'
mode="$1"
repository="$2"
number="$3"
expected_head="$4"
[[ "$repository" =~ ^devantler-tech/[A-Za-z0-9._-]+$ && "$number" =~ ^[1-9][0-9]*$ &&
  "$expected_head" =~ ^[a-f0-9]{40}$ ]] || unknown 'expected a portfolio repository, PR number and full commit ID'

snapshot() {
  # shellcheck disable=SC2016 # GraphQL variables must reach GitHub literally.
  gh api graphql --hostname github.com -f query='
    query($repo: String!, $number: Int!) {
      repository(owner: "devantler-tech", name: $repo) {
        nameWithOwner isArchived defaultBranchRef { name }
        mergeQueue(branch: "main") { id }
        pullRequest(number: $number) {
          id number state isDraft headRefOid baseRefName mergedAt isInMergeQueue
          mergeQueueEntry { id jump position state enqueuedAt enqueuer { __typename login } }
        }
      }
    }' -f repo="${repository#*/}" -F number="$number" |
    jq -ce --arg repo "$repository" --argjson number "$number" '
      select((.errors // []) == []) | .data.repository
      | select(.nameWithOwner == $repo and .isArchived == false and .defaultBranchRef.name == "main")
      | select(.mergeQueue.id | type == "string" and length > 0) | .pullRequest
      | select(.number == $number and .baseRefName == "main")
      | select((.id | type == "string" and length > 0) and (.isInMergeQueue | type == "boolean"))'
}

emit_result() {
  jq -c --arg repo "$repository" --arg status "$1" --arg entry "${2:-}" '
    {status:$status, repository:$repo, pull_request:.number, head_sha:.headRefOid,
     queue_entry:.mergeQueueEntry, enqueue_receipt_id:(if $entry == "" then null else $entry end),
     merged_at:.mergedAt}' <<<"$current"
}

current="$(snapshot)" || unknown 'could not read the pull request and required main queue'
jq -e --arg head "$expected_head" '.headRefOid == $head' <<<"$current" >/dev/null ||
  refused 'pull request head moved'
jq -e '.state == "OPEN" and .isDraft == false' <<<"$current" >/dev/null ||
  refused 'pull request is closed, merged or a draft'

if jq -e '.isInMergeQueue' <<<"$current" >/dev/null; then
  jq -e '
    .mergeQueueEntry | (.id | type == "string" and length > 0) and .jump == false
  ' <<<"$current" >/dev/null || unknown 'could not confirm an ordinary queue entry'
  emit_result already_queued
  exit 0
fi
jq -e '.mergeQueueEntry == null' <<<"$current" >/dev/null || unknown 'inconsistent queue state'
if [[ "$mode" == --inspect ]]; then
  emit_result not_queued
  exit 0
fi

pull_request_id="$(jq -er '.id' <<<"$current")"
# shellcheck disable=SC2016 # GraphQL variables must reach GitHub literally.
receipt="$(gh api graphql --hostname github.com -f query='
  mutation($pr: ID!, $head: GitObjectID!) {
    enqueuePullRequest(input: {pullRequestId: $pr, expectedHeadOid: $head, jump: false}) {
      mergeQueueEntry { id jump pullRequest { id headRefOid } }
    }
  }' -f pr="$pull_request_id" -f head="$expected_head" |
  jq -er --arg pr "$pull_request_id" --arg head "$expected_head" '
    select((.errors // []) == []) | .data.enqueuePullRequest.mergeQueueEntry
    | select(.jump == false and .pullRequest.id == $pr and .pullRequest.headRefOid == $head)
    | .id | select(type == "string" and length > 0)')" ||
  unknown 'enqueue was not confirmed. Inspect the queue before another write'

current="$(snapshot)" || unknown 'enqueue returned a receipt but the readback failed. Inspect the queue before another write'
jq -e --arg head "$expected_head" '.headRefOid == $head' <<<"$current" >/dev/null ||
  unknown 'the pull request changed after enqueue. Inspect the queue before another write'
if jq -e --arg id "$receipt" '
  .state == "OPEN" and .isInMergeQueue and .mergeQueueEntry.jump == false and .mergeQueueEntry.id == $id
' <<<"$current" >/dev/null; then
  emit_result enqueued "$receipt"
elif jq -e '.state == "MERGED" and (.mergedAt | type == "string" and length > 0)' <<<"$current" >/dev/null; then
  # Terminal state can race the readback. The receipt proves admission, not how it merged.
  emit_result merged_after_enqueue "$receipt"
else
  unknown 'enqueue receipt did not match a live entry or terminal merge. Inspect the queue before another write'
fi
