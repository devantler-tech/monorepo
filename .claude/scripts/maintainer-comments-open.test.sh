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
*'nodes(ids:'*) file=reactions ;;
*'issueOrPullRequest('*) file=item ;;
*'search(query:'*)
  file=search-none
  case "${all}" in *'is:pr '*"updated:$(cat "${dir}/day" 2>/dev/null)"*) file=search ;; esac
  ;;
*'/reviews?'*) file=rest-reviews ;;
*'/comments?'*) file=rest-comments ;;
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
}
# mark <scenario> <id> <content> <login> — a reaction on one comment.
mark() {
  jq -cn --arg url "${url}#issuecomment-$2" --arg content "$3" --arg login "$4" \
    '{data: {nodes: [{url: $url, reactionGroups: [{content: $content, reactors: {nodes: [{login: $login}]}}]}]}}' \
    >"${tmp}/$1/reactions"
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
mark missed 1 THUMBS_UP devantler
expect "a comment without the mark is open" missed 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1" "${one[@]}"
checks=$((checks + 1))
if grep -q "^CANDIDATE-MAINTAINER-COMMENT monorepo #7 .*${url}#issuecomment-1\$" "${tmp}/out"; then
  echo "ok   the row names the comment"
else
  echo "FAIL the row does not name the comment: $(cat "${tmp}/out")" >&2
  failures=$((failures + 1))
fi

for login in devantler botantler-1 botantler-2; do
  comment 1 devantler 2026-12-29T12:51:05Z "${wish}" | item "marked-${login}" 1
  mark "marked-${login}" 1 EYES "${login}"
  expect "the mark of ${login} counts" "marked-${login}" 0 "MAINTAINER-COMMENTS open=0 handled=1 items=1" "${one[@]}"
done

comment 1 devantler 2026-12-29T12:51:05Z "${wish}" | item stranger 1
mark stranger 1 EYES passer-by
expect "a stranger cannot hide a comment" stranger 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1" "${one[@]}"
# Ablation: accept every account, and the same scenario reads as handled.
mkdir -p "${tmp}/ablated"
cp -R "${here}/comment-disclosure-drift-go" "${here}/go-helper-build.sh" "${here}/maintainer-comment-candidates.sh" "${tmp}/ablated/"
sed 's/| IN("devantler", "botantler-1", "botantler-2")/| length > 0/' "${tool}" >"${tmp}/ablated/maintainer-comments-open.sh"
chmod +x "${tmp}/ablated/maintainer-comments-open.sh"
tested="${tmp}/ablated/maintainer-comments-open.sh" expect "ablation: without the account list a stranger hides it" \
  stranger 0 "MAINTAINER-COMMENTS open=0 handled=1 items=1" "${one[@]}"

{
  comment 1 devantler 2026-12-29T12:00:00Z $'> 🤖 Generated by the Agentic Engineer\n\nDone.'
  comment 2 devantler 2026-12-29T12:01:00Z "@codex review"
  comment 3 devantler 2026-12-29T12:02:00Z $'**Live.**\n\n🤖 Generated with [Claude Code](https://claude.com/claude-code)'
  comment 4 passer-by 2026-12-29T12:03:00Z "${wish}"
} | item agents 4
expect "agents, bot requests, sessions and others are not him" agents 0 "MAINTAINER-COMMENTS open=0 handled=0 items=1" "${one[@]}"

{
  comment 1 devantler 2026-12-29T12:00:00Z $'> Done.\n>\n> 🤖 Generated with [Claude Code](https://claude.com/claude-code)\n\nThis is not what I meant.'
  comment 2 devantler 2026-12-29T12:01:00Z $'@codex review\n\nAnd please look at the colours.'
} | item quoted 2
mark quoted 9 EYES devantler
expect "a quoted signature or a request with his own words is him" quoted 1 "MAINTAINER-COMMENTS open=2 handled=0 items=1" "${one[@]}"

mkdir -p "${tmp}/review"
jq -cn --arg url "${url}" '{data: {repository: {issueOrPullRequest: {__typename: "PullRequest", url: $url,
  comments: {totalCount: 0, nodes: []}, reviews: {totalCount: 1, nodes: [{id: "R1", createdAt: "2026-12-29T12:00:00Z",
  author: {login: "devantler"}, body: "Do not merge this.", url: "\($url)#pullrequestreview-1"}]}}}}}' >"${tmp}/review/item"
mark review 1 EYES devantler
expect "the text of a review counts too" review 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1" "${one[@]}"

# More comments than one page: the older ones come through REST, or the read is not complete.
comment 2 passer-by 2026-12-29T12:00:00Z "Later." | item long 2
jq -cn --arg url "${url}" --arg body "${wish}" '[{node_id: "N1", body: $body, html_url: "\($url)#issuecomment-1",
  created_at: "2026-12-29T11:00:00Z", user: {login: "devantler"}}]' >"${tmp}/long/rest-comments"
mark long 9 EYES devantler
expect "a page that is missing makes the read incomplete" long 2 "UNKNOWN read-failed*" "${one[@]}"
echo '[]' >"${tmp}/long/rest-reviews"
expect "a comment before the last page is found" long 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1" "${one[@]}"

mkdir -p "${tmp}/failed" "${tmp}/gone"
expect "a failed read is UNKNOWN" failed 2 "UNKNOWN read-failed*" "${one[@]}"
echo '{"data":{"repository":{"issueOrPullRequest":null}}}' >"${tmp}/gone/item"
expect "a number that does not exist is UNKNOWN" gone 2 "UNKNOWN not-found*" "${one[@]}"
comment 1 devantler 2026-12-29T12:51:05Z "${wish}" | item no-reactions 1
expect "a failed read of the marks is UNKNOWN" no-reactions 2 "UNKNOWN read-failed reactions" "${one[@]}"

# The sweep over every repository.
today="$(date -u +%F)"
sweep() { # sweep <scenario> <issueCount> — the item's pull request changed today
  mkdir -p "${tmp}/$1"
  printf '%s' "${today}" >"${tmp}/$1/day"
  echo '{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}' >"${tmp}/$1/search-none"
  pull 1 | jq -c --argjson count "$2" '{data: {search: {issueCount: $count, pageInfo: {hasNextPage: false, endCursor: null}, nodes: [.]}}}' \
    >"${tmp}/$1/search"
}
comment 1 devantler "${today}T00:00:01Z" "${wish}" | sweep all 1
mark all 9 EYES devantler
expect "the sweep finds it wherever it is" all 1 "MAINTAINER-COMMENTS open=1 handled=0 items=1"
checks=$((checks + 1))
if [ "$(grep -c 'search(query:' "${tmp}/all/calls")" = 6 ] && ! grep -q 'is:open' "${tmp}/all/calls"; then
  echo "ok   the sweep covers three days, both kinds and every state"
else
  echo "FAIL the sweep asked: $(cat "${tmp}/all/calls")" >&2
  failures=$((failures + 1))
fi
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
