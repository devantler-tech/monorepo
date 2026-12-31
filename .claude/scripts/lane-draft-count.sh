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
# COST: batch repository pull request connections in GraphQL. If a repository needs more than
# one page, restart with the conditional REST reader for the whole census. Inventories and REST
# pages are revalidated in each read. A page confirmed unchanged costs no hourly REST quota
# (monorepo#4055). Build that reader once for the whole census, including any REST fallback
# (monorepo#5721).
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
#                parked work or one more when nothing can move (handbook work/pace-2.md); finish instead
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

# Bind GraphQL logins to the actor type of the corresponding registered REST identity.
# Older custom registries with REST identities have a complete REST path.
lanes=$(jq -ec '
  def graphql_actor:
    {login: .graphql, kind: (if .rest | endswith("[bot]") then "Bot" else "User" end)};
  .instances | select(type == "object" and length > 0)
  | select(all(.[]; .furtherAuthors | . == null or (type == "array" and all(.[]; type == "object"
      and ([.cli, .rest, .graphql, .search] | all(type == "string" and length > 0))))))
  | [.[] | {ns: .namespace, rest: [.authors.rest, (.furtherAuthors // [])[].rest],
      graphql: [(.authors, (.furtherAuthors // [])[]) | graphql_actor]}]
  | select(all(.ns | type == "string" and test("^[a-z][a-z0-9-]*$")))
  | select(all(.[].rest[]; type == "string" and length > 0))
  | select(all(.[].graphql[].login; . == null or (type == "string" and length > 0)))
  | select(([.[].ns] | length) == ([.[].ns] | unique | length))
' "$INSTANCES" 2>/dev/null) || unknown "instance registry is unreadable or malformed"
printf '%s' "$lanes" | jq -e --arg l "$LANE" 'any(.[]; .ns == $l)' >/dev/null || unknown "lane '$LANE' is not a registered namespace"

# forge_read <endpoint>... — one line per endpoint: the JSON array of its pages. The reads are
# conditional (forge-read-go/read.go): a page the forge confirms unchanged in THIS
# call costs nothing against the hourly request budget, and nothing is ever served on age. One
# count used to cost about 72 requests, almost all of them for lists that had not changed since
# the previous run (monorepo#4055). LANE_FORGE_READ replaces the reader in tests.
FORGE_READ="${LANE_FORGE_READ:-}"
forge_read() { "$FORGE_READ" read "$@" 2>/dev/null; }

# read_rest_drafts <repo-names> — every open draft across those repositories, sorted by id.
read_rest_drafts() {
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

# Exit 3 asks the caller to restart with REST after a validated connection needs pagination.
read_draft_batch() {
  local repo query='query {' i=0 expected response result rc=0
  for repo; do
    query+=" r$i:repository(owner:\"$ORG\",name:\"$repo\"){
      nameWithOwner isArchived pullRequests(first:100,states:OPEN){
        totalCount pageInfo{hasNextPage}
        nodes{id isDraft headRefName headRepository{nameWithOwner} author{login __typename}}
      }
    }"
    i=$((i + 1))
  done
  query+=' }'
  expected=$(jq -nc --args '$ARGS.positional' -- "$@") || unknown "could not encode the repository batch"
  response=$(gh api graphql -f query="$query" 2>/dev/null) || unknown "open pull request batch is unreadable"
  result=$(jq -cse --argjson expected "$expected" --arg org "$ORG" '
    def named: type == "string" and length > 0;
    def valid_nodes:
      type == "array" and all(.[];
        type == "object" and (.id | named) and (.headRefName | named)
        and (.isDraft | type == "boolean")
        and has("author") and (.author == null or ((.author.login | named) and (.author.__typename | named)))
        and has("headRepository") and (.headRepository == null or (.headRepository.nameWithOwner | named)));
    def connection:
      type == "object" and (.nodes | valid_nodes and (map(.id) | unique | length) == length)
      and (.totalCount | type == "number" and . >= 0 and floor == .)
      and (.pageInfo.hasNextPage | type == "boolean")
      and (if .pageInfo.hasNextPage then .totalCount > (.nodes | length)
           else .totalCount == (.nodes | length) end);
    select(length == 1) | .[0] | select((.errors // []) == []) | .data
    | select(type == "object" and length == ($expected | length))
    | [range(0; $expected | length) as $i
       | .["r\($i)"] | select(.nameWithOwner == ($org + "/" + $expected[$i])
          and .isArchived == false and (.pullRequests | connection))]
    | select(length == ($expected | length))
    | if any(.[]; .pullRequests.pageInfo.hasNextPage) then "" | halt_error(33)
      else [.[] | .nameWithOwner as $repo | .pullRequests.nodes[] | select(.isDraft)
          | {id, headRefName, isCrossRepository: (.headRepository.nameWithOwner != $repo),
             author: {login: .author.login, kind: .author.__typename}}] end
  ' <<<"$response" 2>/dev/null) || rc=$?
  case "$rc" in
  0) printf '%s\n' "$result" ;;
  33) return 3 ;;
  *) unknown "open pull request batch is incomplete or malformed" ;;
  esac
}

read_graphql_drafts() {
  local repo result batch=() results=()
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    batch+=("$repo")
    if [ "${#batch[@]}" -ge 40 ]; then
      result=$(read_draft_batch "${batch[@]}") || return "$?"
      results+=("$result")
      batch=()
    fi
  done <<<"$1"
  if [ "${#batch[@]}" -gt 0 ]; then
    result=$(read_draft_batch "${batch[@]}") || return "$?"
    results+=("$result")
  fi
  if [ "${#results[@]}" -eq 0 ]; then
    printf '[]\n'
    return 0
  fi
  printf '%s\n' "${results[@]}" | jq -cs 'add | sort_by(.id)' || unknown "could not assemble open pull request batches"
}

# read_inventory — {expected, visible, repos:[{name, archived}]} for the organisation right now.
read_inventory() {
  local pages result status payload
  pages=$(forge_read "orgs/$ORG" "orgs/$ORG/repos?type=all&per_page=100") ||
    unknown "organisation repository totals or listing are unreadable"
  result=$(jq -rse '
    def incomplete($reason): "UNKNOWN\t" + $reason;
    def count: tostring | test("^[0-9]+$");
    def valid_repo:
      (.name | type == "string" and test("^[A-Za-z0-9._-]+$") and . != "." and . != "..")
      and (.archived | type == "boolean");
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
      | (.[1] | [.[][] | {name, archived}] | sort_by(.name)) as $repos
      | if any($repos[]; valid_repo | not)
           or ($repos | length != (map(.name | ascii_downcase) | unique | length)) then
          incomplete("organisation repository listing is malformed")
        else "OK\t\({expected: $expected, visible: ($repos | length), repos: $repos} | tojson)" end
    end' <<<"$pages" 2>/dev/null) || unknown "organisation repository listing is malformed"
  IFS=$'\t' read -r status payload <<<"$result"
  if [ "$status" != OK ]; then unknown "$payload"; fi
  printf '%s\n' "$payload"
}

read_pass() {
  local repos
  repos=$(jq -er '[.repos[] | select(.archived | not) | .name] | join("\n")' <<<"$2") ||
    unknown "could not select active repositories"
  "$1" "$repos"
}

# Retain a separate inventory before, between and after the two draft reads. This catches a
# repository created, transferred in or unarchived during either scan.
read_live() {
  local drafts=$1 inv inv2 inv3 nodes nodes2 scans
  inv=$(read_inventory) || return "$?"
  nodes=$(read_pass "$drafts" "$inv") || return "$?"
  inv2=$(read_inventory) || return "$?"
  scans=1
  while :; do
    nodes2=$(read_pass "$drafts" "$inv2") || return "$?"
    inv3=$(read_inventory) || return "$?"
    scans=$((scans + 1))
    if [ "$inv$inv2$nodes" = "$inv2$inv3$nodes2" ] || [ "$scans" -ge 5 ]; then break; fi
    inv=$inv2
    nodes=$nodes2
    inv2=$inv3
  done
  printf '%s\t%s\t%s\t%s\t%s\n' "$inv" "$inv2" "$inv3" "$nodes" "$nodes2"
}

read_full_census() (
  local source_api=rest live_rc=3 live
  # Subshell variables remain available to cleanup if Bash unwinds the function on an abort.
  reader_binary=''
  reader_finished=0
  # shellcheck disable=SC2329 # Invoked by the subshell's EXIT trap.
  cleanup_draft_reader() {
    local rc=$?
    if [ -n "${reader_binary:-}" ]; then rm -f -- "$reader_binary" || rc=2; fi
    if [ "${reader_finished:-0}" != 1 ] && [ "$rc" -eq 0 ]; then
      echo 'lane-draft-count: reader stopped before completion — UNKNOWN' >&2
      rc=2
    fi
    exit "$rc"
  }
  if [ -z "$FORGE_READ" ]; then
    # shellcheck source=go-helper-build.sh
    . "$HERE/go-helper-build.sh" || unknown "could not load the forge reader builder"
    reader_binary=$(mktemp "${TMPDIR:-/tmp}/lane-draft-reader.XXXXXX") || unknown "could not allocate the forge reader"
    trap cleanup_draft_reader EXIT
    if ! go_helper_build "$HERE/forge-read-go" "$reader_binary" .; then
      echo 'lane-draft-count: could not build the forge reader — UNKNOWN' >&2
      return 2
    fi
    FORGE_READ=$reader_binary
  fi
  if jq -e 'all(.[].graphql[].login; type == "string" and length > 0)' <<<"$lanes" >/dev/null; then
    source_api=graphql
    live_rc=0
    live=$(read_live read_graphql_drafts) || live_rc=$?
  fi
  if [ "$live_rc" -eq 3 ]; then
    source_api=rest
    live_rc=0
    live=$(read_live read_rest_drafts) || live_rc=$?
  fi
  [ "$live_rc" -eq 0 ] || return "$live_rc"
  reader_finished=1
  printf '%s\t%s\n' "$source_api" "$live"
)

source_api=rest
if [ -n "${LANE_DRAFTS_JSON:-}" ]; then
  nodes=$(jq -ec 'select(type == "array") | sort_by(.id)' "$LANE_DRAFTS_JSON" 2>/dev/null) || unknown "fixture is not a JSON array"
  nodes2=$(jq -ec 'select(type == "array") | sort_by(.id)' "${LANE_DRAFTS_JSON_2:-$LANE_DRAFTS_JSON}" 2>/dev/null) || unknown "second fixture is not a JSON array"
  inv=$(jq -nc --arg e "${LANE_REPOS_EXPECTED:-}" --arg v "${LANE_REPOS_VISIBLE:-}" '{expected: $e, visible: $v}')
  inv2=$(jq -nc --arg e "${LANE_REPOS_EXPECTED_2:-${LANE_REPOS_EXPECTED:-}}" --arg v "${LANE_REPOS_VISIBLE_2:-${LANE_REPOS_VISIBLE:-}}" '{expected: $e, visible: $v}')
  inv3=$(jq -nc --arg e "${LANE_REPOS_EXPECTED_2:-${LANE_REPOS_EXPECTED:-}}" --arg v "${LANE_REPOS_VISIBLE_3:-${LANE_REPOS_VISIBLE_2:-${LANE_REPOS_VISIBLE:-}}}" '{expected: $e, visible: $v}')
else
  live=$(read_full_census) || {
    echo "verdict=UNKNOWN"
    exit 2
  }
  IFS=$'\t' read -r source_api inv inv2 inv3 nodes nodes2 <<<"$live"
fi

jq -e '.[0] == .[1] and .[1] == .[2]' <<<"[$inv,$inv2,${inv3:-$inv2}]" >/dev/null ||
  unknown "the organisation's repositories changed while the drafts were being read"
coverage=$(jq -er '[.expected, .visible] | @tsv' <<<"$inv") || unknown "could not read repository coverage"
IFS=$'\t' read -r repos_expected repos_visible <<<"$coverage"
if ! is_count "$repos_expected" || ! is_count "$repos_visible"; then
  unknown "repository coverage is not a number"
fi
[ "$repos_visible" -eq "$repos_expected" ] || unknown "the credential sees $repos_visible of $repos_expected organisation repositories"

jq -e 'length == ([.[].id] | unique | length)' <<<"$nodes" >/dev/null ||
  unknown "could not prove each draft was read once"
jq -e '.[0] == .[1]' <<<"[$nodes,$nodes2]" >/dev/null ||
  unknown "two full reads disagree on the open drafts — one opened, closed, converted or was renamed while being read"

summary=$(jq -er --arg api "$source_api" --arg lane "$LANE" '
  def registered($instance):
    .author as $author
    | if $api == "graphql" then any($instance.graphql[]; .login == $author.login and .kind == $author.kind)
      else any($instance.rest[]; . == $author.login) end;
  .[0] as $nodes | ($nodes | length) as $total
  | [.[1][] as $instance | {ns: $instance.ns, n: ([$nodes[] | select(.isCrossRepository != true
      and ((.headRefName // "") | startswith($instance.ns + "/"))
      and registered($instance))] | length)}]
  | [(map(" \(.ns)=\(.n)") | join("")),
     (.[] | select(.ns == $lane) | .n), ($total - (map(.n) | add)), $total]
  | @tsv' <<<"[$nodes,$lanes]") || unknown "could not attribute the open drafts"
IFS=$'\t' read -r counts mine other total <<<"$summary"
if ! is_count "$mine" || ! is_count "$other" || ! is_count "$total"; then unknown "draft totals are malformed"; fi

echo "open_drafts:${counts} other=${other} total=${total}"
if [ "$mine" -gt "$CAP" ]; then
  echo "lane=$LANE drafts=$mine cap=$CAP verdict=OVER"
  exit 1
fi
echo "lane=$LANE drafts=$mine cap=$CAP verdict=WITHIN"
