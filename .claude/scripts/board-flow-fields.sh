#!/usr/bin/env bash
# board-flow-fields.sh — report 🏃🏻‍♂️ In Progress cards on the 🌊 Project Board (org project 5)
# whose flow dates are missing or stale (monorepo#4992).
#
# WHY THIS EXISTS
#   The board guide (.claude/guides/issues-and-board.md, "Flow fields and WIP capacity") says First
#   started records actual first work and Blocked since records the first blocked observation. On
#   2026-11-12, 37 of 46 In Progress cards had no First started and 10 of the 11 cards with an open
#   blocker had no Blocked since, so no run could tell how long started work had been running or
#   waiting. Nothing reported the gap, so it grew silently. This check makes it visible.
#   With --ready it answers another question about the same board: what can start now (monorepo#5725).
#
# WHAT IT CHECKS (In Progress issue cards only; no titles or bodies are printed)
#   missing-first-started   the card has no First started value
#   missing-blocked-since   the issue is blocked and has no Blocked since value
#   stale-blocked-since     the issue is not blocked but Blocked since is still set
#   An issue is blocked when it has an open native blocking dependency OR the `blocked` label, which
#   the board guide reserves for upstream, outcome and authority blockers a dependency cannot express.
#
# WHAT --ready LISTS (no titles are printed, because they are untrusted input)
#   Open Ready issues, without epics and archived repositories. It leaves out what can't be started:
#   an open native blocker or the `blocked` label, an open maintainer ask, an open pull request that
#   closes it or says "Part of" it, a claim younger than two hours, or a delivered experiment whose
#   measurement date has not come (kata-measure-date.sh decides). Issues of the dependency bots are
#   not listed at all. The first line counts what is left out, the startable growth and business
#   issues, and the half-done ones. Half-done issues come next, all of them whatever --limit says:
#     continue <priority> <repo>#<number>
#   They are the In Progress issues, without epics, whose merged pull request says "Part of" them while no
#   open one names them that way or closes them. Every sub-issue is closed, and nothing blocks or claims
#   them. A run finishes these before it starts a new one (monorepo#5794). Then one line per startable issue:
#     <kind> <priority> <repo>#<number> effort=<native Effort> ready-since=<date>
#   with `-` for a value nobody set, and ` mentioned-by=<repo>#<number>` when an open pull request names
#   the issue in another way: read that pull request before the claim. The kind is
#     growth    below monorepo#4720 (being found and trusted)
#     business  below monorepo#3934 or monorepo#3896 (selling and delivering), or a Feature, a Bug or
#               an issue without a type in business-site
#     other     everything else
#     refine    startable once it has a native Priority; listed last and not counted as startable
#   Growth and business count the same. The order is kind, Priority, then waiting time. It can't judge
#   the effect on profit, so the first line is not a decision: the work selection guide says how to
#   choose within a group. The list grants no ownership or trust, so read the issue and take the claim
#   before the first change. Client requests live in the portal, not on the board: portal-view.sh
#   shows them.
#   A last line `without a column: <repo>#<number> ...` names open issues that are on the board with no
#   Status, so that no list shows them. GitHub adds sub-issues that way. It is missing when there are none.
#   When GitHub holds some back (it hands out 100 at a time), it says `without a column, 100 of <total> read: ...`.
#
# EXIT CODES
#   0  every In Progress card has the fields it needs; with --ready, the whole column was read, and the
#      list may be empty
#   1  at least one finding (one line each: `<kind> <repo>#<number>`)
#   2  UNKNOWN: usage error, failed or malformed read, or the board cannot be shown to be read. The
#      exact Status option must exist (a misspelt status filter returns zero items silently), and
#      the unfiltered board must be non-empty. Never read exit 2 as "all filled" or "nothing to start".
#
# USAGE
#   board-flow-fields.sh [--summary]
#     --summary  print only the counts line, not each finding
#   board-flow-fields.sh --ready [--limit N]
#     --limit    how many issues to list: 10 by default, 0 for all
#
# TEST SEAM
#   BOARD_FLOW_FIXTURE  file: {"total": N, "options": ["<Status>", ...], "items": [<item node>, ...]}
#                       where an item node has the GraphQL shape this script queries
#                       ({isArchived, fs:{date}|null, bs:{date}|null, content:{number, repository:{name},
#                       issueDependenciesSummary:{blockedBy}, labels:{totalCount, nodes:[{name}]}}}).
#                       When set, gh is never invoked.
#   BOARD_READY_FIXTURE the same for --ready: {"board": N, "options": [...], "total": N, "items": [...],
#                       "claims": [{"id": "<repo>#<number>", "at": "<UTC time>"}, ...],
#                       "pulls": [{"number", "body", "repository": {"name"}}, ...], "loose": {"totalCount": N, "nodes": [...]}}.
#                       "board" counts the unfiltered board, "loose" are the cards without a Status, and
#                       "progress" {"total": N, "items": [...]} are the In Progress cards.
#   BOARD_READY_NOW     the UTC time --ready compares claims and measurement dates with
set -euo pipefail

unknown() {
  echo "board-flow-fields: UNKNOWN — $1" >&2
  exit 2
}

STATUS='🏃🏻‍♂️ In Progress'
SUMMARY=0
READY=0
LIMIT=
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

while [ $# -gt 0 ]; do
  case "$1" in
  --summary)
    SUMMARY=1
    shift
    ;;
  --ready)
    READY=1
    shift
    ;;
  --limit)
    LIMIT=${2:-}
    case "$LIMIT" in '' | *[!0-9]* | ?????*) unknown "--limit needs a number below 10000" ;; esac
    LIMIT=$((10#$LIMIT))
    shift 2
    ;;
  -h | --help)
    sed -n '2,73p' "$0"
    exit 0
    ;;
  *)
    echo "board-flow-fields: unknown argument (value not echoed)" >&2
    exit 2
    ;;
  esac
done
[ "$READY" -eq 1 ] || [ -z "$LIMIT" ] || unknown "--limit belongs to --ready"
[ "$READY" -eq 0 ] || [ "$SUMMARY" -eq 0 ] || unknown "--summary does not belong to --ready"

command -v jq >/dev/null 2>&1 || unknown "jq is not installed"

# --ready: what can start now.
ready_list() {
  # The Ready status, found by its words: its emoji may change, and a filter on a name the board does
  # not have returns zero items without an error. "Ready to Merge" is another column.
  # shellcheck disable=SC2016 # a jq program, meant literally
  ready_name='[.options[]? | select(test("(^| )Ready$"))] | if length == 1 then .[0] else error("no single Ready status") end'
  progress_name=${ready_name//Ready/In Progress}

  if [ -n "${BOARD_READY_FIXTURE:-}" ]; then
    data=$(cat "$BOARD_READY_FIXTURE" 2>/dev/null) || unknown "fixture unreadable"
    printf '%s' "$data" | jq -e "$ready_name" >/dev/null 2>&1 || unknown "the board has no single Ready status"
    printf '%s' "$data" | jq -e "$progress_name" >/dev/null 2>&1 || unknown "the board has no single In Progress status"
  else
    command -v gh >/dev/null 2>&1 || unknown "gh is not installed"
    meta=$(gh api graphql -f query='query{organization(login:"devantler-tech"){projectV2(number:5){
        items{totalCount} status:field(name:"Status"){... on ProjectV2SingleSelectField{options{name}}}
        loose:items(first:100, query:"no:status is:open is:issue"){totalCount nodes{isArchived content{... on Issue{number
          repository{name isArchived} author{__typename login}}}}}}}}' \
      --jq '.data.organization.projectV2 | {board: .items.totalCount, options: [.status.options[]?.name], loose: .loose}') || unknown "board control read failed"
    status=$(printf '%s' "$meta" | jq -r "$ready_name" 2>/dev/null) || unknown "the board has no single Ready status"
    in_progress=$(printf '%s' "$meta" | jq -r "$progress_name" 2>/dev/null) || unknown "the board has no single In Progress status"
    # The board nests eight levels. A ninth parent shows that the chain was not read to its end.
    parents="parent{number repository{name}}"
    for _ in 1 2 3 4 5 6 7 8; do parents="parent{number repository{name} $parents}"; done
    # `--paginate` advances only with a variable named exactly `$endCursor`.
    # shellcheck disable=SC2016
    pages=$(gh api graphql --paginate -f q="status:\"${status}\" is:open is:issue -type:Epic" -f query='
      query($q:String!, $endCursor:String){organization(login:"devantler-tech"){projectV2(number:5){
        items(first:100, after:$endCursor, query:$q){
          totalCount pageInfo{hasNextPage endCursor}
          nodes{isArchived rs:fieldValueByName(name:"Ready since"){... on ProjectV2ItemFieldDateValue{date}}
            content{... on Issue{number createdAt author{__typename login} repository{name isArchived} issueType{name}
            subIssuesSummary{total completed}
            issueDependenciesSummary{blockedBy} labels(first:100){totalCount nodes{name}} body
            closedByPullRequestsReferences(first:1, includeClosedPrs:false){totalCount}
            issueFieldValues(first:100){totalCount nodes{... on IssueFieldSingleSelectValue{name
              field{... on IssueFieldSingleSelect{name}}}}}
            '"$parents"'}}}}}}}' \
      --jq '.data.organization.projectV2.items') || unknown "Ready item read failed"
    data=$(printf '%s\n' "$pages" | jq -s --argjson m "$meta" '
      if length == 0 or any(.[]; (.nodes | type) != "array") then error("a page is missing") else . end
      | $m + {total: .[0].totalCount, items: [.[].nodes[]], claims: [], pulls: []}') ||
      unknown "Ready pages are missing or did not parse"

    # The started issues, with the pull requests that name them. The open ones are read in full below.
    # shellcheck disable=SC2016
    progress=$(gh api graphql --paginate -f q="status:\"${in_progress}\" is:open is:issue -type:Epic" -f query='
      query($q:String!, $endCursor:String){organization(login:"devantler-tech"){projectV2(number:5){
        items(first:50, after:$endCursor, query:$q){
          totalCount pageInfo{hasNextPage endCursor}
          nodes{isArchived content{... on Issue{number createdAt author{__typename login} repository{name isArchived}
            subIssuesSummary{total completed} issueDependenciesSummary{blockedBy} labels(first:100){totalCount nodes{name}}
            closedByPullRequestsReferences(first:1, includeClosedPrs:false){totalCount}
            issueFieldValues(first:100){totalCount nodes{... on IssueFieldSingleSelectValue{name
              field{... on IssueFieldSingleSelect{name}}}}}
            timelineItems(last:100, itemTypes:[CROSS_REFERENCED_EVENT]){filteredCount nodes{... on CrossReferencedEvent{
              source{... on PullRequest{state body repository{name}}}}}}}}}}}}}' \
      --jq '.data.organization.projectV2.items | (.nodes[].content.timelineItems.nodes[]? | select(.source.state? != "MERGED")) = {}') || unknown "In Progress item read failed"
    data=$(printf '%s\n%s\n' "$data" "$progress" | jq -s '
      .[0] as $d | .[1:] | if length == 0 or any(.[]; (.nodes | type) != "array") then error("a page is missing") else . end
      | $d + {progress: {total: .[0].totalCount, items: [.[].nodes[]]}}') ||
      unknown "In Progress pages are missing or did not parse"

    # Every open pull request, without those of the dependency bots: their release notes are full of
    # numbers from other projects. None at all is a failed read, not an answer.
    # shellcheck disable=SC2016
    pulls=$(gh api graphql --paginate -f q="org:devantler-tech is:pr is:open archived:false -author:app/renovate -author:app/dependabot" -f query='
      query($q:String!, $endCursor:String){search(query:$q, type:ISSUE, first:100, after:$endCursor){
        issueCount pageInfo{hasNextPage endCursor}
        nodes{... on PullRequest{number body repository{name}}}}}' \
      --jq .data.search) || unknown "pull request read failed"
    pulls=$(printf '%s\n' "$pulls" | jq -cs '
      if length == 0 or any(.[]; (.nodes | type) != "array") then error("a page is missing") else . end
      | [.[].nodes[]] as $all
      | if ($all | length) == 0 or ($all | length) < ([.[].issueCount] | min) then error("not all were read") else $all end') ||
      unknown "the open pull requests were not all read"
    data=$(printf '%s\n%s\n' "$data" "$pulls" | jq -s '.[0] + {pulls: .[1]}') || unknown "pull requests did not parse"

    # Claims, in one read: a ref per candidate. A repository that can't be read counts as unreadable
    # further down, because its cards can't be read either.
    query=$(printf '%s' "$data" | jq -r '
      [(.items[], .progress.items[]).content // {} | select((.number | type) == "number" and (.repository.name | type) == "string")
       | select(.repository.name | test("^[A-Za-z0-9._-]+$"))
       | "\(.repository.name)#\(.number)"] | unique
      | to_entries | map(.value as $v | ($v | split("#")) as $p
          | "c\(.key):repository(owner:\"devantler-tech\",name:\"\($p[0])\"){name ref(qualifiedName:\"refs/heads/agent-claim/\($p[1])\"){name target{... on Commit{committedDate}}}}")
      | if length == 0 then "" else "query{" + join(" ") + "}" end') || unknown "could not build the claim read"
    if [ -n "$query" ]; then
      claims=$(gh api graphql -f query="$query" --jq '
        [.data[] | select(.ref != null) | {id: "\(.name)#\(.ref.name | sub("^.*/"; ""))", at: .ref.target.committedDate}]') || unknown "claim read failed"
      data=$(printf '%s' "$data" | jq --argjson c "$claims" '.claims = $c') || unknown "claims did not parse"
    fi
  fi

  now=${BOARD_READY_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  # Whether an experiment still waits for its measurement date is the date helper's decision. A card
  # whose date lines it can't judge is not startable and not skipped: it counts as unreadable.
  dated=$(printf '%s' "$data" | jq -c --arg today "${now%%T*}" '.items[] | .content // {}
    | select((.body | type) == "string" and (.body | contains("**Measure on:**")))
    | {id: "\(.repository.name)#\(.number)", in: {body, today: $today, sub_issues: .subIssuesSummary}}' 2>/dev/null) ||
    unknown "the measurement dates did not parse"
  # All cards are judged in one call: a call for each takes minutes in the agents' sandbox (monorepo#5788).
  verdicts=$(printf '%s' "$dated" | jq -c .in | "$here/kata-measure-date.sh" --lines - 2>/dev/null) || unknown "the measurement dates could not be judged"
  dates=$(printf '%s' "$dated" | jq -r .id | jq -Rn --arg verdicts "$verdicts" '
    [inputs] as $ids | ($verdicts | split("\n")) as $said
    | if ($said | length) != ($ids | length) then error("not one verdict for each card") else . end
    | [range($ids | length) as $i | $said[$i]
        | if test("^0 (DUE|UNDELIVERED) ") or . == "2 UNKNOWN missing" then empty
          elif test("^1 NOT-DUE ") then {($ids[$i]): "measuring"}
          else {($ids[$i]): "unreadable"} end]
    | add // {}' 2>/dev/null) || unknown "the measurement dates did not parse"

  result=$(printf '%s' "$data" | jq --arg now "$now" --argjson dates "$dates" '
    def id: "\(.repository.name)#\(.number)";
    def above: [.parent | recurse(.parent; . != null) | select(. != null) | id];
    def complete: (.number | type) == "number" and (.repository.name | type) == "string"
      and (.repository.isArchived | type) == "boolean" and (.issueDependenciesSummary.blockedBy | type) == "number" and (.labels.nodes | type) == "array"
      and .labels.totalCount == (.labels.nodes | length) and .issueFieldValues.totalCount == (.issueFieldValues.nodes | length)
      and (.closedByPullRequestsReferences.totalCount | type) == "number" and has("author");
    def readable: complete and (.body | type) == "string" and (above | length) <= 8 and $dates[id] != "unreadable";
    # The issues a pull request names, as <repo>#<number>. "started" are those on a line of their own
    # that begins with a closing keyword or "Part of", as every pull request here names its issue. Such a line may list several.
    def ref: "(?:https://github\\.com/devantler-tech/(?<ur>[\\w.-]+)/issues/(?<un>[0-9]+)|(?:(?:devantler-tech/)?(?<r>[\\w.-]+))?#(?<n>[0-9]+))(?![\\w])";
    def named($repo): "\(.ur // .r // $repo)#\(.un // .n)";
    def mentions: .repository.name as $repo | [.body | match("(?<![\\w./-])" + ref; "g") | [.captures[] | {(.name): .string}] | add | named($repo)] | unique;
    def opening($words): .repository.name as $repo
      | ("(\\[[^\\]]*\\]\\(|\\[)?" + (ref | gsub("\\?<\\w+>"; "?:")) + "[\\])]?") as $one
      | [.body | split("\n")[] | capture("^\\s*(" + $words + "):?\\s+(?<list>" + $one + "(\\s*(,|&|and)?\\s*" + $one + ")*)"; "i").list
        | gsub("\\[[^\\]]*\\]\\("; "") | match(ref; "g") | [.captures[] | {(.name): .string}] | add | named($repo)] | unique;
    def started: opening("part of|fix(es|ed)?|close[sd]?|resolve[sd]?");
    # A claim is a lease of two hours: an older one no longer holds the issue.
    def live: ($now | fromdateiso8601) - (.at | fromdateiso8601) < 7200;
    # Issues of the dependency bots belong to the bots.
    def bot: .author.__typename? == "Bot" and (.author.login | IN("renovate", "dependabot"));
    def kind: above as $a
      | if ($a | index("monorepo#4720")) then "growth"
        elif ($a | index("monorepo#3934")) or ($a | index("monorepo#3896"))
          or (.repository.name == "business-site" and ((.issueType.name // "Feature") | IN("Feature", "Bug")))
        then "business" else "other" end;
    def field($f): [.issueFieldValues.nodes[]? | select(.field.name? == $f) | .name][0] // "-";
    def rank: {"Urgent": 0, "High": 1, "Medium": 2, "Low": 3}[.p] // 4;
    # Whether a merged pull request built a part of a started issue. null: none of those read did, and
    # GitHub holds older ones back.
    def built: id as $i | .timelineItems
      | if any(.nodes[] | .source // {} | select(.state == "MERGED"); opening("part of") | index($i)) then true
        elif .filteredCount > (.nodes | length) then null else false end;
    def started_readable: complete and (.subIssuesSummary.total | type) == "number" and (.subIssuesSummary.completed | type) == "number"
      and (.timelineItems.nodes | type) == "array" and (.timelineItems.filteredCount | type) == "number";
    # An empty column only counts when the unfiltered board is not empty.
    if (.board | type) != "number" or .board == 0 or .board < .total then error("the unfiltered board was not read") else . end
    | if (.total | type) != "number" or (.items | type) != "array" or (.claims | type) != "array" or (.pulls | type) != "array"
      or (.loose.nodes | type) != "array" or (.loose.totalCount | type) != "number"
      or .loose.totalCount < (.loose.nodes | length) or (.items | length) != .total
      or (.progress.total | type) != "number" or (.progress.items | length) != .progress.total or .board < .progress.total then error("not the expected shape") else . end
    | ([.loose.nodes[] | select(.isArchived == true or (.content.number | type) == "number")] | length) as $read
    | (if .loose.totalCount > $read then ", \($read) of \(.loose.totalCount) read" else "" end) as $cut
    | [.loose.nodes[] | select(.isArchived != true) | .content // {} | select((.number | type) == "number" and .repository.isArchived != true and (bot | not)) | id] as $loose
    | [.claims[] | select(live) | .id] as $claims
    | [.pulls[] | started[]] as $started
    | (reduce (.pulls[] | {by: "\(.repository.name)#\(.number)", ids: mentions}) as $p ({}; reduce $p.ids[] as $i (.; .[$i] += [$p.by]))) as $mentions
    | [.items[] | select(.isArchived != true) | (.content // {}) + {waits: (.rs.date? // "-")} | select(.repository.isArchived? != true and (bot | not))] as $cards
    | [$cards[] | select(readable)] as $ok
    | [$ok[] | . + {why: (
          if .issueDependenciesSummary.blockedBy > 0 or any(.labels.nodes[]; .name == "blocked" or .name == "maintainer-ask")
          then "blocked"
          elif .closedByPullRequestsReferences.totalCount > 0 or (id as $i | $started | index($i)) then "pr"
          elif (id as $i | $claims | index($i)) then "claimed"
          elif $dates[id] == "measuring" then "measuring"
          elif field("Priority") == "-" then "refine"
          else "" end)}] as $all
    | [.progress.items[] | select(.isArchived != true) | .content // {} | select(.repository.isArchived? != true and (bot | not))] as $going
    | [$going[] | select(started_readable)
        | select(.issueDependenciesSummary.blockedBy == 0 and .subIssuesSummary.total == .subIssuesSummary.completed
          and .closedByPullRequestsReferences.totalCount == 0
          and (any(.labels.nodes[]; .name == "blocked" or .name == "maintainer-ask") | not)
          and (id as $i | ($started | index($i)) == null and ($claims | index($i)) == null))
        | {built: built, p: field("Priority"), c: (.createdAt // ""), i: id}] as $open
    | {continue: ([$open[] | select(.built)] | sort_by([rank, .c, .i]) | map("continue \(.p) \(.i)")),
       started_unreadable: ([$going[] | select(started_readable | not)] + [$open[] | select(.built == null)] | length),
       loose: ($loose | sort), cut: $cut, unreadable: (($cards | length) - ($ok | length)), ready: ($cards | length),
       blocked: ([$all[] | select(.why == "blocked")] | length),
       pr: ([$all[] | select(.why == "pr")] | length),
       claimed: ([$all[] | select(.why == "claimed")] | length),
       measuring: ([$all[] | select(.why == "measuring")] | length),
       refine: ([$all[] | select(.why == "refine")] | length),
       lines: ([$all[] | select(.why | IN("", "refine"))
           | {k: (if .why == "refine" then "refine" else kind end), p: field("Priority"), i: id, e: field("Effort"), w: .waits,
              c: (.createdAt // ""), m: ($mentions[id] // [])}]
         | sort_by([({"growth": 0, "business": 0, "other": 1}[.k] // 2),
                    rank, (if .w == "-" then "9" else .w end), .c, .i])
         | map("\(.k) \(.p) \(.i) effort=\(.e) ready-since=\(.w)" + (if .m == [] then "" else " mentioned-by=" + (.m | join(",")) end)))}' 2>/dev/null) || unknown "the board read is not the expected shape"

  printf '%s' "$result" | jq -r --argjson n "${LIMIT:-10}" '
    "board-flow-fields: ready=\(.ready) startable=\([.lines[] | select(startswith("refine ") | not)] | length) growth=\([.lines[] | select(startswith("growth "))] | length) business=\([.lines[] | select(startswith("business "))] | length) blocked=\(.blocked) has-pull-request=\(.pr) claimed=\(.claimed) measuring=\(.measuring) without-priority=\(.refine) unreadable=\(.unreadable + .started_unreadable) half-done=\(.continue | length)",
    .continue[],
    (if $n == 0 then .lines[] else .lines[:$n][] end),
    (if .loose == [] and .cut == "" then empty else "without a column\(.cut)" + (if .loose == [] then "" else ": " + (.loose | join(" ")) end) end)'

  # The cards with dates to repair are named: putting the two lines first in the issue is the fix.
  repair=$(printf '%s' "$dates" | jq -r '[to_entries[] | select(.value == "unreadable") | .key] | join(", ")') || unknown "the measurement dates did not parse"
  [ "$(printf '%s' "$result" | jq '.unreadable')" = 0 ] ||
    unknown "some Ready cards could not be read${repair:+; see kata-measure-date.sh for where their date lines belong: $repair}"
  [ "$(printf '%s' "$result" | jq '.started_unreadable')" = 0 ] || unknown "some In Progress cards could not be read"
}
if [ "$READY" -eq 1 ]; then
  ready_list
  exit 0
fi

if [ -n "${BOARD_FLOW_FIXTURE:-}" ]; then
  data=$(cat "$BOARD_FLOW_FIXTURE" 2>/dev/null) || unknown "fixture unreadable"
else
  command -v gh >/dev/null 2>&1 || unknown "gh is not installed"
  # Controls: the unfiltered item count and the Status options, read in one call.
  meta=$(gh api graphql -f query='query{organization(login:"devantler-tech"){projectV2(number:5){
      items{totalCount}
      status:field(name:"Status"){... on ProjectV2SingleSelectField{options{name}}}}}}' \
    --jq '.data.organization.projectV2 | {total: .items.totalCount, options: [.status.options[]?.name]}') ||
    unknown "board control read failed"
  # `--paginate` advances only with a variable named exactly `$endCursor`; the GraphQL variables are
  # meant literally, so the single quotes are intended.
  # shellcheck disable=SC2016
  pages=$(gh api graphql --paginate -f q="status:\"${STATUS}\" is:open is:issue" -f query='
    query($q:String!, $endCursor:String){organization(login:"devantler-tech"){projectV2(number:5){
      items(first:100, after:$endCursor, query:$q){
        pageInfo{hasNextPage endCursor}
        nodes{
          isArchived
          fs:fieldValueByName(name:"First started"){... on ProjectV2ItemFieldDateValue{date}}
          bs:fieldValueByName(name:"Blocked since"){... on ProjectV2ItemFieldDateValue{date}}
          content{... on Issue{number repository{name} issueDependenciesSummary{blockedBy}
            labels(first:100){totalCount nodes{name}}}}}}}}}' \
    --jq '.data.organization.projectV2.items.nodes') || unknown "In Progress item read failed"
  # Every page must be an array, and there must be at least one: an empty or null page is a read
  # that returned nothing, not an empty column. A valid empty column is one `[]` page.
  items=$(printf '%s\n' "$pages" | jq -s '
    if length == 0 or any(.[]; type != "array") then error("a page is missing or not an array")
    else add end') || unknown "In Progress pages are missing, null or did not parse"
  data=$(jq -n --argjson m "$meta" --argjson i "$items" '$m + {items: $i}') ||
    unknown "could not assemble the board read"
fi

printf '%s' "$data" | jq -e '
  (.total | type == "number") and (.options | type == "array") and (.items | type == "array")' \
  >/dev/null 2>&1 || unknown "board read is not the expected shape"
printf '%s' "$data" | jq -e '.total > 0' >/dev/null || unknown "the unfiltered board returned no items"
printf '%s' "$data" | jq -e --arg s "$STATUS" '.options | index($s) != null' >/dev/null ||
  unknown "Status option '${STATUS}' does not exist, so the filter cannot be trusted"

# Every node must be an issue with a repository, a number and a dependency summary: a node missing
# them was not read, and skipping it would under-count.
printf '%s' "$data" | jq -e '
  all(.items[]; (.content.number | type == "number")
                and (.content.repository.name | type == "string")
                and (.content.issueDependenciesSummary.blockedBy | type == "number")
                and (.content.labels.nodes | type == "array")
                and (.content.labels.totalCount == (.content.labels.nodes | length)))' \
  >/dev/null || unknown "an In Progress card lacks its issue number, repository, dependency summary or full label list"

# An archived card is off the board, so it is neither counted nor reported.
data=$(printf '%s' "$data" | jq -c '.items |= map(select(.isArchived != true))') ||
  unknown "could not drop archived cards"

findings=$(printf '%s' "$data" | jq -r '
  .items[]
  | (.content.repository.name + "#" + (.content.number | tostring)) as $id
  | (.fs.date // null) as $fs | (.bs.date // null) as $bs
  | ((.content.issueDependenciesSummary.blockedBy > 0)
     or any(.content.labels.nodes[]; .name == "blocked")) as $blocked
  | (if $fs == null then "missing-first-started \($id)" else empty end),
    (if $blocked and $bs == null then "missing-blocked-since \($id)" else empty end),
    (if ($blocked | not) and $bs != null then "stale-blocked-since \($id)" else empty end)' |
  LC_ALL=C sort) || unknown "could not evaluate the cards"

total=$(printf '%s' "$data" | jq '.items | length')
count() { printf '%s\n' "$findings" | grep -c "^$1 " || true; }
echo "board-flow-fields: in_progress=${total} missing-first-started=$(count missing-first-started)" \
  "missing-blocked-since=$(count missing-blocked-since) stale-blocked-since=$(count stale-blocked-since)"

if [ -n "$findings" ]; then
  [ "$SUMMARY" -eq 1 ] || printf '%s\n' "$findings"
  exit 1
fi
exit 0
