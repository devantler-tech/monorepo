#!/usr/bin/env bash
# test-inputs: AGENTS.md .claude/guides/merge-policy.md
# Exercise the exact queue write and readback without making GitHub requests.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fixture_dir="$(mktemp -d)"
test_run_completed=0
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$fixture_dir"
  if [[ "$test_run_completed" != 1 ]]; then
    printf '%s\n' 'enqueue-reviewed-pr.test.sh: aborted before finishing' >&2
    [[ "$status" != 0 ]] || status=1
    exit "$status"
  fi
}
trap on_exit EXIT

head=0123456789abcdef0123456789abcdef01234567
cat >"$fixture_dir/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1 $2 $3 $4 $5" == 'api graphql --hostname github.com -f' ]] || exit 99
case "$6" in
  *'mutation('*)
    [[ $# == 10 && "$7 $8 $9 ${10}" == "-f pr=PR_7 -f head=$FIXTURE_HEAD" &&
      "$6" == *'expectedHeadOid: $head, jump: false'* ]] || exit 99
    printf 'write\n' >>"$FIXTURE_LOG"
    [[ "$FIXTURE_CASE" != rejected ]] || exit 1
    entry=ENTRY_7
    [[ "$FIXTURE_CASE" != invalid_receipt ]] || entry=''
    jq -cn --arg id "$entry" --arg head "$FIXTURE_HEAD" '
      {data:{enqueuePullRequest:{mergeQueueEntry:{
        id:$id, jump:false, pullRequest:{id:"PR_7",headRefOid:$head}}}}}'
    ;;
  *'query('*)
    [[ $# == 10 && "$7 $8 $9 ${10}" == '-f repo=platform -F number=7' &&
      "$6" == *'enqueuedAt enqueuer { __typename login }'* ]] || exit 99
    queue='{"id":"QUEUE_1"}'
    entry=null
    actual_head="$FIXTURE_HEAD"
    state=OPEN
    draft=false
    timestamp=null
    if [[ -s "$FIXTURE_LOG" ]]; then
      case "$FIXTURE_CASE" in
        readback_failed) exit 1 ;;
        terminal) state=MERGED; timestamp='"2026-12-21T02:00:00Z"' ;;
        lost_receipt) entry='{"id":"WRONG_ENTRY","jump":false,"position":9,"state":"QUEUED"}' ;;
        *) entry='{"id":"ENTRY_7","jump":false,"position":53,"state":"QUEUED"}' ;;
      esac
    else
      case "$FIXTURE_CASE" in
        unreadable) printf '%s\n' '{"data":null}'; exit 0 ;;
        no_queue) queue=null ;;
        stale) actual_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ;;
        draft) draft=true ;;
        queued) entry='{"id":"ENTRY_7","jump":false,"position":17,"state":"QUEUED"}' ;;
        priority) entry='{"id":"ENTRY_7","jump":true,"position":1,"state":"QUEUED"}' ;;
      esac
    fi
    jq -cn --argjson queue "$queue" --argjson entry "$entry" --arg head "$actual_head" \
      --arg state "$state" --argjson draft "$draft" --argjson timestamp "$timestamp" '
      {data:{repository:{nameWithOwner:"devantler-tech/platform", isArchived:false,
        defaultBranchRef:{name:"main"}, mergeQueue:$queue,
        pullRequest:{id:"PR_7",number:7,state:$state,isDraft:$draft,headRefOid:$head,
          baseRefName:"main",mergedAt:$timestamp,isInMergeQueue:($entry != null),
          mergeQueueEntry:($entry | if . == null then . else . + {
            enqueuedAt:"2026-12-21T02:00:00Z", enqueuer:{__typename:"Bot",login:"botantler-1"}
          } end)}}}}'
    ;;
  *) exit 99 ;;
esac
STUB
chmod +x "$fixture_dir/gh"

exercise() {
  local scenario="$1" mode="$2" expected_status="$3" expected_result="$4" expected_writes="$5" rc=0 writes
  : >"$fixture_dir/log"
  PATH="$fixture_dir:$PATH" FIXTURE_HEAD="$head" FIXTURE_CASE="$scenario" FIXTURE_LOG="$fixture_dir/log" \
    "$script_dir/enqueue-reviewed-pr.sh" "$mode" devantler-tech/platform 7 "$head" \
    >"$fixture_dir/out" 2>"$fixture_dir/err" || rc=$?
  writes="$(wc -l <"$fixture_dir/log")"
  if [[ "$rc" != "$expected_status" || "$writes" -ne "$expected_writes" ]]; then
    printf 'FAIL %s: exit %s, writes %s\n' "$scenario" "$rc" "$writes" >&2
    cat "$fixture_dir/err" >&2
    return 1
  fi
  if [[ "$rc" == 0 ]]; then
    jq -e --arg status "$expected_result" --arg head "$head" '
      .status == $status and .head_sha == $head and .pull_request == 7 and
      (if $status == "enqueued" or $status == "already_queued" then
        .queue_entry.enqueuer == {__typename:"Bot",login:"botantler-1"} and
        .queue_entry.enqueuedAt == "2026-12-21T02:00:00Z"
      else .queue_entry == null end)
    ' "$fixture_dir/out" >/dev/null
  else
    [[ ! -s "$fixture_dir/out" ]]
    grep -Fq "$expected_result" "$fixture_dir/err"
  fi
  printf 'PASS %s (%s)\n' "$scenario" "$mode"
}

exercise fresh --inspect 0 not_queued 0
exercise fresh --apply 0 enqueued 1
exercise queued --apply 0 already_queued 0
exercise priority --apply 2 'ordinary queue entry' 0
exercise stale --apply 1 'head moved' 0
exercise draft --apply 1 'draft' 0
exercise unreadable --apply 2 'could not read' 0
exercise no_queue --apply 2 'required main queue' 0
exercise rejected --apply 2 'enqueue was not confirmed' 1
exercise invalid_receipt --apply 2 'enqueue was not confirmed' 1
exercise readback_failed --apply 2 'readback failed' 1
exercise lost_receipt --apply 2 'receipt did not match' 1
exercise terminal --apply 0 merged_after_enqueue 1

grep -Fq '.claude/scripts/enqueue-reviewed-pr.sh --apply' "$script_dir/../guides/merge-policy.md"
grep -Fq 'merge-policy.md#ordinary-queue-admission' "$script_dir/../../AGENTS.md"
test_run_completed=1
