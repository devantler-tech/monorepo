#!/usr/bin/env bash
# ready-next.sh — list the Ready issues a run can start now, in the order the work selection guide
# gives: business work first, then native Priority, then age.
#
# WHY THIS EXISTS
#   Taking new work meant building the evidence file for the reviewed selector by hand, so runs ended
#   with Ready work nobody had looked at. This makes "what is next?" one read-only command
#   (monorepo#5725).
#
# WHAT IT LISTS
#   Open issues in Ready on the 🌊 Project Board (org project 5), without epics and archived
#   repositories. It leaves out what can't be started: an open native blocker or the `blocked` label,
#   an open maintainer ask, an open pull request that closes it, an `agent-claim/<issue>` ref, or a
#   delivered experiment (its `**Delivered on:**` line) whose `**Measure on:**` date has not come. The
#   first line counts those, and the startable growth and business issues: the guide asks for three,
#   one of them growth.
#
#   One line per issue: `<kind> <priority> <repo>#<number> <created>`. The kind is
#     growth    below monorepo#4720 (being found and trusted)
#     business  below monorepo#3934 or monorepo#3896 (selling and delivering), or a Feature, a Bug or
#               an issue without a type in business-site
#     other     everything else
#   Growth and business count the same. Titles aren't printed, because they are untrusted input.
#   Client requests live in the portal, not on the board: portal-view.sh shows them.
#
#   This is a list of candidates. It grants no ownership, trust or clearance: read the issue and take
#   the claim before the first change.
#
# EXIT CODES
#   0  the whole Ready column was read; the list may be empty
#   2  UNKNOWN: usage error, failed or malformed read, or a card this credential can't read. Lines
#      that could be read are still printed. Never read exit 2 as "nothing to start".
#
# USAGE
#   bash .claude/scripts/ready-next.sh [--limit N]     N defaults to 10; 0 prints every line
#
# TEST SEAM
#   READY_NEXT_FIXTURE  file: {"board": N, "options": ["<Status>", ...], "total": N,
#                       "items": [<item node>, ...], "claims": ["<repo>#<number>", ...]}, an item
#                       node having the GraphQL shape this script queries. "board" counts the
#                       unfiltered board. When set, gh is never invoked.
#   READY_NEXT_TODAY    the UTC date to compare measurement dates with
set -euo pipefail

LIMIT=10

unknown() {
  echo "ready-next: UNKNOWN — $1" >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
  --limit)
    [ $# -ge 2 ] || unknown "--limit needs a number"
    case "$2" in '' | *[!0-9]*) unknown "--limit needs a number" ;; esac
    [ "${#2}" -le 4 ] || unknown "--limit is too large"
    LIMIT=$((10#$2))
    shift 2
    ;;
  -h | --help)
    sed -n '2,42p' "$0"
    exit 0
    ;;
  *) unknown "unknown argument (value not echoed)" ;;
  esac
done

command -v jq >/dev/null 2>&1 || unknown "jq is not installed"

# The Ready status, found by its words: its emoji may change, and a filter on a name the board does
# not have returns zero items without an error. "Ready to Merge" is another column.
# shellcheck disable=SC2016 # a jq program, meant literally
ready_name='[.options[]? | select(test("(^| )Ready$"))] | if length == 1 then .[0] else error("no single Ready status") end'

if [ -n "${READY_NEXT_FIXTURE:-}" ]; then
  data=$(cat "$READY_NEXT_FIXTURE" 2>/dev/null) || unknown "fixture unreadable"
  printf '%s' "$data" | jq -e "$ready_name" >/dev/null 2>&1 || unknown "the board has no single Ready status"
else
  command -v gh >/dev/null 2>&1 || unknown "gh is not installed"
  meta=$(gh api graphql -f query='query{organization(login:"devantler-tech"){projectV2(number:5){
      items{totalCount} status:field(name:"Status"){... on ProjectV2SingleSelectField{options{name}}}}}}' \
    --jq '.data.organization.projectV2 | {board: .items.totalCount, options: [.status.options[]?.name]}') || unknown "board control read failed"
  status=$(printf '%s' "$meta" | jq -r "$ready_name" 2>/dev/null) || unknown "the board has no single Ready status"
  # `--paginate` advances only with a variable named exactly `$endCursor`.
  # shellcheck disable=SC2016
  pages=$(gh api graphql --paginate -f q="status:\"${status}\" is:open is:issue -type:Epic" -f query='
    query($q:String!, $endCursor:String){organization(login:"devantler-tech"){projectV2(number:5){
      items(first:100, after:$endCursor, query:$q){
        totalCount pageInfo{hasNextPage endCursor}
        nodes{isArchived content{... on Issue{number createdAt repository{name isArchived} issueType{name}
          issueDependenciesSummary{blockedBy} labels(first:100){nodes{name}} body
          closedByPullRequestsReferences(first:1, includeClosedPrs:false){totalCount}
          issueFieldValues(first:20){nodes{... on IssueFieldSingleSelectValue{name
            field{... on IssueFieldSingleSelect{name}}}}}
          parent{number repository{name} parent{number repository{name} parent{number repository{name}
            parent{number repository{name} parent{number repository{name}
              parent{number repository{name}}}}}}}}}}}}}}' \
    --jq '.data.organization.projectV2.items') || unknown "Ready item read failed"
  data=$(printf '%s\n' "$pages" | jq -s --argjson m "$meta" '
    if length == 0 or any(.[]; (.nodes | type) != "array") then error("a page is missing") else . end
    | $m + {total: .[0].totalCount, items: [.[].nodes[]], claims: []}') ||
    unknown "Ready pages are missing or did not parse"

  # Claims, in one read: a ref per candidate. A repository that can't be read counts as unreadable
  # further down, because its cards can't be read either.
  query=$(printf '%s' "$data" | jq -r '
    [.items[].content | select((.number | type) == "number" and (.repository.name | type) == "string")
     | select(.repository.name | test("^[A-Za-z0-9._-]+$"))
     | "\(.repository.name)#\(.number)"] | unique
    | to_entries | map(.value as $v | ($v | split("#")) as $p
        | "c\(.key):repository(owner:\"devantler-tech\",name:\"\($p[0])\"){name ref(qualifiedName:\"refs/heads/agent-claim/\($p[1])\"){name}}")
    | if length == 0 then "" else "query{" + join(" ") + "}" end') || unknown "could not build the claim read"
  if [ -n "$query" ]; then
    claims=$(gh api graphql -f query="$query" --jq '
      [.data[] | select(.ref != null) | "\(.name)#\(.ref.name | sub("^.*/"; ""))"]') || unknown "claim read failed"
    data=$(printf '%s' "$data" | jq --argjson c "$claims" '.claims = $c') || unknown "claims did not parse"
  fi
fi

today=${READY_NEXT_TODAY:-$(date -u +%F)}
result=$(printf '%s' "$data" | jq --arg today "$today" '
  def id: "\(.repository.name)#\(.number)";
  def readable: (.number | type) == "number" and (.repository.name | type) == "string"
    and (.repository.isArchived | type) == "boolean" and (.issueDependenciesSummary.blockedBy | type) == "number" and (.labels.nodes | type) == "array"
    and (.closedByPullRequestsReferences.totalCount | type) == "number" and (.body | type) == "string";
  # Only the date is taken from the body, which is untrusted input.
  def dated($l): [.body | scan("(?m)^\\*\\*" + $l + ":\\*\\* *([0-9]{4}-[0-9]{2}-[0-9]{2})") | .[0]][0] // "";
  def above: [.parent | recurse(.parent; . != null) | select(. != null) | id];
  def kind: above as $a
    | if ($a | index("monorepo#4720")) then "growth"
      elif ($a | index("monorepo#3934")) or ($a | index("monorepo#3896"))
        or (.repository.name == "business-site" and ((.issueType.name // "Feature") | IN("Feature", "Bug")))
      then "business" else "other" end;
  def priority: [.issueFieldValues.nodes[]? | select(.field.name? == "Priority") | .name][0] // "-";
  # An empty column only counts when the unfiltered board is not empty.
  if (.board | type) != "number" or .board == 0 or .board < .total then error("the unfiltered board was not read") else . end
  | if (.total | type) != "number" or (.items | type) != "array" or (.claims | type) != "array"
    or (.items | length) != .total then error("not the expected shape") else . end
  | .claims as $claims
  | [.items[] | select(.isArchived != true) | .content // {} | select(.repository.isArchived? != true)] as $cards
  | [$cards[] | select(readable)] as $ok
  | [$ok[] | . + {why: (
        if .issueDependenciesSummary.blockedBy > 0 or any(.labels.nodes[]; .name == "blocked" or .name == "maintainer-ask")
        then "blocked"
        elif .closedByPullRequestsReferences.totalCount > 0 then "pr"
        elif (id as $i | $claims | index($i)) then "claimed"
        elif dated("Measure on") > $today and (dated("Delivered on") | . != "" and . <= $today) then "measuring"
        else "" end)}] as $all
  | {unreadable: (($cards | length) - ($ok | length)), ready: ($cards | length),
     blocked: ([$all[] | select(.why == "blocked")] | length),
     pr: ([$all[] | select(.why == "pr")] | length),
     claimed: ([$all[] | select(.why == "claimed")] | length),
     measuring: ([$all[] | select(.why == "measuring")] | length),
     lines: ([$all[] | select(.why == "") | {k: kind, p: priority, i: id, c: (.createdAt // "" | .[0:10])}]
       | sort_by([(if .k == "other" then 1 else 0 end),
                  ({"Urgent": 0, "High": 1, "Medium": 2, "Low": 3}[.p] // 4), .c, .i])
       | map("\(.k) \(.p) \(.i) \(.c)"))}' 2>/dev/null) || unknown "the board read is not the expected shape"

printf '%s' "$result" | jq -r --argjson n "$LIMIT" '
  "ready-next: ready=\(.ready) startable=\(.lines | length) growth=\([.lines[] | select(startswith("growth "))] | length) business=\([.lines[] | select(startswith("business "))] | length) blocked=\(.blocked) has-pull-request=\(.pr) claimed=\(.claimed) measuring=\(.measuring) unreadable=\(.unreadable)",
  (if $n == 0 then .lines[] else .lines[:$n][] end)'

[ "$(printf '%s' "$result" | jq '.unreadable')" = 0 ] || unknown "some Ready cards could not be read"
