#!/usr/bin/env bash
# test-inputs: .claude/guides/work-selection.md
# Tests for release-publish-probe.sh. A stub `gh` on PATH serves one GraphQL answer per case.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tool="${here}/release-publish-probe.sh"
tmp="$(mktemp -d)"
mkdir -p "${tmp}/bin"
# shellcheck disable=SC2016 # expanded by the stub
printf '#!/usr/bin/env bash\n[ -f "$STUB" ] || exit 1\ncat "$STUB"\n' >"${tmp}/bin/gh"
chmod +x "${tmp}/bin/gh"

failures=0
# expect <name> <exit code> <text the output must hold> <answer file>
expect() {
  local out rc=0
  out="$(STUB="$4" PATH="${tmp}/bin:${PATH}" bash "${tool}" 2>&1)" || rc=$?
  if [ "${rc}" = "$2" ] && grep -Fq -- "$3" <<<"${out}"; then
    echo "ok   $1"
  else
    echo "FAIL $1: exit ${rc}, output: ${out}"
    failures=$((failures + 1))
  fi
}

# suite <branch> <workflow> <conclusion|null> <minute>
suite() {
  jq -nc --arg b "$1" --arg w "$2" --argjson c "$3" --arg m "$4" \
    '{conclusion:$c, createdAt:"2026-12-24T11:\($m):00Z", branch:{name:$b}, workflowRun:{workflow:{name:$w}}}'
}
# tag <name> <suite…> — a version tag with these runs
tag() {
  local name="$1"
  shift
  printf '%s\n' "$@" | jq -sc --arg name "${name}" '{name:$name, target:{checkSuites:{totalCount:length, nodes:.}}}'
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
      {name:"tool", refs:{nodes:[]}, latestRelease:{tagName:"v1.2.0", tagCommit:{checkSuites:{totalCount:$total, nodes:.}}}},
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

grep -Fq "\`.claude/scripts/release-publish-probe.sh\`" "${here}/../guides/work-selection.md" ||
  {
    echo "FAIL the rung 0 guide does not tell a run to use the probe"
    failures=$((failures + 1))
  }

[ "${failures}" = 0 ]
