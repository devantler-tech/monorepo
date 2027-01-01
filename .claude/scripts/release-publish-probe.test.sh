#!/usr/bin/env bash
# test-inputs: .claude/guides/merge-policy.md
# Tests for release-publish-probe.sh. A stub `gh` on PATH serves an initial scan and selected suite pages.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tool="${here}/release-publish-probe.sh"
tmp="$(mktemp -d)"
mkdir -p "${tmp}/bin"
cat >"${tmp}/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1 $2" = 'api graphql' ]] || exit 1
if [[ "$3" = --paginate ]]; then
  cat "$STUB"
  exit
fi
printf '%s\n' "${!#}" >>"$CALLS"
[[ "$#" = 10 && "$6" = name=tool && "$8" = tagRef=refs/tags/v1.2.0 ]] || exit 1
jq -ce --arg cursor "${!#}" '.[$cursor | ltrimstr("after=")] // empty' "$PAGES"
STUB
chmod +x "${tmp}/bin/gh"

failures=0
# expect <name> <exit code> <text the output must hold> <answer file> [page fixture] [continuation calls]
expect() {
  local out rc=0
  : >"${tmp}/calls"
  out="$(STUB="$4" PAGES="${5:-/dev/null}" CALLS="${tmp}/calls" PATH="${tmp}/bin:${PATH}" bash "${tool}" 2>&1)" || rc=$?
  local calls
  calls="$(wc -l <"${tmp}/calls" | tr -d '[:space:]')"
  if [ "${rc}" = "$2" ] && [ "${calls}" = "${6:-0}" ] && grep -Fq -- "$3" <<<"${out}"; then
    echo "ok   $1"
  else
    echo "FAIL $1: exit ${rc}, continuation calls ${calls}, output: ${out}"
    failures=$((failures + 1))
  fi
}

# suite <branch> <workflow> <conclusion|null> <minute> [workflow ID]
suite() {
  jq -nc --arg b "$1" --arg w "$2" --argjson c "$3" --arg m "$4" --arg workflow "${5:-$2}" \
    '{id:"suite:\($b):\($workflow):\($m)", conclusion:$c, createdAt:"2026-12-24T11:\($m):00Z",
      branch:{name:$b}, workflowRun:{workflow:{id:$workflow, name:$w}}}'
}
# tag <name> <suite…> — a version tag with these runs
tag() {
  local name="$1"
  shift
  printf '%s\n' "$@" | jq -sc --arg name "${name}" \
    '{name:$name, target:{checkSuites:{totalCount:length, suitePage:{hasNextPage:false}, nodes:.}}}'
}
# tags <name> <tag…> — a repository with these tags, newest first, and no release for the newest
tags() {
  local file="${tmp}/$1.json"
  shift
  printf '%s\n' "$@" | jq -s '{data:{organization:{repositories:{totalCount:1, nodes:[
    {name:"cli", latestRelease:{tagName:"v0.9.0", tagCommit:{checkSuites:{totalCount:0, nodes:[]}}}, refs:{nodes:.}}]}}}}' >"${file}"
  printf '%s\n' "${file}"
}
# answer <name> <repository total> <suite total> <suite…> — one released repository and one without
answer() {
  local file="${tmp}/$1.json" repos="$2" total="$3"
  shift 3
  printf '%s\n' "$@" | jq -s --argjson repos "${repos}" --argjson total "${total}" \
    '{data:{organization:{repositories:{totalCount:$repos, nodes:[
      {name:"tool", refs:{nodes:[]}, latestRelease:{tagName:"v1.2.0", tagCommit:{checkSuites:{
        totalCount:$total, suitePage:{hasNextPage:($total > length)}, nodes:.}}}},
      {name:"docs", refs:{nodes:[{name:"nightly", target:{}}]}, latestRelease:null}]}}}}' >"${file}"
  printf '%s\n' "${file}"
}

ok="$(suite v1.2.0 CD '"SUCCESS"' 30)"
red="$(suite v1.2.0 'Publish image and chart' '"FAILURE"' 31)"
app='{"conclusion":null,"createdAt":"2026-12-24T11:30:00Z","branch":{"name":"main"},"workflowRun":null}'

expect "a published release is clean" 0 "RELEASES repos=2 released=1 without-runs=0 failed=0 unknown=0" \
  "$(answer clean 2 2 "${ok}" "${app}")"
expect "a failed publish run is found" 1 "RELEASE tool v1.2.0 FAILED Publish_image_and_chart=FAILURE" \
  "$(answer red 2 2 "${ok}" "${red}")"
expect "a later green run clears it" 0 "failed=0" \
  "$(answer rerun 2 2 "${red}" "$(suite v1.2.0 'Publish image and chart' '"SUCCESS"' 40)")"
expect "an earlier green run does not" 1 "failed=1" \
  "$(answer worse 2 2 "$(suite v1.2.0 'Publish image and chart' '"SUCCESS"' 10)" "${red}")"
expect "another workflow does not clear it" 1 "failed=1" \
  "$(answer other 2 2 "${red}" "$(suite v1.2.0 CD '"SUCCESS"' 50)")"
expect "a failure on the default branch is not the release" 0 "failed=0" \
  "$(answer main 2 2 "${ok}" "$(suite main CI '"FAILURE"' 31)")"
expect "an unfinished run is no failure" 0 "failed=0" \
  "$(answer busy 2 1 "$(suite v1.2.0 CD null 30)")"
expect "a cut list of runs is unknown" 2 "RELEASE tool v1.2.0 UNKNOWN incomplete-runs" \
  "$(answer cut 2 120 "${ok}")"

commit=22c4d6f645fce9253978c8047d16788520a2fb46
truncated="$(answer truncated 2 1 "${red}")"
jq --arg commit "${commit}" '
  .data.organization.repositories.nodes[0].latestRelease.tagCommit |= (.oid = $commit |
    .checkSuites |= (.totalCount = 202 | .suitePage = {hasNextPage:true, endCursor:"second"} |
      .nodes += [range(99) | {id:"first \(.)", conclusion:"SUCCESS", branch:{name:"main"}, workflowRun:null}]))
' "${truncated}" >"${tmp}/truncated-pages.json"
truncated="${tmp}/truncated-pages.json"

jq -n --arg commit "${commit}" --argjson green "$(suite v1.2.0 'Publish image and chart' '"SUCCESS"' 40)" \
  --argjson other "$(suite main CD '"FAILURE"' 50)" '
  def page($nodes; $more; $cursor): {data:{repository:{name:"tool", ref:{name:"v1.2.0", prefix:"refs/tags/",
    target:{oid:$commit, checkSuites:{totalCount:202, suitePage:{hasNextPage:$more,endCursor:$cursor},nodes:$nodes}}}}}};
  {second:page([range(100) | {id:"second \(.)", conclusion:"SUCCESS", branch:null, workflowRun:null}];
    true;"third"), third:page([$green,$other];false;"end")}
' >"${tmp}/pages.json"
expect "a newer successful attempt clears the matching failure after the second page" 0 \
  "without-runs=0 failed=0 unknown=0" "${truncated}" "${tmp}/pages.json" 2

jq '.data.organization.repositories.nodes[0].latestRelease.tagCommit.checkSuites.nodes[0].branch.name = "main"' \
  "${truncated}" >"${tmp}/unrelated-first-page.json"
jq '.third.data.repository.ref.target.checkSuites.nodes[0].conclusion = "TIMED_OUT"' \
  "${tmp}/pages.json" >"${tmp}/later-failure.json"
expect "a failed publishing run beyond the first page is found" 1 "FAILED Publish_image_and_chart=TIMED_OUT" \
  "${tmp}/unrelated-first-page.json" "${tmp}/later-failure.json" 2

jq 'del(.third)' "${tmp}/pages.json" >"${tmp}/missing-page.json"
expect "a missing later page is unknown even with a known earlier failure" 2 "UNKNOWN incomplete-runs" \
  "${truncated}" "${tmp}/missing-page.json" 2
jq '.third.data.repository.ref.target.checkSuites.nodes |= .[:1]' "${tmp}/pages.json" >"${tmp}/partial-page.json"
expect "a short final page is unknown" 2 "UNKNOWN incomplete-runs" \
  "${truncated}" "${tmp}/partial-page.json" 2
jq '.third.data.repository.ref.target.checkSuites.nodes[1].branch = {}' \
  "${tmp}/pages.json" >"${tmp}/missing-branch-name.json"
expect "a suite without a valid branch name makes the continuation unknown" 2 "UNKNOWN incomplete-runs" \
  "${truncated}" "${tmp}/missing-branch-name.json" 2
jq '.third.data.repository.ref.target.checkSuites.nodes[1].conclusion = 42' \
  "${tmp}/pages.json" >"${tmp}/invalid-conclusion.json"
expect "a suite with an invalid conclusion makes the continuation unknown" 2 "UNKNOWN incomplete-runs" \
  "${truncated}" "${tmp}/invalid-conclusion.json" 2
jq '.third.data.repository.ref.target.oid = "12c4d6f645fce9253978c8047d16788520a2fb46"' \
  "${tmp}/pages.json" >"${tmp}/wrong-commit.json"
expect "a page for another commit is unknown" 2 "UNKNOWN incomplete-runs" \
  "${truncated}" "${tmp}/wrong-commit.json" 2
jq '.third.data.repository.ref.name = "v1.1.9"' "${tmp}/pages.json" >"${tmp}/wrong-tag.json"
expect "a page for another tag is unknown" 2 "UNKNOWN incomplete-runs" \
  "${truncated}" "${tmp}/wrong-tag.json" 2
jq '.third.data.repository.ref.target.checkSuites.nodes[0].branch.name = "main"' \
  "${tmp}/pages.json" >"${tmp}/wrong-branch.json"
expect "a success on another branch cannot clear the tag failure" 1 "FAILED Publish_image_and_chart=FAILURE" \
  "${truncated}" "${tmp}/wrong-branch.json" 2
jq '.third.data.repository.ref.target.checkSuites.nodes[0].workflowRun.workflow.id = "another-workflow"' \
  "${tmp}/pages.json" >"${tmp}/wrong-workflow.json"
expect "another workflow with the same name cannot clear the failure" 1 "FAILED Publish_image_and_chart=FAILURE" \
  "${truncated}" "${tmp}/wrong-workflow.json" 2
jq '.third.data.repository.ref.target.checkSuites.nodes[0].conclusion = null' \
  "${tmp}/pages.json" >"${tmp}/pending-attempt.json"
expect "an unfinished newer attempt cannot clear the failure" 1 "FAILED Publish_image_and_chart=FAILURE" \
  "${truncated}" "${tmp}/pending-attempt.json" 2
jq '.third.data.repository.ref.target.checkSuites.nodes[1].id = "second 0"' \
  "${tmp}/pages.json" >"${tmp}/overlapping-page.json"
expect "overlapping pages are unknown" 2 "UNKNOWN incomplete-runs" \
  "${truncated}" "${tmp}/overlapping-page.json" 2
jq '.third.data.repository.ref.target.checkSuites.suitePage.endCursor = "second"' \
  "${tmp}/pages.json" >"${tmp}/repeated-cursor.json"
expect "a repeated suite cursor is unknown" 2 "UNKNOWN incomplete-runs" \
  "${truncated}" "${tmp}/repeated-cursor.json" 2
jq '.data.organization.repositories.nodes[0].latestRelease.tagCommit.checkSuites.totalCount = 501' \
  "${truncated}" >"${tmp}/over-budget.json"
expect "a suite count above the read budget is unknown" 2 "UNKNOWN incomplete-runs" \
  "${tmp}/over-budget.json" "${tmp}/pages.json"
older="$(jq -c '.data.organization.repositories.nodes[0].latestRelease | {name:.tagName, target:.tagCommit}' "${truncated}")"
expect "an older truncated tag needs no continuation when the newest is decisive" 0 "failed=0 unknown=0" \
  "$(tags older-truncated "$(tag v1.3.0 "$(suite v1.3.0 CD '"SUCCESS"' 40)")" "${older}")"

expect "a cut list of repositories is unknown" 2 "UNKNOWN malformed-read" \
  "$(answer cutrepos 101 1 "${ok}")"
expect "a missing run entry is unknown" 2 "RELEASE tool v1.2.0 UNKNOWN incomplete-runs" \
  "$(answer nullrun 2 2 "${ok}" null)"
expect "a release without runs is counted" 0 "without-runs=1" "$(answer without 2 1 "${app}")"
expect "a failed tag without a release is found" 1 "RELEASE cli v1.3.0 FAILED CD=FAILURE" \
  "$(tags tag-red "$(tag v1.3.0 "$(suite v1.3.0 CD '"FAILURE"' 30)")" "$(tag v1.2.0 "${ok}")")"
expect "an unfinished tag leaves the verdict to the one before it" 1 "RELEASE cli v1.2.0 FAILED CD=FAILURE" \
  "$(tags tag-busy "$(tag v1.3.0 "$(suite v1.3.0 CD null 30)")" "$(tag v1.2.0 "$(suite v1.2.0 CD '"FAILURE"' 20)")")"
expect "a failure at an unfinished tag counts at once" 1 "RELEASE cli v1.3.0 FAILED CD=FAILURE" \
  "$(tags tag-both "$(tag v1.3.0 "$(suite v1.3.0 CD '"FAILURE"' 30)" "$(suite v1.3.0 Publish null 30)")")"
expect "a newer tag that worked clears an older failure" 0 "released=1 without-runs=0 failed=0 unknown=0" \
  "$(tags tag-fixed "$(tag v1.3.0 "$(suite v1.3.0 CD '"SUCCESS"' 30)")" "$(tag v1.2.0 "$(suite v1.2.0 CD '"FAILURE"' 20)")")"
expect "tags that are all unfinished are no failure" 0 "released=1 without-runs=0 failed=0 unknown=0" \
  "$(tags tag-allbusy "$(tag v1.3.0 "$(suite v1.3.0 CD null 30)")")"
expect "an annotated tag is read through its commit" 1 "RELEASE cli v1.3.0 FAILED CD=FAILURE" \
  "$(tags tag-annotated "$(tag v1.3.0 "$(suite v1.3.0 CD '"FAILURE"' 30)" | jq -c '.target = {target: .target}')")"
expect "a tag whose runs are missing is unknown" 2 "RELEASE cli v1.3.0 UNKNOWN incomplete-runs" \
  "$(tags tag-empty '{"name":"v1.3.0","target":{}}')"
printf '{"data":{"organization":{"repositories":{"totalCount":1,"nodes":[{"name":"tool","latestRelease":null}]}}}}' >"${tmp}/norefs.json"
expect "a repository without its tags field is unknown" 2 "UNKNOWN malformed-read" "${tmp}/norefs.json"
printf '{"data":{"organization":{"repositories":{"totalCount":1,"nodes":[null]}}}}' >"${tmp}/nullrepo.json"
expect "a missing repository entry is unknown" 2 "UNKNOWN malformed-read" "${tmp}/nullrepo.json"
printf '{"data":{"organization":{"repositories":{"totalCount":1,"nodes":[{"name":"tool"}]}}}}' >"${tmp}/nokey.json"
expect "a repository without its release field is unknown" 2 "UNKNOWN malformed-read" "${tmp}/nokey.json"
printf ' \n' >"${tmp}/blank.json"
expect "a blank answer is unknown" 2 "UNKNOWN empty-read" "${tmp}/blank.json"
printf '{"errors":[{"message":"x"}],"data":null}' >"${tmp}/errors.json"
expect "an error answer is unknown" 2 "UNKNOWN malformed-read" "${tmp}/errors.json"
: >"${tmp}/empty.json"
expect "an empty answer is unknown" 2 "UNKNOWN empty-read" "${tmp}/empty.json"
expect "a failed read is unknown" 2 "UNKNOWN read-failed" "${tmp}/missing.json"

rc=0
PATH="${tmp}/bin:${PATH}" bash "${tool}" --org x >/dev/null 2>&1 || rc=$?
[ "${rc}" = 2 ] || {
  echo "FAIL an argument is a usage error: exit ${rc}"
  failures=$((failures + 1))
}

grep -Fq "\`.claude/scripts/release-publish-probe.sh\`" "${here}/../guides/merge-policy.md" ||
  {
    echo "FAIL the rung 0 guide does not tell a run to use the probe"
    failures=$((failures + 1))
  }

[ "${failures}" = 0 ]
