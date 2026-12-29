#!/usr/bin/env bash
# agent-results.test.sh — RED/GREEN coverage for agent-results.sh (monorepo#4838).
#
# The cases that matter most are the ones that must not read as proven: a read that failed or was cut
# short, too few results, and a failed change that only a later fix, a Bug or a reopened issue shows.
# A stand-in for gh serves the changes written here, so GitHub is never asked.

# test-inputs: .claude/plugin-consumption/agent-instances.json
# $-names in the filters are jq variables.
# shellcheck disable=SC2016

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="$SCRIPT_DIR/agent-results.sh"
[ -f "$SCRIPT" ] || {
  printf 'FAIL: script not found at %s\n' "$SCRIPT" >&2
  exit 1
}

FIX=$(mktemp -d)
test_run_completed=0
# bash 3.2 can report a set -u abort as exit 0 once an EXIT trap runs, so require completion.
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf "$FIX"
  if [ "${test_run_completed}" != 1 ]; then
    echo "agent-results.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_exit EXIT

# The stand-in finds the asked week in the question and answers with that week's changes, 50 a page.
cat >"$FIX/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
here=${0%/*} from='' to='' after=0 all=false
for word in "$@"; do
  case "$word" in
  q=*)
    [[ "$word" == *'author:app/botantler-1 author:app/botantler-2 head:kagent/'* ]] || exit 1
    range=${word##*created:} from=${range%%..*} to=${range##*..}
    [[ "$word" == *' archived:false '* ]] || all=true
    ;;
  after=*) after=${word#after=} ;;
  esac
done
[ ! -e "$here/down" ] || exit 1
# A question without the filter on archived repositories is the check of an empty week.
if [ "$all" = true ]; then
  [ ! -e "$here/unchecked" ] || exit 1
  jq -nc --argjson count "$(cat "$here/hidden" 2>/dev/null || echo 0)" '{data: {search: {issueCount: $count}}}'
  exit 0
fi
jq -c --arg from "$from" --arg to "$to" --argjson after "$after" --argjson more "$(cat "$here/more" 2>/dev/null || echo 0)" '
  map(select(.createdAt[0:10] >= $from and .createdAt[0:10] <= $to)) |
  {data: {search: {issueCount: (length + $more), pageInfo: {hasNextPage: (length > $after + 50), endCursor: "\($after + 50)"}, nodes: .[$after:$after + 50]}}}
' "$here/changes.json"
GH
chmod +x "$FIX/gh"

# base: the numbers from $from to $to are changes that held up, three hours apart, on the Claude agent's branches.
# Each case then changes some of them with a jq filter. change($n; f) edits one, fix/bug name it.
helpers='
  def later($days): (fromdateiso8601 + $days * 86400) | todate;
  def change($n; f): map(if .number == $n then f else . end);
  def pull($number; $title; $repo; $days): {createdAt: (.mergedAt | later($days)), source: {__typename: "PullRequest", number: $number,
    title: $title, mergedAt: (.mergedAt | later($days)), repository: {name: $repo}}};
  def bug($number; $body; $days): {createdAt: (.mergedAt | later($days)), source: {__typename: "Issue", number: $number, body: $body, createdAt: (.mergedAt | later($days)),
    issueType: {name: "Bug"}, repository: {name: "ksail"}}};
  def named(e): . as $change | .timelineItems.nodes += [$change | e];
  def closes($number; $events; $pulls): .closingIssuesReferences.nodes += [{number: $number, repository: {name: "ksail"},
    closedByPullRequestsReferences: {nodes: $pulls}, timelineItems: {pageInfo: {hasPreviousPage: false}, nodes: $events}}];
  def reopened($days): {__typename: "ReopenedEvent", createdAt: (.mergedAt | later($days))};
  def unmarked: .commits.nodes[0].commit.message = "fix: change";
  def shared_openai: unmarked | .commits.nodes[0].commit.committedDate = "2026-12-21T00:00:00Z";
'
changes() { # <how many> [<filter>]
  rm -f "$FIX/down" "$FIX/more" "$FIX/hidden" "$FIX/unchecked"
  jq -n --argjson count "$1" "$helpers"'
    [range(1; $count + 1) | {number: ., title: "fix: change \(.)", headRefName: "kagent/change-\(.)", state: "MERGED",
      createdAt: (1796083200 + . * 10800 | todate), repository: {name: "ksail"},
      timelineItems: {pageInfo: {hasPreviousPage: false}, nodes: []}, closingIssuesReferences: {pageInfo: {hasNextPage: false}, nodes: []}} |
      .mergedAt = .createdAt | .closedAt = .createdAt |
      .headRefOid = "change-\(.number)" |
      .commits = {totalCount: 1, pageInfo: {hasNextPage: false}, nodes: [{commit: {
        oid: .headRefOid, message: "fix: change\n\nCo-Authored-By: Claude <noreply@anthropic.com>", committedDate: .createdAt,
        parents: {totalCount: 1}, author: {user: {login: "botantler-1[bot]"}},
        signature: {isValid: true, wasSignedByGitHub: true}
      }}]}] | '"${2:-.}" >"$FIX/changes.json"
}

failures=0
# expect <name> <exit> <text that has to be in the output> [<argument> ...]
expect() {
  local name=$1 want=$2 text=$3 got=0 out
  shift 3
  out=$(AGENT_RESULTS_GH="$FIX/gh" bash "$SCRIPT" --since 2026-12-01 --now 2026-12-28T00:00:00Z "$@" 2>&1) || got=$?
  if [ "$got" = "$want" ] && [[ "$out" == *"$text"* ]]; then
    echo "PASS: $name"
  else
    printf 'FAIL: %s: exit %s, wanted %s with "%s"\n%s\n' "$name" "$got" "$want" "$text" "$out"
    failures=$((failures + 1))
  fi
}

changes 60
expect 'the last 30 are judged, over more than one page' 0 'RESULTS claude all PROVEN last=30 accepted=30 failed=0 closed=0 of=60'
expect 'nothing failed' 0 'CHANGES merged=60 failed=0 rate=0 reverted=0 repaired=0 bug=0 reopened=0 too_young=0'

changes 30 'change(1; named(pull(90; "Revert \"fix: change 1\""; "ksail"; 2)))'
expect 'a revert counts' 0 'FAILED claude ksail#1 reverted:90' --list
expect 'the rate is of the merged changes' 0 'CHANGES merged=30 failed=1 rate=3.3 reverted=1'
changes 30 'change(2; named(pull(91; "fix(cli): repair change 2"; "ksail"; 2)))'
expect 'a later fix that names the change counts' 0 'FAILED claude ksail#2 repaired:91' --list
changes 30 'change(3; . as $c | closes(70; [{__typename: "CrossReferencedEvent"} + ($c | pull(92; "fix: the rest of 70"; "ksail"; 1))]; []))'
expect 'a later fix that names the closed issue counts' 0 'FAILED claude ksail#3 repaired:92' --list
changes 30 'change(4; named(bug(93; "Since #4 the command stops."; 3)))'
expect 'a new Bug that names the change counts' 0 'FAILED claude ksail#4 bug:93' --list
changes 30 'change(5; . as $c | closes(71; [$c | reopened(1)]; [{number: 5, mergedAt: $c.mergedAt}, {number: 94, mergedAt: ($c.mergedAt | later(2))}]))'
expect 'an issue that is opened again and needs another change counts' 0 'FAILED claude ksail#5 reopened:71' --list
changes 30 'change(6; named(pull(95; "fix: repair"; "ksail"; 1)) | named(bug(96; "Broken by #6"; 1)))'
expect 'a change with two reasons counts once' 0 'failed=1 rate=3.3 reverted=0 repaired=1 bug=1'

clean='CHANGES merged=30 failed=0'
changes 30 'change(1; named(pull(90; "feat: build on change 1"; "ksail"; 2)))'
expect 'a later feature is no repair' 0 "$clean"
changes 30 'change(1; named(pull(90; "fix(deps): bump a library"; "ksail"; 2)))'
expect 'a dependency update is no repair' 0 "$clean"
changes 30 'change(1; named(pull(90; "fix: repair"; "platform"; 2)))'
expect 'a fix in another repository is no repair' 0 "$clean"
changes 30 'change(1; . as $c | named(pull(90; "fix: something else"; "ksail"; 2) | .createdAt = ($c.mergedAt | later(-1))))'
expect 'a fix that named the change before its merge is no repair' 0 "$clean"
changes 30 'change(1; named(pull(90; "fix: repair"; "ksail"; 8)))'
expect 'a fix after the time is no repair' 0 "$clean"
expect 'the second look sees it' 0 'repaired=1' --window 14
changes 30 'change(1; named(bug(93; "Another fault. See #12."; 3)))'
expect 'a Bug that names it only in a comment does not count' 0 "$clean"
changes 30 'change(1; . as $c | closes(71; [$c | reopened(1)]; [{number: 1, mergedAt: $c.mergedAt}]))'
expect 'an issue that is opened again only to check it does not count' 0 "$clean"

changes 30 'map(if .number <= 6 then named(pull(90; "fix: repair"; "ksail"; 1)) else . end)'
expect 'six of 30 may fail' 0 'RESULTS claude all PROVEN last=30 accepted=24 failed=6'
changes 30 'map(if .number <= 7 then named(pull(90; "fix: repair"; "ksail"; 1)) else . end)'
expect 'seven may not' 1 'RESULTS claude all BELOW last=30 accepted=23 failed=7'
changes 12 'map(if .number <= 7 then named(pull(90; "fix: repair"; "ksail"; 1)) else . end)'
expect 'seven failures are enough to know' 1 'RESULTS claude all BELOW last=12 accepted=5 failed=7'
changes 30 'map(if .number <= 7 then .mergedAt = null | .state = "CLOSED" else . end)'
expect 'a change closed without a merge is not accepted' 1 'accepted=23 failed=0 closed=7'

changes 29
expect 'less than 30 results prove nothing' 2 'RESULTS claude all TOO_FEW last=29 accepted=29'
changes 60 'map(if .number > 30 then shared_openai | .title = "feat: change" else . end)'
expect 'each agent is judged by its own changes' 0 'RESULTS openai all PROVEN last=30 accepted=30 failed=0 closed=0 of=30'
expect 'each kind is judged by its own changes' 0 'RESULTS openai feat PROVEN last=30'
expect 'results from before a new model or level do not count' 2 'RESULTS claude all TOO_FEW last=15' --since 2026-12-03

changes 2 'change(1; unmarked | .headRefName = "kagent/openai/legacy")'
expect 'complete historical provider branches identify unmarked commits' 0 'RESULTS openai all PROVEN last=1' --last 1
changes 2 'change(1; unmarked)'
expect 'an old unmarked shared branch is unknown without an explicit provider' 0 'ATTRIBUTION unknown=1' --last 1
changes 1 'change(1; .headRefName = "kagent/openai/legacy")'
expect 'a signed trailer that conflicts with the historical branch is unknown' 2 'ATTRIBUTION unknown=1'
changes 2 'change(2; .commits.nodes[0] as $original |
  .headRefOid = "repair" | .commits.totalCount = 2 |
  .commits.nodes += [$original | .commit.oid = "repair" |
    .commit.message = "fix: repair" | .commit.committedDate = "2026-12-21T00:00:00Z"])'
expect 'a newer draft with mixed authorship prevents a proven sample' 2 'RESULTS claude all UNKNOWN last=1' --last 1
changes 1 'change(1; .commits.pageInfo.hasNextPage = true)'
expect 'truncated commit provenance is unknown' 2 'ATTRIBUTION unknown=1'
changes 1 'change(1; .commits.nodes[0].commit.signature = null)'
expect 'unsigned provenance is unknown' 2 'ATTRIBUTION unknown=1'
changes 1 'change(1; .headRefOid = "unread-head")'
expect 'commit provenance for a different head is unknown' 2 'ATTRIBUTION unknown=1'

changes 30 'map(.mergedAt = "2026-12-27T00:00:00Z")'
expect 'a change that is too young is not judged' 2 'CHANGES merged=0 failed=0 rate=0 reverted=0 repaired=0 bug=0 reopened=0 too_young=30'
changes 0
expect 'no change at all is never proven' 2 'CHANGES merged=0'

changes 30 && : >"$FIX/down"
expect 'a read that failed is never proven' 2 'UNKNOWN: the changes could not be read'
changes 30 && echo 1 >"$FIX/more"
expect 'a search that leaves some out is never proven' 2 'UNKNOWN: the search did not give every change it counted'
changes 30 && echo 1 >"$FIX/hidden"
expect 'an empty week that is not empty is never proven' 2 'UNKNOWN: a week looks empty but is not'
changes 30 && : >"$FIX/unchecked"
expect 'an empty week that could not be checked is never proven' 2 'UNKNOWN: an empty week could not be checked'
changes 30 'change(1; .timelineItems.pageInfo.hasPreviousPage = true)'
expect 'a change with more history than was read is never proven' 2 'UNKNOWN: a change is named by more than GitHub shows at once'
expect 'an unknown argument is refused' 2 'unknown argument' --lane
expect 'a missing value is refused' 2 'needs a value' --since
expect 'a window that is no number is refused' 2 'the window is not' --window week

test_run_completed=1
[ "$failures" = 0 ] || exit 1
echo 'agent-results.test.sh: all cases passed'
