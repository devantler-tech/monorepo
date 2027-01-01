#!/usr/bin/env bash
# test-inputs: .claude/guides/** .claude/scripts/comment-disclosure-drift-go/**
# test-inputs: .claude/scripts/go-helper-build.sh .claude/scripts/maintainer-comment-candidates.sh
# test-inputs: .claude/skills/portfolio-maintenance/SKILL.md .github/workflows/ci.yaml AGENTS.md
#
# maintainer-comments-open.test.sh — hermetic proof for maintainer-comments-open.sh (monorepo#5862).
# A stub `gh` on PATH serves canned answers, so no token or network is needed. The classifier is
# the real one: which comment the maintainer wrote himself is its decision, not this test's.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/../.." && pwd)"
tool="${here}/maintainer-comments-open.sh"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/maintainer-comments-open-test.XXXXXX")"
completed=0
# bash 3.2 can report a set -e abort inside an EXIT trap as exit 0, so require completion.
# shellcheck disable=SC2317,SC2329 # Invoked indirectly by the EXIT trap.
on_exit() {
  local status=$?
  rm -rf -- "${tmp}"
  if [ "${completed}" != 1 ]; then
    echo "maintainer-comments-open.test.sh: aborted before finishing; reporting failure rather than a clean pass" >&2
    [ "${status}" != 0 ] || status=1
    exit "${status}"
  fi
}
trap on_exit EXIT
failures=0
checks=0

mkdir -p "${tmp}/bin"
# The stub answers by the shape of the question. A missing answer is a failed read.
cat >"${tmp}/bin/gh" <<'STUB'
#!/usr/bin/env bash
dir="${STUB_DIR:?}"
all="$*"
case "${all}" in
*'node(id:'*) file=reactions-review ;;
*'/reactions?content=eyes&'*) file="${all%%/reactions*}" file="reactions-${file##*/}" ;;
*'issueOrPullRequest('*) file=item ;;
*'search(query:'*)
  file=search-none
  case "${all}" in *" is:$(cat "${dir}/kind"):devantler updated:>=$(cat "${dir}/day" 2>/dev/null)"*) file=search ;; esac
  ;;
*'orgs/devantler-tech/repos?'*) file=repositories ;;
*'/pulls/7/reviews/'*) file="review-${all##*/}" ;;
*'resource(url:'*) file=all-reviews ;;
*'/pulls/7/comments?'*) file=inline ;;
*'/pulls/comments?since='*) file=inline-all ;;
*'/issues/7/comments?'*) file=rest-comments ;;
*) exit 1 ;;
esac
printf '%s\n' "${all}" >>"${dir}/calls"
[ -e "${dir}/${file}" ] || exit 1
cat "${dir}/${file}"
STUB
chmod +x "${tmp}/bin/gh"

url="https://github.com/devantler-tech/monorepo/pull/7"

# comment <id> <login> <created> <body> — one comment as GraphQL returns it.
comment() {
  jq -cn --arg id "$1" --arg login "$2" --arg at "$3" --arg body "$4" --arg url "${url}#issuecomment-$1" \
    '{id: "N\($id)", createdAt: $at, author: {login: $login}, body: $body, url: $url}'
}
# pull <total> — a pull request from the comments on stdin, one per line.
pull() {
  jq -sc --argjson total "$1" --arg url "${url}" \
    '{__typename: "PullRequest", url: $url, comments: {totalCount: $total, nodes: .}, reviews: {totalCount: 0, nodes: []}}'
}
# item <scenario> <total> — the answer for one pull request.
item() {
  mkdir -p "${tmp}/$1"
  pull "$2" | jq -c '{data: {repository: {issueOrPullRequest: .}}}' >"${tmp}/$1/item"
  echo '[]' >"${tmp}/$1/inline"
}
# line_comment <id> <login> <review> <reply to> <body> — one comment on a line of code, as REST lists it.
line_comment() {
  jq -cn --argjson id "$1" --arg login "$2" --argjson review "$3" --argjson reply "$4" --arg body "$5" --arg url "${url}" \
    --arg at "$(date -u +%F)T00:00:01Z" '[{node_id: "L\($id)", body: $body, html_url: "\($url)#discussion_r\($id)",
      created_at: $at, user: {login: $login}, pull_request_review_id: $review}
      + (if $reply then {in_reply_to_id: $reply} else {} end)]'
}
# mark <scenario> <id> <login...> — who put 👀 on one comment, one page of the answer per account.
mark() {
  local file="${tmp}/$1/reactions-$2" login
  shift 2
  echo '[]' >"${file}"
  for login in "$@"; do jq -cn --arg login "${login}" '[{content: "eyes", user: {login: $login}}]' >>"${file}"; done
}

expect() { # expect <label> <scenario> <want-rc> <want-last-line> <args...>
  local label="$1" dir="${tmp}/$2" want_rc="$3" want="$4" rc=0 got
  shift 4
  checks=$((checks + 1))
  STUB_DIR="${dir}" PATH="${tmp}/bin:${PATH}" bash "${tested:-${tool}}" "$@" >"${tmp}/out" 2>"${tmp}/err" || rc=$?
  got="$(tail -1 "${tmp}/out")"
  [ "${want_rc}" != 2 ] || got="$(tail -1 "${tmp}/err")"
  # shellcheck disable=SC2053 # the expected line is a pattern on purpose
  if [ "${rc}" = "${want_rc}" ] && [[ "${got}" == ${want} ]]; then
    echo "ok   ${label}"
  else
    echo "FAIL ${label}: want rc=${want_rc} '${want}', got rc=${rc} '${got}'" >&2
    cat "${tmp}/err" >&2
    failures=$((failures + 1))
  fi
}
one=(devantler-tech/monorepo 7)
wish="Would be cool if this came from a file."

comment 1 devantler 2026-12-29T12:51:05Z "${wish}" | item missed 1
mark missed 1
expect "a comment without the mark is open" missed 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1" "${one[@]}"
checks=$((checks + 1))
if grep -q "^CANDIDATE-MAINTAINER-COMMENT monorepo #7 .*${url}#issuecomment-1\$" "${tmp}/out"; then
  echo "ok   the row names the comment"
else
  echo "FAIL the row does not name the comment: $(cat "${tmp}/out")" >&2
  failures=$((failures + 1))
fi

for login in devantler 'botantler-1[bot]' 'botantler-2[bot]'; do
  comment 1 devantler 2026-12-29T12:51:05Z "${wish}" | item "marked-${login}" 1
  mark "marked-${login}" 1 passer-by "${login}"
  expect "the mark of ${login} counts" "marked-${login}" 0 "MAINTAINER-COMMENTS open=0 handled=1 items=1" "${one[@]}"
done

comment 1 devantler 2026-12-29T12:51:05Z "${wish}" | item stranger 1
mark stranger 1 passer-by botantler-2
expect "a stranger cannot hide a comment, not even with the name of our bot" stranger 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1" "${one[@]}"
# Ablation: accept every account, and the same scenario reads as handled.
mkdir -p "${tmp}/ablated"
cp -R "${here}/comment-disclosure-drift-go" "${here}/go-helper-build.sh" "${here}/maintainer-comment-candidates.sh" "${tmp}/ablated/"
sed 's/| IN("devantler", "botantler-1\[bot\]", "botantler-2\[bot\]"))/| length > 0)/' "${tool}" >"${tmp}/ablated/maintainer-comments-open.sh"
chmod +x "${tmp}/ablated/maintainer-comments-open.sh"
tested="${tmp}/ablated/maintainer-comments-open.sh" expect "ablation: without the account list a stranger hides it" \
  stranger 0 "MAINTAINER-COMMENTS open=0 handled=1 items=1" "${one[@]}"

{
  comment 1 devantler 2026-12-29T12:00:00Z $'> 🤖 Generated by the Agentic Engineer\n\nDone.'
  comment 2 devantler 2026-12-29T12:01:00Z "@codex review"
  comment 3 devantler 2026-12-29T12:02:00Z $'**Live.**\n\n🤖 Generated with [Claude Code](https://claude.com/claude-code)'
  comment 4 devantler 2026-12-29T12:03:00Z 'Fixed in a1b2c3d. _🤖 Addressed by [Claude Code](https://claude.com/claude-code)_'
  comment 5 passer-by 2026-12-29T12:04:00Z "${wish}"
} | item agents 5
expect "agents, bot requests, sessions and others are not him" agents 0 "MAINTAINER-COMMENTS open=0 handled=0 items=1" "${one[@]}"

{
  comment 1 devantler 2026-12-29T12:00:00Z $'> Done.\n>\n> 🤖 Generated with [Claude Code](https://claude.com/claude-code)\n\nThis is not what I meant.'
  comment 2 devantler 2026-12-29T12:01:00Z $'@codex review\n\nAnd please look at the colours.'
  comment 3 devantler 2026-12-29T12:02:00Z "@codex Do not merge this; the mobile layout is broken."
  comment 4 devantler 2026-12-29T12:03:00Z '_🤖 Addressed by [Claude Code](https://claude.com/claude-code)_ But it is not.'
} | item quoted 4
for id in 1 2 3 4; do mark quoted "${id}"; done
expect "a quoted signature or a request with his own words is him" quoted 1 "MAINTAINER-COMMENTS open=4 handled=0 items=1" "${one[@]}"

claude_footer='_Generated by [Claude Code](https://claude.ai/code)_'
codex_footer='> 🤖 Prepared with OpenAI Codex (interactive session)'
comment 1 devantler 2026-12-29T12:00:00Z $'Fixed.\n\n---\n\n'"${claude_footer}" | item claude-footer 1
mark claude-footer 1
expect "a trailing Claude Code signature is skipped" claude-footer 0 "MAINTAINER-COMMENTS open=0 handled=0 items=1" "${one[@]}"
comment 1 devantler 2026-12-29T12:00:00Z $'Fixed.\r\n\r\n'"${codex_footer}"$'\r\n' | item codex-footer 1
mark codex-footer 1
expect "a trailing interactive Codex signature is skipped" codex-footer 0 "MAINTAINER-COMMENTS open=0 handled=0 items=1" "${one[@]}"

{
  comment 1 devantler 2026-12-29T12:00:00Z $'Please check this quote:\n\n> '"${claude_footer}"
  comment 2 devantler 2026-12-29T12:01:00Z $'Please check this nested quote:\n\n> '"${codex_footer}"
  comment 3 devantler 2026-12-29T12:02:00Z "${claude_footer}"$'\n\nPlease make another change.'
  comment 4 devantler 2026-12-29T12:03:00Z "${codex_footer}"$'\n\nPlease make another change.'
  comment 5 devantler 2026-12-29T12:04:00Z "${claude_footer} is the current wording."
  comment 6 devantler 2026-12-29T12:05:00Z "${codex_footer} is the current wording."
  comment 7 devantler 2026-12-29T12:06:00Z "Please remove ${claude_footer}"
  comment 8 devantler 2026-12-29T12:07:00Z "Please remove ${codex_footer}"
} | item footer-examples 8
for id in 1 2 3 4 5 6 7 8; do mark footer-examples "${id}"; done
expect "quoted and inline footers and footers followed by prose stay open" \
  footer-examples 1 "MAINTAINER-COMMENTS open=8 handled=0 items=1" "${one[@]}"

# Comments on a line of code: not among the comments of the pull request, and not in the text of a review.
passed() { comment 9 passer-by 2026-12-29T12:00:00Z "Fine." | item "$1" 1; }
passed line
line_comment 5 devantler 70 null "This must stay." >"${tmp}/line/inline"
echo '{"body":""}' >"${tmp}/line/review-70"
mark line 5
expect "a comment on a line of code is him" line 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1" "${one[@]}"
mark line 5 'botantler-1[bot]'
expect "the mark works on a comment on a line" line 0 "MAINTAINER-COMMENTS open=0 handled=1 items=1" "${one[@]}"
rm "${tmp}/line/review-70"
expect "a failed read of its review is UNKNOWN" line 2 "UNKNOWN read-failed review*" "${one[@]}"
rm "${tmp}/line/inline"
expect "a failed read of the comments on lines is UNKNOWN" line 2 "UNKNOWN read-failed*inline" "${one[@]}"
passed reply
line_comment 6 devantler 71 5 "No, keep it." >"${tmp}/reply/inline"
mark reply 6
expect "a reply in a thread is him" reply 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1" "${one[@]}"
passed round
line_comment 7 devantler 72 null "This misses a case." >"${tmp}/round/inline"
jq -cn '{body: "> 🤖 Generated by the Agentic Engineer\n\nLocal review."}' >"${tmp}/round/review-72"
expect "a line of an agent's review round is not him" round 0 "MAINTAINER-COMMENTS open=0 handled=0 items=1" "${one[@]}"

mkdir -p "${tmp}/review"
jq -cn --arg url "${url}" '{data: {repository: {issueOrPullRequest: {__typename: "PullRequest", url: $url,
  comments: {totalCount: 0, nodes: []}, reviews: {totalCount: 1, nodes: [{id: "R1", createdAt: "2026-12-29T12:00:00Z",
  author: {login: "devantler"}, body: "Do not merge this.", url: "\($url)#pullrequestreview-1"}]}}}}}' >"${tmp}/review/item"
echo '[]' >"${tmp}/review/inline"
echo '{"data":{"node":{"reactionGroups":[{"content":"EYES","reactors":{"nodes":[{"__typename":"User","login":"passer-by"}]}}]}}}' >"${tmp}/review/reactions-review"
expect "the text of a review counts too" review 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1" "${one[@]}"
echo '{"data":{"node":{"reactionGroups":[{"content":"EYES","reactors":{"nodes":[{"__typename":"User","login":"botantler-2"}]}}]}}}' >"${tmp}/review/reactions-review"
expect "a person with the name of our bot can't mark it" review 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1" "${one[@]}"
echo '{"data":{"node":{"reactionGroups":[{"content":"EYES","reactors":{"nodes":[{"__typename":"Bot","login":"botantler-2"}]}}]}}}' >"${tmp}/review/reactions-review"
expect "and can be marked" review 0 "MAINTAINER-COMMENTS open=0 handled=1 items=1" "${one[@]}"

# More comments than one page: the older ones come through REST, or the read is not complete.
comment 2 passer-by 2026-12-29T12:00:00Z "Later." | item long 2
jq -cn --arg url "${url}" --arg body "${wish}" '[{node_id: "N1", body: $body, html_url: "\($url)#issuecomment-1",
  created_at: "2026-12-29T11:00:00Z", updated_at: "2026-12-29T11:00:00Z", user: {login: "devantler"}}]' >"${tmp}/long/rest-comments"
mark long 1
expect "a page that is missing makes the read incomplete" long 2 "UNKNOWN read-failed*" "${one[@]}"
echo '{"data":{"resource":{"reviews":{"nodes":[]}}}}' >"${tmp}/long/all-reviews"
expect "a comment before the last page is found" long 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1" "${one[@]}"

# An issue has no reviews at all.
mkdir -p "${tmp}/issue"
jq -c '.data.repository.issueOrPullRequest |= (del(.reviews) | .__typename = "Issue" | .url |= sub("/pull/"; "/issues/"))' \
  "${tmp}/long/item" >"${tmp}/issue/item"
jq -c '.[0].html_url |= sub("/pull/"; "/issues/")' "${tmp}/long/rest-comments" >"${tmp}/issue/rest-comments"
mark issue 1
expect "a comment before the last page of an issue is found" issue 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1" "${one[@]}"

mkdir -p "${tmp}/failed" "${tmp}/gone"
expect "a failed read is UNKNOWN" failed 2 "UNKNOWN read-failed*" "${one[@]}"
echo '{"data":{"repository":{"issueOrPullRequest":null}}}' >"${tmp}/gone/item"
expect "a number that does not exist is UNKNOWN" gone 2 "UNKNOWN not-found*" "${one[@]}"
comment 1 devantler 2026-12-29T12:51:05Z "${wish}" | item no-reactions 1
expect "a failed read of the marks is UNKNOWN" no-reactions 2 "UNKNOWN read-failed mark*" "${one[@]}"

# The sweep over every repository.
today="$(date -u +%F)"
sweep() { # sweep <scenario> <issueCount> [<kind of search that finds it>] — the pull request changed today
  mkdir -p "${tmp}/$1"
  printf '%s' "${today}" >"${tmp}/$1/day"
  printf '%s' "${3:-pr commenter}" >"${tmp}/$1/kind"
  echo '{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}' >"${tmp}/$1/search-none"
  pull 1 | jq -c --argjson count "$2" '{data: {search: {issueCount: $count, pageInfo: {hasNextPage: false, endCursor: null}, nodes: [.]}}}' \
    >"${tmp}/$1/search"
  echo '[{"full_name":"devantler-tech/monorepo","archived":false},{"full_name":"devantler-tech/old","archived":true}]' >"${tmp}/$1/repositories"
  echo '[]' >"${tmp}/$1/inline-all"
}
comment 1 devantler "${today}T00:00:01Z" "${wish}" | sweep all 1
mark all 1
expect "the sweep finds it wherever it is" all 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1"
checks=$((checks + 1))
if [ "$(grep -c 'search(query:' "${tmp}/all/calls")" = 9 ] && ! grep -Eq 'is:open|archived:' "${tmp}/all/calls"; then
  echo "ok   the sweep covers three days, comments and reviews, every state, with no archive filter"
else
  echo "FAIL the sweep asked: $(cat "${tmp}/all/calls")" >&2
  failures=$((failures + 1))
fi
checks=$((checks + 1))
if grep -q 'repos/devantler-tech/monorepo/pulls/comments' "${tmp}/all/calls" && ! grep -q 'devantler-tech/old' "${tmp}/all/calls"; then
  echo "ok   the sweep reads the comments on lines of every repository that is not archived"
else
  echo "FAIL the sweep asked: $(cat "${tmp}/all/calls")" >&2
  failures=$((failures + 1))
fi
line_comment 8 devantler 73 5 "Please keep this." >"${tmp}/all/inline-all"
mark all 8
expect "the sweep finds a comment on a line" all 1 "MAINTAINER-COMMENTS open=2 handled=0 items=1"
rm "${tmp}/all/inline-all"
expect "a repository that can't be read is UNKNOWN" all 2 "UNKNOWN read-failed*inline"
comment 1 devantler "${today}T00:00:01Z" "${wish}" | sweep reviewed 1 "pr reviewed-by"
mark reviewed 1
expect "a pull request that he only reviewed is found" reviewed 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1"
comment 1 devantler "${today}T00:00:01Z" "${wish}" | sweep archived 1
jq -c '.data.search.nodes[0].repository.isArchived = true' "${tmp}/archived/search" >"${tmp}/archived/next"
mv "${tmp}/archived/next" "${tmp}/archived/search"
expect "a comment in an archived repository is not work" archived 0 "MAINTAINER-COMMENTS open=0 handled=0 items=0"
# A review and its comments on lines, begun long ago and sent today.
comment 1 passer-by "${today}T00:00:01Z" "Fine." | sweep draft 1
jq -c --arg at "${today}T00:00:02Z" --arg url "${url}" '.data.search.nodes[0].reviews = {totalCount: 1, nodes: [{id: "R1",
  createdAt: "2020-01-01T00:00:00Z", submittedAt: $at, author: {login: "devantler"}, body: "Please wait.",
  url: "\($url)#pullrequestreview-1"}]}' "${tmp}/draft/search" >"${tmp}/draft/next"
mv "${tmp}/draft/next" "${tmp}/draft/search"
echo '{"data":{"node":{"reactionGroups":[]}}}' >"${tmp}/draft/reactions-review"
expect "a review counts from when he sent it" draft 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1"
line_comment 9 devantler 74 null "Not here." |
  jq -c '.[0].updated_at = .[0].created_at | .[0].created_at = "2020-01-01T00:00:00Z"' >"${tmp}/draft/inline-all"
echo '{"body":""}' >"${tmp}/draft/review-74"
mark draft 9
expect "and so does its comment on a line" draft 1 "MAINTAINER-COMMENTS open=2 handled=0 items=1"
jq -c '.data.search.nodes[0].reviews |= (.totalCount = 2 | .nodes[0].submittedAt = "2020-01-01T00:00:00Z")' "${tmp}/draft/search" >"${tmp}/draft/next"
mv "${tmp}/draft/next" "${tmp}/draft/search"
expect "reviews beyond one page are always read" draft 2 "UNKNOWN read-failed*"
# Old text that he edited today: a comment, the text of a review, and a comment before the last page.
comment 1 devantler 2020-01-01T00:00:00Z "${wish}" | jq -c --arg at "${today}T00:00:01Z" '.lastEditedAt = $at' | sweep edited 1
mark edited 1
expect "a comment counts from his last edit" edited 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1"
jq -c --arg at "${today}T00:00:02Z" --arg url "${url}" '.data.search.nodes[0].reviews = {totalCount: 1, nodes: [{id: "R1",
  createdAt: "2020-01-01T00:00:00Z", submittedAt: "2020-01-01T00:00:00Z", lastEditedAt: $at, author: {login: "devantler"},
  body: "Please wait.", url: "\($url)#pullrequestreview-1"}]}' "${tmp}/edited/search" >"${tmp}/edited/next"
mv "${tmp}/edited/next" "${tmp}/edited/search"
echo '{"data":{"node":{"reactionGroups":[]}}}' >"${tmp}/edited/reactions-review"
expect "and so does a review" edited 1 "MAINTAINER-COMMENTS open=2 handled=0 items=1"
comment 2 passer-by 2020-01-02T00:00:00Z "Later." | sweep before 1
jq -c '.data.search.nodes[0].comments.totalCount = 2' "${tmp}/before/search" >"${tmp}/before/next"
mv "${tmp}/before/next" "${tmp}/before/search"
jq -c --arg at "${today}T00:00:01Z" '.[0] |= (.created_at = "2020-01-01T00:00:00Z" | .updated_at = $at)' \
  "${tmp}/long/rest-comments" >"${tmp}/before/rest-comments"
cp "${tmp}/long/all-reviews" "${tmp}/before/all-reviews"
mark before 1
expect "an edited comment before the last page is found" before 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1"
# Two pages of reviews: the first one he edited today.
jq -cn --arg at "${today}T00:00:02Z" --arg url "${url}" '{data: {resource: {reviews: {nodes: [{id: "R1", createdAt: "2020-01-01T00:00:00Z",
  submittedAt: "2020-01-01T00:00:00Z", lastEditedAt: $at, author: {login: "devantler"}, body: "Please wait.",
  url: "\($url)#pullrequestreview-1"}]}}}}' >"${tmp}/before/first"
cat "${tmp}/before/first" "${tmp}/long/all-reviews" >"${tmp}/before/all-reviews"
echo '{"data":{"node":{"reactionGroups":[]}}}' >"${tmp}/before/reactions-review"
expect "and so is an edited review" before 1 "MAINTAINER-COMMENTS open=2 handled=0 items=1"
echo '{"data":{"resource":null}}' >"${tmp}/before/all-reviews"
expect "reviews that can't be read are UNKNOWN" before 2 "UNKNOWN malformed reviews*"
# Midnight passes during the sweep: every later question for the time gets the next day.
mkdir -p "${tmp}/clock"
cat >"${tmp}/clock/date" <<'CLOCK'
#!/usr/bin/env bash
real=/bin/date
case "$*" in *@* | *' -r '*) exec "${real}" "$@" ;; esac
[ "$*" = "-u +%s" ] || exit 1
[ ! -e "${STUB_DIR}/late" ] || exit 1
: >"${STUB_DIR}/late"
exec "${real}" "$@"
CLOCK
chmod +x "${tmp}/clock/date"
comment 1 devantler "${today}T00:00:01Z" "${wish}" | sweep midnight 1
mark midnight 1
PATH="${tmp}/clock:${PATH}" expect "the time is read once" midnight 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1"
comment 1 devantler 2020-01-01T00:00:00Z "${wish}" | sweep old 1
expect "an old comment on a changed item is not listed again" old 0 "MAINTAINER-COMMENTS open=0 handled=0 items=1"
comment 1 devantler "${today}T00:00:01Z" "${wish}" | sweep many 1001
expect "more results than GitHub serves is UNKNOWN" many 2 "UNKNOWN truncated*" --days 1
rm "${tmp}/old/search-none"
expect "one failed search is UNKNOWN" old 2 "UNKNOWN read-failed*"

for args in "devantler-tech/monorepo" "monorepo 7" "devantler-tech/monorepo 0" "--days 0" "--days 8" "a/b 1 2"; do
  # shellcheck disable=SC2086 # word-splitting the canned argument list is the point
  expect "usage refused: ${args}" missed 2 "*" ${args}
done

# The run procedure starts with the sweep, and the merge preflight names the single read.
for file in .claude/skills/portfolio-maintenance/SKILL.md .claude/guides/merge-policy.md; do
  checks=$((checks + 1))
  if grep -Fq 'maintainer-comments-open.sh' "${root}/${file}"; then
    echo "ok   ${file} names the command"
  else
    echo "FAIL ${file} does not name the command" >&2
    failures=$((failures + 1))
  fi
done

completed=1
echo "maintainer-comments-open.test.sh: ${checks} checks, ${failures} failures"
[ "${failures}" -eq 0 ]
