#!/usr/bin/env bash
#
# maintainer-comments-open.sh — list what the maintainer wrote and nobody has marked as handled.
#
# A run reads his comments when it starts. One written during the run was merged over without an
# answer, and no later run could tell it from a comment that had been dealt with. The mark is the
# 👀 reaction by one of our own accounts, set once the wish is on the work or has its own issue.
# He sees it on his comment, and it sends him no notification.
#
# Usage:
#   bash maintainer-comments-open.sh [--days <1-7>]     every pull request and issue changed in the
#                                                       last days (default 2), merged and closed too
#   bash maintainer-comments-open.sh <owner>/<repo> <n> one pull request or issue: before a merge
#
# Output: the rows of maintainer-comment-candidates.sh that lack the mark, then one closing line
#   MAINTAINER-COMMENTS open=<n> handled=<n> items=<n>
# Left out: a comment that is only a request to a review bot (`@codex review`), and one that ends with
# the signature line of an interactive session, which wrote it on his behalf.
#
# Mark one as handled (the id is the number at the end of its link):
#   …#issuecomment-<id>  gh api -X POST repos/<owner>/<repo>/issues/comments/<id>/reactions -f content=eyes
#   …#discussion_r<id>   gh api -X POST repos/<owner>/<repo>/pulls/comments/<id>/reactions -f content=eyes
# The text of a review has no REST reaction: use the GraphQL mutation addReaction with its node id.
#
# Exit codes:
#   0  a complete read, nothing open
#   1  a complete read, at least one comment is open
#   2  UNKNOWN — usage, or a read that failed or was not complete. Never read this as zero.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
owner="devantler-tech"
maintainer="devantler"
page_items=50     # items per search page
item_comments=100 # comments read per item before the REST fallback

work=""
finished=0
# shellcheck disable=SC2317,SC2329 # Invoked indirectly by the EXIT trap.
cleanup() {
  local rc=$?
  [ -z "${work}" ] || rm -rf -- "${work}"
  if [ "${finished}" != 1 ] && [ "${rc}" -ne 2 ]; then
    echo "maintainer-comments-open: aborted before finishing; reporting UNKNOWN" >&2
    rc=2
  fi
  exit "${rc}"
}
trap cleanup EXIT

die() {
  echo "UNKNOWN $1" >&2
  exit 2
}
usage() {
  sed -n '3,28p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

days=2 repo="" number=""
case "$#" in
0) ;;
2)
  if [ "$1" = "--days" ]; then
    grep -Eq '^[1-7]$' <<<"$2" || usage
    days="$2"
  else
    grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' <<<"$1" || usage
    grep -Eq '^[1-9][0-9]*$' <<<"$2" || usage
    repo="$1" number="$2"
  fi
  ;;
*) usage ;;
esac

work="$(mktemp -d "${TMPDIR:-/tmp}/maintainer-comments-open.XXXXXX")" || die "no temporary directory"
: >"${work}/items"
: >"${work}/inline"

comment_fields="comments(last:${item_comments}){totalCount nodes{id createdAt author{login} body url}}"
review_fields="reviews(last:${item_comments}){totalCount nodes{id createdAt submittedAt author{login} body url}}"
archive_field="repository{isArchived}"
item_fields="__typename ... on PullRequest{url ${archive_field} ${comment_fields} ${review_fields}} ... on Issue{url ${archive_field} ${comment_fields}}"

# iso_day <days ago>: a UTC date, with GNU or BSD date. Counted from the start, so a sweep that
# passes midnight still covers every day.
now="$(date -u +%s)"
iso_day() {
  local at=$((now - $1 * 86400))
  date -u -d "@${at}" +%F 2>/dev/null || date -u -r "${at}" +%F
}

since="0000"
if [ -n "${repo}" ]; then
  # shellcheck disable=SC2016 # GraphQL variables, not shell expansions
  gh api graphql -f owner="${repo%%/*}" -f name="${repo#*/}" -F number="${number}" \
    -f query='query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){issueOrPullRequest(number:$number){'"${item_fields}"'}}}' \
    >"${work}/page" 2>/dev/null || die "read-failed ${repo}#${number}"
  jq -ce '.data.repository.issueOrPullRequest // error("missing")' "${work}/page" >>"${work}/items" 2>/dev/null ||
    die "not-found ${repo}#${number}"
  if [ "$(jq -r '.__typename' "${work}/items")" = PullRequest ]; then
    gh api --paginate "repos/${repo}/pulls/${number}/comments?per_page=100" >"${work}/inline" 2>/dev/null ||
      die "read-failed ${repo}#${number} inline"
  fi
else
  since="$(iso_day "${days}")" || die "no usable date command"
  # One search per day and kind keeps each below the 1000 results that GitHub serves. A review
  # without a comment is found only by its reviewer. Archived repositories are left out below, not
  # by the search: an empty answer with that filter would need a second search to be believed.
  for ((back = days; back >= 0; back--)); do
    day="$(iso_day "${back}")"
    [ "${back}" -gt 0 ] || day=">=${day}"
    for kind in "pr commenter" "issue commenter" "pr reviewed-by"; do
      cursor="" seen=0
      while :; do
        args=(-f "q=org:${owner} is:${kind}:${maintainer} updated:${day}")
        [ -z "${cursor}" ] || args+=(-f "after=${cursor}")
        # shellcheck disable=SC2016 # GraphQL variables, not shell expansions
        gh api graphql "${args[@]}" \
          -f query='query($q:String!,$after:String){search(query:$q,type:ISSUE,first:'"${page_items}"',after:$after){issueCount pageInfo{hasNextPage endCursor} nodes{'"${item_fields}"'}}}' \
          >"${work}/page" 2>/dev/null || die "read-failed ${kind} ${day}"
        jq -ce '.data.search.nodes[]' "${work}/page" >"${work}/nodes" 2>/dev/null || [ "$(jq -r '.data.search.issueCount // "x"' "${work}/page")" = 0 ] ||
          die "malformed ${kind} ${day}"
        cat "${work}/nodes" >>"${work}/items"
        seen=$((seen + $(wc -l <"${work}/nodes")))
        total="$(jq -r '.data.search.issueCount' "${work}/page")"
        [ "$(jq -r '.data.search.pageInfo.hasNextPage' "${work}/page")" = true ] || break
        cursor="$(jq -r '.data.search.pageInfo.endCursor' "${work}/page")"
      done
      # The count moves while people write, so only a clearly short read is a failure.
      [ "${total}" -le 1000 ] && [ "$((seen + page_items))" -gt "${total}" ] ||
        die "truncated ${kind} ${day} read=${seen} total=${total}; use fewer --days"
    done
  done
fi

# Comments on a line of code are listed per repository, so none depends on the search above.
if [ -z "${repo}" ]; then
  jq -sc 'unique_by(.url)[] | select(.repository.isArchived | not)' "${work}/items" >"${work}/page" || die "malformed items"
  mv "${work}/page" "${work}/items"
  gh api --paginate "orgs/${owner}/repos?type=all&per_page=100" >"${work}/page" 2>/dev/null || die "read-failed repositories"
  jq -r '.[] | select(.archived | not) | .full_name' "${work}/page" >"${work}/repos" || die "malformed repositories"
  [ -s "${work}/repos" ] || die "no repositories"
  while IFS= read -r name; do
    gh api --paginate "repos/${name}/pulls/comments?since=${since}T00:00:00Z&per_page=100" >>"${work}/inline" 2>/dev/null ||
      die "read-failed ${name} inline"
  done <"${work}/repos"
fi

# An item with more comments than one page is complete only when the oldest one read is older
# than the window. Reviews are listed by when they were begun, so an older one can still be sent
# today. Everything else goes through REST, which can page.
jq -r --arg since "${since}" 'def cut: .totalCount > (.nodes | length);
  select((.reviews != null and (.reviews | cut)) or (.comments | cut and ((.nodes[0].createdAt // "") >= $since))) | .url' "${work}/items" >"${work}/long" || die "malformed items"
: >"${work}/rest"
while IFS= read -r url; do
  path="$(sed -E 's#^https://github.com/([^/]+/[^/]+)/(pull|issues)/([0-9]+)$#\1 \3#' <<<"${url}")"
  query="per_page=100"
  [ "${since}" = 0000 ] || query="${query}&since=${since}T00:00:00Z"
  gh api --paginate "repos/${path% *}/issues/${path#* }/comments?${query}" >>"${work}/rest" 2>/dev/null ||
    die "read-failed ${url}"
  if [[ "${url}" == */pull/* ]]; then
    gh api --paginate "repos/${path% *}/pulls/${path#* }/reviews?per_page=100" >>"${work}/rest" 2>/dev/null ||
      die "read-failed ${url}"
  fi
done <"${work}/long"

# One list of his comments, each once, in the shape the classifier reads. A review and its comments
# on lines count from when he sent them: they can wait as a draft for days.
jq -s --arg me "${maintainer}" --arg since "${since}" --slurpfile rest "${work}/rest" --slurpfile inline "${work}/inline" '
  ([.[] | (.comments, .reviews | values).nodes[]
     | {id, body, html_url: .url, created_at: (.submittedAt // .createdAt), user: {login: (.author.login // "ghost")}}]
   + [$inline[][] | {id: .node_id, body, html_url, created_at: (.updated_at // .created_at), user: {login: (.user.login // "ghost")},
       review: (if .in_reply_to_id then null else .pull_request_review_id end)}]
   + [$rest[][] | {id: .node_id, body, html_url, created_at: (.created_at // .submitted_at), user: {login: (.user.login // "ghost")}}])
  | map(select(.user.login == $me and .created_at >= $since))
  | map(select((.body // "") | test("^\\s*@(codex|cursor|coderabbitai) ((full|security) )?review\\s*$") | not))
  | map(select((.body // "") | test("((^|\\n)🤖 Generated with|\\s_🤖 Addressed by) \\[Claude Code\\]\\([^)\\n]*\\)_?\\s*$") | not))
  | unique_by(.html_url) | sort_by(.created_at)' "${work}/items" >"${work}/comments" || die "malformed comments"

# An agent's review round discloses itself in the text of the review, not in each comment on a line.
jq -r '.[] | select(.review) | "\(.html_url) \(.review)"' "${work}/comments" >"${work}/parents" || die "malformed comments"
: >"${work}/rounds"
while read -r url review; do
  path="$(sed -E 's#^https://github.com/([^/]+/[^/]+)/pull/([0-9]+).*$#\1/pulls/\2#' <<<"${url}")"
  gh api "repos/${path}/reviews/${review}" >"${work}/page" 2>/dev/null || die "read-failed review ${url}"
  if jq -e '(.body // "") | test("^\\s*> 🤖 Generated by the ")' "${work}/page" >/dev/null; then
    printf '%s\n' "${url}" >>"${work}/rounds"
  fi
done <"${work}/parents"
jq --rawfile rounds "${work}/rounds" '($rounds | split("\n")) as $own | map(select(.html_url | IN($own[]) | not))' \
  "${work}/comments" >"${work}/page" || die "malformed rounds"
mv "${work}/page" "${work}/comments"

items="$(wc -l <"${work}/items" | tr -d ' ')"
if [ "$(jq length "${work}/comments")" = 0 ]; then
  echo "MAINTAINER-COMMENTS open=0 handled=0 items=${items}"
  finished=1
  exit 0
fi

# The classifier decides which of them the maintainer wrote himself: agents post as him too.
"${script_dir}/maintainer-comment-candidates.sh" --input "${work}/comments" >"${work}/rows" || die "the classifier failed"
grep -q '^CANDIDATE-SCAN ' "${work}/rows" || die "the classifier did not finish"
grep '^CANDIDATE-MAINTAINER' "${work}/rows" >"${work}/mine" || true

# The mark counts only from our own accounts: anyone can react on a public repository.
marked() { # marked <comment url>
  local path id
  path="$(sed -E 's#^https://github.com/([^/]+/[^/]+)/.*$#\1#' <<<"$1")"
  id="${1##*[!0-9]}"
  case "$1" in
  *'#issuecomment-'*) path="${path}/issues/comments/${id}" ;;
  *'#discussion_r'*) path="${path}/pulls/comments/${id}" ;;
  *)
    # shellcheck disable=SC2016 # GraphQL variables, not shell expansions
    gh api graphql -f id="$(jq -r --arg url "$1" '.[] | select(.html_url == $url) | .id' "${work}/comments")" \
      -f query='query($id:ID!){node(id:$id){... on Reactable{reactionGroups{content reactors(first:100){nodes{... on User{login} ... on Bot{login}}}}}}}' \
      >"${work}/page" 2>/dev/null || die "read-failed mark $1"
    jq -c '[.data.node.reactionGroups[] | select(.content == "EYES") | .reactors.nodes[] | {user: .}]' "${work}/page" >"${work}/marks" ||
      die "malformed mark $1"
    path=""
    ;;
  esac
  [ -z "${path}" ] || gh api --paginate "repos/${path}/reactions?content=eyes&per_page=100" >"${work}/marks" 2>/dev/null ||
    die "read-failed mark $1"
  jq -s -r 'any(.[][]; .user.login // "" | IN("devantler", "botantler-1", "botantler-2", "botantler-1[bot]", "botantler-2[bot]"))' \
    "${work}/marks" 2>/dev/null || die "malformed mark $1"
}

open=0 handled=0
while IFS= read -r row; do
  mark="$(marked "${row##* }")" || exit 2
  if [ "${mark}" = true ]; then
    handled=$((handled + 1))
  else
    open=$((open + 1))
    printf '%s\n' "${row}"
  fi
done <"${work}/mine"
echo "MAINTAINER-COMMENTS open=${open} handled=${handled} items=${items}"
finished=1
[ "${open}" -eq 0 ]
