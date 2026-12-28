#!/usr/bin/env bash
# lane-draft-count.sh — answer the PER-LANE half of the WIP intake cap in AGENTS.md (Cadence &
# focus): what a lane with more than 20 open drafts may still open. Counts every open
# draft PR across the devantler-tech organisation by lane. A draft belongs to a lane only when its
# branch is in the lane's namespace, it comes from the same repository, AND its author is the
# lane's registered identity: every instance authors as the same login, so the namespace is what
# separates the lanes, while the author check keeps a collaborator or bot using the prefix from
# inflating one (monorepo#2562).
#
# This checks ONE bound. The per-run limit (at most 5 new unmerged drafts) is separate and still
# applies: a WITHIN here never means "a draft is allowed" on its own.
#
# Read-only. Emits only counts and registry namespace names — no PR titles, bodies or branch names,
# since those are untrusted input.
#
# SOURCE: each repository's own open-PR list, never the search API. Search is an index that can lag
# the real PR state and can time out into a partial set, so a count built on it cannot be proven
# complete. The repository list is verified first, then every non-archived repository's open PRs
# are read in full.
#
# COST: the reads are conditional. A list the forge confirms unchanged in this call is taken from
# the copy kept by the previous call and is not charged to the hourly request budget; nothing is
# reused on age, so a count is still only what the forge confirmed while it was being read
# (monorepo#4055). The kept pages live in forge-read.sh's cache.
#
# FAILS CLOSED. A count is printed only when the read is provably complete; otherwise UNKNOWN:
#   - any failed request;
#   - a credential that cannot list every organisation repository (public + private), since a
#     repository it cannot see contributes nothing. Archived repositories stay in that check on
#     purpose: whether an INVISIBLE repository is archived cannot be known either;
#   - no two consecutive full reads that agree on every draft's attribution (id, branch, fork,
#     author), meaning PRs kept being opened, closed, converted or renamed while being read;
#   - a repository inventory that differs across the three reads taken before, between and after
#     those two draft scans (a repository created, transferred in or unarchived mid-read);
#   - a duplicate PR id within one read.
# A disagreement is read again, up to five draft scans in all: several agents work at the same
# time, so one pull request changing during a count is ordinary and must not cost a run its intake.
#
# Usage: lane-draft-count.sh --lane <namespace> [--cap N] [--instances FILE]
#
# Exit codes:
#   0  WITHIN  — the lane holds N <= cap open drafts; the per-lane bound does not block a draft
#   1  OVER    — the lane holds more than cap open drafts; open none but a hotfix, an unblocker of
#                parked work or one more when nothing can move (cadence guide); finish instead
#   2  UNKNOWN — usage error, unreadable registry, or an incomplete read
#
# Test seams (when LANE_DRAFTS_JSON is set, gh is never invoked; all must then be set):
#   LANE_DRAFTS_JSON      file: JSON array of open drafts, {id, headRefName, isCrossRepository,
#                         author:{login}}
#   LANE_DRAFTS_JSON_2    file: the second full read (defaults to LANE_DRAFTS_JSON)
#   LANE_REPOS_EXPECTED   repositories the organisation reports (public + private)
#   LANE_REPOS_VISIBLE    repositories the credential could list
#   LANE_REPOS_EXPECTED_2 / LANE_REPOS_VISIBLE_2  the second pass's inventory (default: the first)
#   LANE_REPOS_VISIBLE_3  the inventory read after the last scan (default: the second)
# LANE_FORGE_READ replaces the conditional reader of the live path (a program called as
# `<program> read <endpoint>...` that prints one line of pages per endpoint).
set -uo pipefail

CAP=20
LANE=""
ORG=devantler-tech
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTANCES="${AGENT_INSTANCES_FILE:-$HERE/../plugin-consumption/agent-instances.json}"

unknown() {
  echo "lane-draft-count: UNKNOWN — $*" >&2
  echo "verdict=UNKNOWN"
  exit 2
}
need_val() { [ $# -ge 2 ] && [ -n "$2" ] || unknown "$1 needs a value"; }
is_count() { case "$1" in '' | *[!0-9]*) return 1 ;; esac }

while [ $# -gt 0 ]; do
  case "$1" in
  --lane)
    need_val "$@"
    LANE="$2"
    shift 2
    ;;
  --cap)
    need_val "$@"
    CAP="$2"
    shift 2
    ;;
  --instances)
    need_val "$@"
    INSTANCES="$2"
    shift 2
    ;;
  -h | --help)
    sed -n '2,53p' "$0"
    exit 0
    ;;
  *) unknown "unknown argument: $1" ;;
  esac
done

[ -n "$LANE" ] || unknown "--lane is required"
is_count "$CAP" || unknown "--cap must be a non-negative integer"

# [{ns, authors}] for every registered instance; namespaces unique, authors non-empty. The REST
# identities are used because the drafts are read from the REST pulls endpoint.
lanes=$(jq -ec '
  .instances | select(type == "object" and length > 0)
  | select(all(.[]; .furtherAuthors | . == null or (type == "array" and all(.[]; type == "object"
      and ([.cli, .rest, .graphql, .search] | all(type == "string" and length > 0))))))
  | [.[] | {ns: .namespace, authors: [.authors.rest, (.furtherAuthors // [])[].rest]}]
  | select(all(.ns | type == "string" and test("^[a-z][a-z0-9-]*$")))
  | select(all(.[].authors[]; type == "string" and length > 0))
  | select(([.[].ns] | length) == ([.[].ns] | unique | length))
' "$INSTANCES" 2>/dev/null) || unknown "instance registry is unreadable or malformed"
printf '%s' "$lanes" | jq -e --arg l "$LANE" 'any(.[]; .ns == $l)' >/dev/null || unknown "lane '$LANE' is not a registered namespace"

# forge_read <endpoint>... — one line per endpoint: the JSON array of its pages. The reads are
# conditional (forge-read-go/read.go): a page the forge confirms unchanged in THIS
# call costs nothing against the hourly request budget, and nothing is ever served on age. One
# count used to cost about 72 requests, almost all of them for lists that had not changed since
# the previous run (monorepo#4055). LANE_FORGE_READ replaces the reader in tests.
FORGE_READ="${LANE_FORGE_READ:-$HERE/forge-read.sh}"
forge_read() { "$FORGE_READ" read "$@" 2>/dev/null; }

# read_drafts <repo-names> — every open draft across those repositories, sorted by id.
read_drafts() {
  local repo pages result rc=0 endpoints=()
  for repo in $1; do endpoints+=("repos/$ORG/$repo/pulls?state=open&per_page=100"); done
  if [ "${#endpoints[@]}" -eq 0 ]; then
    printf '[]'
    return 0
  fi
  pages=$(forge_read "${endpoints[@]}") || unknown "open pull requests are unreadable"
  # One line per repository, or the read is short: a missing line would drop that repository's
  # drafts from the count without a trace.
  result=$(jq -cse --argjson requested "${#endpoints[@]}" '
    if length != $requested then "" | halt_error(30)
    else select(all(.[]; type == "array" and length > 0 and all(.[]; type == "array"))) end
    | [.[][][] | select(.draft == true) | {
        id: .node_id,
        headRefName: .head.ref,
        isCrossRepository: ((.head.repo.full_name // "") != .base.repo.full_name),
        author: {login: .user.login}}]
    | sort_by(.id)' <<<"$pages" 2>/dev/null) || rc=$?
  case "$rc" in
  0) printf '%s\n' "$result" ;;
  30) unknown "open pull requests were read for fewer repositories than were asked" ;;
  *) unknown "open pull request pages are malformed" ;;
  esac
}

# read_inventory — {expected, visible, repos:[{name, archived}]} for the organisation right now.
read_inventory() {
  local pages result status payload
  pages=$(forge_read "orgs/$ORG" "orgs/$ORG/repos?type=all&per_page=100") ||
    unknown "organisation repository totals or listing are unreadable"
  result=$(jq -rse '
    def incomplete($reason): "UNKNOWN\t" + $reason;
    def count: tostring | test("^[0-9]+$");
    if length != 2 then incomplete("organisation read is short")
    elif (.[0] | type != "array" or length != 1 or (.[0] | type != "object")) then
      incomplete("organisation repository totals are malformed")
    # A credential without org-owner visibility gets a null total_private_repos.
    elif (.[0][0] | (.public_repos | count) and (.total_private_repos | count) | not) then
      incomplete("the credential cannot see the private repository total")
    elif (.[1] | type != "array" or length == 0 or any(.[]; type != "array")) then
      incomplete("organisation repository listing is malformed")
    else
      (.[0][0] | (.public_repos | tonumber) + (.total_private_repos | tonumber)) as $expected
      | (.[1] | [.[][] | {name, archived: (.archived == true)}] | sort_by(.name)) as $repos
      | "OK\t\({expected: $expected, visible: ($repos | length), repos: $repos} | tojson)"
    end' <<<"$pages" 2>/dev/null) || unknown "organisation repository listing is malformed"
  IFS=$'\t' read -r status payload <<<"$result"
  if [ "$status" != OK ]; then unknown "$payload"; fi
  printf '%s\n' "$payload"
}

# Each pass reads its own repository inventory and then the drafts of that inventory's active
# repositories, so a repository created or transferred in during the read changes the second
# inventory and fails the comparison below instead of being silently omitted from both passes.
if [ -n "${LANE_DRAFTS_JSON:-}" ]; then
  nodes=$(jq -ec 'select(type == "array") | sort_by(.id)' "$LANE_DRAFTS_JSON" 2>/dev/null) || unknown "fixture is not a JSON array"
  nodes2=$(jq -ec 'select(type == "array") | sort_by(.id)' "${LANE_DRAFTS_JSON_2:-$LANE_DRAFTS_JSON}" 2>/dev/null) || unknown "second fixture is not a JSON array"
  inv=$(jq -nc --arg e "${LANE_REPOS_EXPECTED:-}" --arg v "${LANE_REPOS_VISIBLE:-}" '{expected: $e, visible: $v}')
  inv2=$(jq -nc --arg e "${LANE_REPOS_EXPECTED_2:-${LANE_REPOS_EXPECTED:-}}" --arg v "${LANE_REPOS_VISIBLE_2:-${LANE_REPOS_VISIBLE:-}}" '{expected: $e, visible: $v}')
  inv3=$(jq -nc --arg e "${LANE_REPOS_EXPECTED_2:-${LANE_REPOS_EXPECTED:-}}" --arg v "${LANE_REPOS_VISIBLE_3:-${LANE_REPOS_VISIBLE_2:-${LANE_REPOS_VISIBLE:-}}}" '{expected: $e, visible: $v}')
else
  inv=$(read_inventory) || {
    echo "verdict=UNKNOWN"
    exit 2
  }
  nodes=$(read_drafts "$(printf '%s' "$inv" | jq -r '.repos[] | select(.archived | not) | .name')") || {
    echo "verdict=UNKNOWN"
    exit 2
  }
  inv2=$(read_inventory) || {
    echo "verdict=UNKNOWN"
    exit 2
  }
  scans=1
  while :; do
    nodes2=$(read_drafts "$(printf '%s' "$inv2" | jq -r '.repos[] | select(.archived | not) | .name')") || {
      echo "verdict=UNKNOWN"
      exit 2
    }
    # A third inventory AFTER the last scan closes the remaining window: a repository created,
    # transferred in or unarchived during that scan would otherwise be missing from both draft
    # reads while both inventories still described the old set.
    inv3=$(read_inventory) || {
      echo "verdict=UNKNOWN"
      exit 2
    }
    scans=$((scans + 1))
    # Stop on agreement or at the bound; the checks below judge the last two scans either way.
    if [ "$inv$inv2$nodes" = "$inv2$inv3$nodes2" ] || [ "$scans" -ge 5 ]; then break; fi
    inv=$inv2
    nodes=$nodes2
    inv2=$inv3
  done
fi

jq -en --argjson a "$inv" --argjson b "$inv2" --argjson c "${inv3:-$inv2}" '$a == $b and $b == $c' >/dev/null ||
  unknown "the organisation's repositories changed while the drafts were being read"
repos_expected=$(printf '%s' "$inv" | jq -r '.expected')
repos_visible=$(printf '%s' "$inv" | jq -r '.visible')
if ! is_count "$repos_expected" || ! is_count "$repos_visible"; then
  unknown "repository coverage is not a number"
fi
[ "$repos_visible" -eq "$repos_expected" ] || unknown "the credential sees $repos_visible of $repos_expected organisation repositories"

total=$(printf '%s' "$nodes" | jq 'length')
[ "$(printf '%s' "$nodes" | jq '[.[].id] | unique | length')" -eq "$total" ] || unknown "a draft appears twice in one read"
jq -en --argjson a "$nodes" --argjson b "$nodes2" '$a == $b' >/dev/null ||
  unknown "two full reads disagree on the open drafts — one opened, closed, converted or was renamed while being read"

counted=$(jq -nc --argjson n "$nodes" --argjson l "$lanes" '
  [$l[] as $lane | {ns: $lane.ns, n: ([$n[] | select(.isCrossRepository != true
     and ((.headRefName // "") | startswith($lane.ns + "/"))
     and ((.author.login? // "") as $login | any($lane.authors[]; . == $login)))] | length)}]')
counts=$(printf '%s' "$counted" | jq -r 'map(" \(.ns)=\(.n)") | join("")')
mine=$(printf '%s' "$counted" | jq --arg l "$LANE" '.[] | select(.ns == $l) | .n')
other=$((total - $(printf '%s' "$counted" | jq '[.[].n] | add')))

echo "open_drafts:${counts} other=${other} total=${total}"
if [ "$mine" -gt "$CAP" ]; then
  echo "lane=$LANE drafts=$mine cap=$CAP verdict=OVER"
  exit 1
fi
echo "lane=$LANE drafts=$mine cap=$CAP verdict=WITHIN"
