#!/usr/bin/env bash
# blocked-check.sh — the residual check behind the `blocked` label (monorepo#5051).
#
# Every blocker is an issue in this organisation. A blocked ISSUE records it as a native GitHub
# "blocked by" dependency, and the open count is the verification: nothing here re-checks dates.
# Only that COUNT is read, never a blocker's own fields, so no read leaves the portfolio
# (work-selection guide, skip clause (g)). A wait on something outside the portfolio gets its own
# "Wait for" issue here first. A PR cannot take a native dependency, so a parked PR carries ONE
# comment whose first line is the routine disclosure and which holds the line
# `Blocked by <org>/<repo>#<n>`, naming an issue in this organisation. The maintainer account may
# write it, and so may a registered App when the comment also holds the line
# `<!-- park-record: <repo>#<n> -->` naming this very PR. The maintainer account's record decides
# when both exist, then the newest App's.
#
# A label and its record can still come apart, and a label never expires, so this reports:
#   PARKED      <item>  <why>   labelled, with an open blocker: settled for this run
#   STRANDED    <item>  <why>   labelled, but every recorded blocker is closed: verify, then work it
#   MISSING     <item>          labelled, but no blocker is recorded
#   DUPLICATE   <item>          a parked PR with more than one record comment by the same account
#   STALE       <item>  <age>   an open Wait for issue with no trusted check in 7 days: re-check it
#   STALE       <item>  <age> (ask: re-verify the blocker and keep working routes, never re-ask)
#                               an open maintainer-ask issue with no trusted check in 7 days
#   CHECKED issues=<n> prs=<n> parked=<n> actionable=<n>
#
# An ask is a one-time direction question with a stated default, never a handoff. Its 7-day clock
# re-verifies the blocker: it never makes contacting the maintainer the outcome, so the check is the
# one edited check comment, never a new comment, ping or ask (maintainer direction 2026-11-13).
#
# Usage: blocked-check.sh --org ORG
# Exit: 0 nothing actionable, 1 at least one actionable row, 2 UNKNOWN (a read failed or was partial).
# BLOCKED_CHECK_GH replaces the gh binary in tests.

# shellcheck disable=SC2016 # GraphQL variables ($owner …) are literal query text, never shell expansions.
set -euo pipefail

GH="${BLOCKED_CHECK_GH:-gh}"
usage() {
  echo "usage: blocked-check.sh --org ORG" >&2
  exit 2
}
org=''
while [ "$#" -gt 0 ]; do
  case "$1" in
  --org)
    [ "$#" -ge 2 ] || usage
    org="$2"
    shift 2
    ;;
  *) usage ;;
  esac
done
case "${org}" in
'' | *[!A-Za-z0-9-]*) usage ;;
esac

unknown() {
  echo "blocked-check: UNKNOWN — $*" >&2
  exit 2
}

registry="$(dirname "${BASH_SOURCE[0]}")/../plugin-consumption/agent-instances.json"
app_logins="$(jq -ce '
  select(.version == 1)
  | .instances["kagent-cluster"]
  | select(.namespace == "kagent" and (.furtherAuthors | . == null or type == "array"))
  | [.authors.graphql, (.furtherAuthors // [])[].graphql]
  | select(all(.[]; type == "string" and length > 0) and length == (unique | length))' \
  "${registry}" 2>/dev/null)" || unknown "the kagent instance registry is missing or malformed"

# search <query> <fields> — every node of an organisation-wide search, as one JSON array.
# The search API stops at 1000 results, so a larger result set is UNKNOWN, never a partial pass.
search() {
  local pages
  pages="$("${GH}" api graphql --paginate -f q="$1" -f query="
    query(\$q: String!, \$endCursor: String) {
      search(query: \$q, type: ISSUE, first: 100, after: \$endCursor) {
        issueCount
        pageInfo { hasNextPage endCursor }
        nodes { $2 }
      }
    }")" || unknown "search failed: $1"
  printf '%s\n' "${pages}" | jq -se '
    select(length > 0 and all(.[]; .data.search.nodes | type == "array"))
    | (.[0].data.search.issueCount) as $count
    | [.[].data.search.nodes[]] as $nodes
    | if $count > 1000 then error("over 1000 results")
      elif ($nodes | length) != $count then error("short read")
      else $nodes end' 2>/dev/null || unknown "search result is malformed, partial or over 1000 results: $1"
}

issues="$(search "org:${org} is:open is:issue label:blocked archived:false" '
  ... on Issue {
    number repository { nameWithOwner }
    issueDependenciesSummary { blockedBy totalBlockedBy }
  }')"
prs="$(search "org:${org} is:open is:pr label:blocked archived:false" '
  ... on PullRequest {
    number repository { nameWithOwner }
    author { login }
    closingIssuesReferences(first: 20) { nodes { number repository { nameWithOwner } } }
    comments(first: 100) { totalCount nodes { author { __typename login } body createdAt } }
  }')"
# The issues that stand in for a wait: Wait for issues and maintainer asks. Both live in this
# organisation, so reading them crosses no boundary. Nothing else re-checks them, so each must
# carry a trusted check within the last 7 days.
waits="$(search "org:${org} is:open is:issue archived:false in:title \"Wait for:\"" '
  ... on Issue {
    number title createdAt repository { nameWithOwner }
    comments(last: 50) { nodes { author { __typename login } body updatedAt } }
  }')"
asks="$(search "org:${org} is:open is:issue archived:false label:maintainer-ask" '
  ... on Issue {
    number title createdAt repository { nameWithOwner }
    comments(last: 50) { nodes { author { login } body updatedAt } }
  }')"

rows=()
add() { rows+=("$1"); }

# Issues: the native dependency counts decide. A missing summary is UNKNOWN, never zero.
printf '%s' "${issues}" | jq -e 'all(.[];
  (.issueDependenciesSummary.blockedBy | type == "number") and
  (.issueDependenciesSummary.totalBlockedBy | type == "number"))' >/dev/null ||
  unknown "an issue has no readable dependency summary"
issue_rows="$(printf '%s' "${issues}" | jq -r '.[]
  | [ "\(.repository.nameWithOwner)#\(.number)",
      .issueDependenciesSummary.blockedBy, .issueDependenciesSummary.totalBlockedBy ] | @tsv')" ||
  unknown "issue rows are malformed"
while IFS=$'\t' read -r item open total; do
  [ -n "${item}" ] || continue
  if [ "${open}" -gt 0 ]; then
    add "PARKED      ${item}  ${open} open native blocker(s)"
  elif [ "${total}" -gt 0 ]; then
    add "STRANDED    ${item}  all ${total} native blocker(s) closed"
  else
    add "MISSING     ${item}"
  fi
done <<<"${issue_rows}"

# Waits: the newest trusted comment (its last edit counts) or, without one, the issue itself.
# Search matches "wait for" anywhere in a title and ignores the colon, so keep only real Wait for
# issues. The JSON goes in on stdin: one argument is capped at 128 KiB on Linux. A trusted check
# older than the newest 50 comments is not seen, which reads as STALE: fail closed. An issue that is
# a maintainer ask is reported as one, even when its title also starts "Wait for:", so its row never
# reads as a wait whose remedy could be another contact.
stale_rows="$(printf '%s\n%s\n' "${waits}" "${asks}" | jq -rs --argjson app_logins "${app_logins}" '
  def key: "\(.repository.nameWithOwner)#\(.number)";
  def app_receipt($item; $short_item):
    .author.__typename == "Bot"
    and (.author.login as $login | $app_logins | index($login) != null)
    and (.body | split("\n") | map(sub("\r$"; ""))
      | .[0] == "> 🤖 Generated by the Agentic Engineer"
      and (map(select(startswith("<!-- wait-check:")))
        | . == ["<!-- wait-check: \($item) -->"] or . == ["<!-- wait-check: \($short_item) -->"]));
  [.[1][] | key] as $asks
  | ([.[0][] | select(.title | startswith("Wait for:"))] + .[1])
  | unique_by(key) | .[]
  | key as $item
  | ($item | split("/") | last) as $short_item
  | any($asks[]; . == $item) as $is_ask
  | ([.comments.nodes[]
      | select(
          (.author.login == "devantler" and (.body | startswith("> 🤖 Generated by the ")))
          or (($is_ask | not) and app_receipt($item; $short_item)))
      | .updatedAt] + [.createdAt] | max | fromdateiso8601) as $checked
  | ((now - $checked) / 86400 | floor) as $age
  | select($age > 7)
  | "STALE       \($item)  last checked \($age)d ago"
    + (if $is_ask then " (ask: re-verify the blocker and keep working routes, never re-ask)"
       else "" end)')" ||
  unknown "wait issues are malformed"
while IFS= read -r row; do
  [ -n "${row}" ] && add "${row}"
done <<<"${stale_rows}"

# Parked PRs: one trusted record comment per account, naming an open issue of this organisation.
pr_rows="$(printf '%s' "${prs}" | jq -c '.[]')" || unknown "pull request rows are malformed"
pr_count=0
err="${TMPDIR:-/tmp}/blocked-check.$$.err"
while IFS= read -r pr; do
  [ -n "${pr}" ] || continue
  pr_count=$((pr_count + 1))
  item="$(printf '%s' "${pr}" | jq -r '"\(.repository.nameWithOwner)#\(.number)"')"
  [ "$(printf '%s' "${pr}" | jq '.comments.totalCount')" -le 100 ] ||
    unknown "${item} has more than 100 comments; its record cannot be read in one page"
  # Every record comment, with the blocker it names; the route below reads the same comment.
  records="$(printf '%s' "${pr}" | jq -c --arg org "${org}" --arg item "${item}" --argjson app_logins "${app_logins}" '
    def app_record:
      .author.__typename == "Bot"
      and (.author.login as $login | $app_logins | index($login) != null)
      and (.body | split("\n") | map(sub("\r$"; ""))
        | (.[0] == "> 🤖 Generated by the Agentic Engineer" or .[0] == "> 🤖 Generated by the Agent Improver")
        and (map(select(startswith("<!-- park-record:")))
          | . == ["<!-- park-record: \($item) -->"] or . == ["<!-- park-record: \($item | split("/") | last) -->"]));
    [.comments.nodes[]
      | select((.author.login == "devantler" and (.body | startswith("> 🤖 Generated by the "))) or app_record)
      | . as $c
      | [.body | split("\n")[] | sub("\r$"; "")
         | select(test("^Blocked by " + $org + "/[A-Za-z0-9_.-]+#[1-9][0-9]*$"))
         | sub("^Blocked by "; "")]
      | select(length > 0) | {author: $c.author.login, blocker: .[0], body: $c.body, createdAt: $c.createdAt}]
    # One record per account. The park began with the first of them, so a second account restarts no clock.
    | (map(.createdAt) | min) as $since
    | if (group_by(.author) | any(length > 1)) then .
      else (map(select(.author == "devantler")) + (map(select(.author != "devantler")) | sort_by(.createdAt) | reverse))[:1]
        | map(.createdAt = $since) end')" ||
    unknown "${item} comments are malformed"
  count="$(printf '%s' "${records}" | jq length)"
  if [ "${count}" -eq 0 ]; then
    add "MISSING     ${item}"
    continue
  fi
  if [ "${count}" -gt 1 ]; then
    add "DUPLICATE   ${item}"
    continue
  fi
  blocker="$(printf '%s' "${records}" | jq -r '.[0].blocker')"
  # The issue this PR closes cannot block it: it only closes when the PR merges.
  if printf '%s' "${pr}" | jq -e --arg b "${blocker}" \
    'any((.closingIssuesReferences.nodes // [])[];
      ("\(.repository.nameWithOwner)#\(.number)" | ascii_downcase) == ($b | ascii_downcase))' >/dev/null; then
    add "MISSING     ${item}  (record names ${blocker}, which this PR closes)"
    continue
  fi
  repo="${blocker%#*}"
  if state="$("${GH}" api graphql -f owner="${org}" -f name="${repo#*/}" -F number="${blocker##*#}" \
    -f query='query($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) { issue(number: $number) { state } } }' \
    --jq '.data.repository.issue.state // "ABSENT"' 2>"${err}")"; then
    :
  elif grep -Eq 'Could not resolve to an? (Repository|Issue)' "${err}"; then
    state=ABSENT
  else
    rm -f "${err}"
    unknown "cannot read ${blocker} for ${item}"
  fi
  rm -f "${err}"
  # A dependency bot's PR parked for more than 14 days stays parked only while its record carries
  # a current route: a `Re-check YYYY-MM-DD` line from today up to 14 days ahead (no stranded
  # dependency PRs, maintainer direction 2026-11-13).
  route="$(printf '%s\n%s\n' "${pr}" "${records}" | jq -rs '
    def day: strptime("%Y-%m-%d") | mktime;
    .[0] as $pr | .[1][0] as $c
    | if (($pr.author.login // "") | test("^(dependabot|renovate)(\\[bot\\])?$")) | not then "ok"
      else
        ((now - ($c.createdAt | fromdateiso8601)) / 86400 | floor) as $age
        | if $age <= 14 then "ok"
          else ([$c.body | split("\n")[] | sub("\r$"; "")
                 | select(test("^Re-check [0-9]{4}-[0-9]{2}-[0-9]{2}$")) | .[9:] | day] | first) as $re
            | (now | strftime("%Y-%m-%d") | day) as $today
            | if $re != null and $re >= $today and $re <= $today + 14 * 86400 then "ok"
              else "no current route, parked \($age)d" end
          end
      end')" || unknown "${item} park age is unreadable"
  if [ "${state}" = OPEN ] && [ "${route}" != ok ]; then state="NO-ROUTE"; fi
  case "${state}" in
  NO-ROUTE) add "STRANDED    ${item}  ${blocker} (${route})" ;;
  OPEN) add "PARKED      ${item}  ${blocker}" ;;
  CLOSED) add "STRANDED    ${item}  ${blocker}" ;;
  *) add "MISSING     ${item}  (record names ${blocker}, which is not an issue)" ;;
  esac
done <<<"${pr_rows}"

parked=0
actionable=0
for row in ${rows[@]+"${rows[@]}"}; do
  echo "${row}"
  case "${row}" in
  PARKED*) parked=$((parked + 1)) ;;
  *) actionable=$((actionable + 1)) ;;
  esac
done
echo "CHECKED issues=$(printf '%s' "${issues}" | jq length) prs=${pr_count} parked=${parked} actionable=${actionable}"
[ "${actionable}" -eq 0 ]
