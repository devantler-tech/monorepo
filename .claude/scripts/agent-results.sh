#!/usr/bin/env bash
# agent-results.sh — say how many of the kagent agents' changes held up after the merge, read-only.
#
# WHY THIS EXISTS (monorepo#4838, monorepo#5831, devantler-tech/kturbine#36)
#   A model and a reasoning level are chosen by what our own merged work shows. Reverts alone hide
#   most of it: we squash and repair forward, so a change that failed is named by a later fix, by a
#   new Bug, or its issue is opened again.
#
# WHAT COUNTS
#   A change is finished once --window days have passed since it was merged or closed. It is accepted
#   when it was merged and none of these happened within that time, in the same repository:
#     reverted  a merged pull request whose title starts with "revert" names it
#     repaired  a merged pull request whose title starts with "fix" names it or an issue it closed
#     bug       a new issue of type Bug names it in its text
#     reopened  an issue it closed was opened again, and another pull request closed that issue later
#   Dependency updates are no repairs. A change closed without a merge is finished and not accepted.
#
#   The failures are an upper bound: a later fix can name a change that did nothing wrong. Checked by
#   hand on 28 December 2026: about a third of the flagged changes had really failed, and one of ten
#   unflagged ones may have. So an agent that passes has passed, and one that does not needs a look
#   at the changes --list names.
#
# USAGE
#   agent-results.sh [--since YYYY-MM-DD] [--window DAYS] [--last N] [--list] [--now YYYY-MM-DDTHH:MM:SSZ]
#
#   --since   only changes opened from this date on; default 45 days ago. Give the date of an
#             agent's last change of model or level: older results say nothing about the new one.
#   --window  days a change has to hold; default 7, and 30 for the second look
#   --last    how many of the latest finished changes are judged; default 30
#   --list    also name the changes that failed, and what names them
#   --now     the time to judge at, for tests
#
# OUTPUT (stdout). Counts, repositories and numbers only: titles and texts are not ours to pass on.
#   RESULTS <agent> <kind> <verdict> last=<n> accepted=<n> failed=<n> closed=<n> of=<all finished>
#   CHANGES merged=<n> failed=<n> rate=<percent> reverted=<n> repaired=<n> bug=<n> reopened=<n> too_young=<n>
#   ATTRIBUTION unknown=<n> finished changes without a single proven lane
#   FAILED <agent> <repository>#<number> <reason>:<number>
#   agent is claude or openai, by the commits, or unknown in FAILED. kind is all, or
#   feat, fix, docs or other, by the title. One change can have several reasons and counts once.
#
#   PROVEN   four of five of the last N were accepted
#   BELOW    that can no longer be reached
#   TOO_FEW  fewer than N are finished, and it still can be
#   UNKNOWN  a change with unknown attribution could enter the last N
#
# EXIT CODES
#   0  every agent with a finished change is PROVEN over all kinds
#   1  one is BELOW
#   2  one is TOO_FEW or UNKNOWN and none is BELOW, a read failed or was cut short, or a usage error.
#      Never read 2 as proven.
set -euo pipefail

prog='agent-results'
fail() {
  printf '%s: UNKNOWN: %s\n' "$prog" "$1" >&2
  exit 2
}

org='devantler-tech' since='' window=7 last=30 list=false now=''
gh="${AGENT_RESULTS_GH:-gh}"
instances="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../plugin-consumption/agent-instances.json"
instances="${AGENT_INSTANCES_FILE:-$instances}"

while [ $# -gt 0 ]; do
  case "$1" in
  --list)
    list=true
    shift
    continue
    ;;
  -h | --help)
    sed -n '2,/^set -euo/p' "$0" | sed '$d'
    exit 0
    ;;
  --since | --window | --last | --now) [ $# -ge 2 ] || fail "$1 needs a value" ;;
  *) fail 'unknown argument' ;;
  esac
  case "$1" in
  --since) since=$2 ;;
  --window) window=$2 ;;
  --last) last=$2 ;;
  --now) now=$2 ;;
  esac
  shift 2
done
[[ "$window" =~ ^[1-9][0-9]?$ ]] || fail 'the window is not 1 to 99 days'
[[ "$last" =~ ^[1-9][0-9]?$ ]] || fail 'the number of changes is not 1 to 99'
now=${now:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
[[ "$now" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || fail 'the time is not YYYY-MM-DDTHH:MM:SSZ'
since=${since:-$(jq -rn --arg now "$now" '$now | fromdateiso8601 - 45 * 86400 | todate[0:10]')}
[[ "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || fail 'the date is not YYYY-MM-DD'

# What names a change comes with it. GitHub finds at most 1000 changes for one question, so each
# question asks for one week.
# shellcheck disable=SC2016 # $-names are GraphQL variables.
query='query($q:String!,$after:String){search(query:$q,type:ISSUE,first:50,after:$after){issueCount pageInfo{hasNextPage endCursor}
nodes{... on PullRequest{number title headRefName state createdAt mergedAt closedAt repository{name}
headRefOid commits(first:20){totalCount pageInfo{hasNextPage} nodes{commit{oid message committedDate
parents(first:2){totalCount} author{user{login}} signature{isValid wasSignedByGitHub}}}}
timelineItems(last:50,itemTypes:[CROSS_REFERENCED_EVENT]){pageInfo{hasPreviousPage} nodes{... on CrossReferencedEvent{createdAt source{__typename
... on PullRequest{number title mergedAt repository{name}} ... on Issue{number body createdAt issueType{name} repository{name}}}}}}
closingIssuesReferences(first:10){pageInfo{hasNextPage} nodes{number repository{name}
closedByPullRequestsReferences(last:20){nodes{number mergedAt}}
timelineItems(last:50,itemTypes:[REOPENED_EVENT,CROSS_REFERENCED_EVENT]){pageInfo{hasPreviousPage} nodes{__typename
... on ReopenedEvent{createdAt} ... on CrossReferencedEvent{createdAt source{__typename ... on PullRequest{number title mergedAt repository{name}}}}}}}}}}}}'

changes=$(mktemp "${TMPDIR:-/tmp}/agent-results.XXXXXX") || fail 'no temporary file'
finished=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -f -- "$changes"
  if [ "$finished" != 1 ] && [ "$status" = 0 ]; then
    echo "$prog: UNKNOWN: aborted before finishing" >&2
    status=2
  fi
  exit "$status"
}
trap on_exit EXIT

authors=$(jq -er '.instances[] | select(.namespace == "kagent") |
  [.authors.search, (.furtherAuthors // [])[].search] | map("author:" + .) | join(" ")' "$instances" 2>/dev/null) ||
  fail 'the instance registry names no kagent author'
commit_authors=$(jq -cer '.instances[] | select(.namespace == "kagent") |
  [.authors.rest, (.furtherAuthors // [])[].rest] | select(length > 0 and all(.[]; type == "string" and length > 0))' "$instances" 2>/dev/null) ||
  fail 'the instance registry names no kagent commit author'

week=$since
while [[ "$week" < "${now:0:10}" || "$week" == "${now:0:10}" ]]; do
  end=$(jq -rn --arg day "$week" '$day + "T00:00:00Z" | fromdateiso8601 + 6 * 86400 | todate[0:10]')
  after='' got=0
  while :; do
    # shellcheck disable=SC2016
    page=$("$gh" api graphql -f query="$query" -f q="org:$org is:pr archived:false $authors head:kagent/ created:$week..$end" \
      ${after:+-f after="$after"} 2>/dev/null) || fail 'the changes could not be read'
    jq -ce '.data.search | select(has("nodes")) | .nodes[]? // empty' <<<"$page" >>"$changes" ||
      [ "$(jq -r '.data.search.nodes | length' <<<"$page" 2>/dev/null)" = 0 ] || fail 'the changes came in another form'
    got=$((got + $(jq '.data.search.nodes | length' <<<"$page")))
    [ "$(jq -r '.data.search.pageInfo.hasNextPage' <<<"$page")" = true ] || break
    after=$(jq -r '.data.search.pageInfo.endCursor' <<<"$page")
  done
  [ "$got" = "$(jq -r '.data.search.issueCount' <<<"$page")" ] || fail 'the search did not give every change it counted'
  # The filter on archived repositories can hide changes, so a week without any is asked again without it.
  if [ "$got" = 0 ]; then
    # shellcheck disable=SC2016
    page=$("$gh" api graphql -f query='query($q:String!){search(query:$q,type:ISSUE,first:1){issueCount}}' \
      -f q="org:$org is:pr $authors head:kagent/ created:$week..$end" 2>/dev/null) || fail 'an empty week could not be checked'
    [ "$(jq -r '.data.search.issueCount' <<<"$page" 2>/dev/null)" = 0 ] || fail 'a week looks empty but is not'
  fi
  week=$(jq -rn --arg day "$end" '$day + "T00:00:00Z" | fromdateiso8601 + 86400 | todate[0:10]')
done

result=$(jq -rs --arg now "$now" --argjson window "$window" --argjson last "$last" --argjson list "$list" --argjson commit_authors "$commit_authors" '
  def at: fromdateiso8601;
  def is($word): test("^" + $word + "\\b"; "i") and (test("^fix\\(deps"; "i") | not);
  def names($n): (. // "") | test("(#|/pull/)\($n)(?![0-9])");
  # Review lanes defined the shared-branch trailer rule when #5514 merged. Earlier
  # unmarked commits need an explicit historical provider branch.
  def trailer_rule_from: "2026-12-20T19:17:20Z";
  def commit_lane($legacy):
    .author.user.login as $author |
    if ($commit_authors | index($author)) == null or .signature.isValid != true
       or .signature.wasSignedByGitHub != true or (.message | type) != "string"
    then "unknown"
    elif (.message | gsub("\r\n"; "\n") | sub("[[:space:]]+$"; "") | split("\n\n")
          | if length < 2 then false else last | test("(^|\n)Co-Authored-By:[ \t]+Claude([ \t]|<|$)"; "i") end)
    then "claude"
    elif $legacy != null then $legacy
    elif (.committedDate | type) == "string" and .committedDate >= trailer_rule_from then "openai"
    else "unknown" end;
  def provider:
    .headRefOid as $head |
    ([.headRefName | capture("^kagent/(?<lane>claude|openai)/")? | .lane] | first) as $legacy |
    .commits as $history |
    if $history.pageInfo.hasNextPage != false or ($history.nodes | type) != "array"
       or ($history.nodes | length) != $history.totalCount or ($head | type) != "string"
       or (any($history.nodes[]; .commit.oid == $head) | not)
       or any($history.nodes[]; (.commit.parents.totalCount | type) != "number")
    then "unknown"
    else [$history.nodes[].commit | select(.parents.totalCount < 2) | commit_lane($legacy)] | unique |
      if length == 1 and ($legacy == null or .[0] == $legacy) then .[0] else "unknown" end
    end;
  ($now | at) as $today |
  map(select(.headRefName | startswith("kagent/"))) | unique_by([.repository.name, .number]) |
  map(. as $change | .repository.name as $repo | ((.mergedAt // .closedAt) as $t | if $t then ($t | at) else null end) as $done |
    def soon: . != null and at > $done and at <= $done + $window * 86400;
    # A repair names the change after its merge. One that named it before only builds on it.
    def later: .__typename == "PullRequest" and .repository.name == $repo and (.at | soon) and (.mergedAt | soon);
    def sources: .timelineItems.nodes[] | select(.source? != null) | .source + {at: .createdAt};
    [.closingIssuesReferences.nodes[] | select(.repository.name == $repo)] as $issues |
    [sources] as $named | [$named[], ($issues[] | sources) | select(later)] as $fixes |
    {
      name: "\($repo)#\(.number)",
      agent: provider,
      kind: ([.title | scan("^(feat|fix|docs)\\b")[0]] | first // "other"),
      done: $done, merged: (.mergedAt != null), old: ($done != null and $done + $window * 86400 <= $today),
      whole: (([.timelineItems, $issues[].timelineItems] | all(.[]; .pageInfo.hasPreviousPage | not)) and (.closingIssuesReferences.pageInfo.hasNextPage | not)),
      why: (if .mergedAt == null then [] else [
        ($fixes[] | select(.title | is("revert")) | "reverted:\(.number)"),
        ($fixes[] | select(.title | is("fix")) | "repaired:\(.number)"),
        ($named[] | select(.__typename == "Issue" and .repository.name == $repo and .issueType.name == "Bug" and (.createdAt | soon) and
          (.body | names($change.number))) | "bug:\(.number)"),
        ($issues[] | . as $issue | [.timelineItems.nodes[] | select(.__typename == "ReopenedEvent" and (.createdAt | soon)) | .createdAt | at] |
          select(length > 0) | min as $again |
          select(any($issue.closedByPullRequestsReferences.nodes[]; .number != $change.number and .mergedAt != null and (.mergedAt | at) > $again)) |
          "reopened:\($issue.number)")
      ] | unique end)
    }) |
  if any(.[]; .old and (.whole | not)) then "CUT" else
    (map(select(.done != null and (.old | not))) | length) as $young | map(select(.old)) as $all |
    ($all | map(select(.agent == "unknown"))) as $unattributed |
    def share($possible): ($last * 4 / 5 | ceil) as $need |
      (sort_by(.done) | .[-$last:]) as $some | ($some | map(select(.merged and .why == [])) | length) as $accepted |
      (if any($possible[]; ($some | length) < $last or .done >= $some[0].done) then "UNKNOWN"
        elif $accepted >= $need and ($some | length) == $last then "PROVEN"
        elif ($some | length) - $accepted > $last - $need then "BELOW" else "TOO_FEW" end) +
      " last=\($some | length) accepted=\($accepted) failed=\($some | map(select(.why != [])) | length) closed=\($some | map(select(.merged | not)) | length) of=\(length)";
    ($all | map(select(.agent != "unknown")) | group_by(.agent)[] | .[0].agent as $agent |
      "RESULTS \($agent) all \(share($unattributed))",
      (group_by(.kind)[] | .[0].kind as $kind |
        ($unattributed | map(select(.kind == $kind))) as $possible | "RESULTS \($agent) \($kind) \(share($possible))")),
    "ATTRIBUTION unknown=\($unattributed | length)",
    ($all | map(select(.merged)) | (map(select(.why != [])) | length) as $failed |
      def of($reason): map(select(any(.why[]; startswith($reason + ":")))) | length;
      "CHANGES merged=\(length) failed=\($failed) rate=\(if length > 0 then $failed * 1000 / length | round / 10 else 0 end) " +
      "reverted=\(of("reverted")) repaired=\(of("repaired")) bug=\(of("bug")) reopened=\(of("reopened")) too_young=\($young)"),
    (if $list then $all | sort_by(.done)[] | select(.why != []) | "FAILED \(.agent) \(.name) \(.why | join(" "))" else empty end)
  end' "$changes") || fail 'the changes could not be judged'
[ "$result" != CUT ] || fail 'a change is named by more than GitHub shows at once'
printf '%s\n' "$result"
finished=1

verdicts=$(sed -n 's/^RESULTS [a-z]* all \([A-Z_]*\) .*/\1/p' <<<"$result")
case " ${verdicts//$'\n'/ } " in
*' BELOW '*) exit 1 ;;
'  ' | *' TOO_FEW '* | *' UNKNOWN '*) exit 2 ;;
esac
