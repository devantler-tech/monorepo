#!/usr/bin/env bash
# release-publish-probe.sh — did the newest release of every devantler-tech repository get published?
#
# WHY THIS EXISTS
#   A GitHub release appears even when the workflow its tag starts fails, and then nobody can install
#   that version. bookkeeper v1.1.4 and v1.2.0 had no image or chart, and no run noticed
#   (devantler-tech/bookkeeper#143). main-head-rung0-probe.sh reads the head of the default branch, so
#   it loses sight of the failure as soon as the next commit lands.
#   KSail creates its release only after every build worked, so there a failure leaves a tag without a
#   release. Five in a row failed unseen while this probe read releases only (#5878). It reads tags.
#   Busy release commits can have more check suites than the initial scan returns (#5742).
#
# USAGE
#   release-publish-probe.sh
#   Costs one GraphQL request for every ten repositories, plus up to four more per truncated tag.
#   Reads only.
#
# OUTPUT
#   RELEASE <repo> <tag> FAILED <workflow>=<conclusion>   one line per failed workflow
#   RELEASE <repo> <tag> UNKNOWN <reason>
#   RELEASES repos=<n> released=<n> without-runs=<n> failed=<n> unknown=<n>
#   `without-runs` counts releases whose tag started no workflow. That is normal for a repository
#   that publishes nothing but the release itself.
#   Only a newer success from the same workflow at the tag clears an earlier failure.
#   The newest version tag is judged. While its runs are unfinished and none has failed, the tag before
#   it is, for up to five tags. A repository without version tags is judged by its latest release.
#
# EXIT CODES
#   0  no newest release has a failed workflow
#   1  at least one has
#   2  UNKNOWN: a failed, partial or malformed read, or a usage error
set -euo pipefail

[ "$#" = 0 ] || {
  sed -n '/^# USAGE$/,/^# OUTPUT$/p' "$0" | sed '$d' >&2
  exit 2
}

max_suite_pages=5
# Leave the repository connection as the only pageInfo encountered by gh --paginate.
suite_fields='totalCount suitePage:pageInfo{hasNextPage endCursor} nodes{
  id conclusion createdAt branch{name} workflowRun{workflow{id name}}}'
# shellcheck disable=SC2016 # GraphQL, not shell
query='query($endCursor:String){organization(login:"devantler-tech"){repositories(
  first:10,after:$endCursor,isArchived:false){totalCount pageInfo{hasNextPage endCursor} nodes{
  name latestRelease{tagName tagCommit{...runs}}
  refs(refPrefix:"refs/tags/",first:5,orderBy:{field:TAG_COMMIT_DATE,direction:DESC}){nodes{
    name target{... on Commit{...runs} ... on Tag{target{... on Commit{...runs}}}}}}}}}}
fragment runs on Commit{oid checkSuites(first:100){'"${suite_fields}"'}}'

# Resolve the same fully qualified tag on each page so a moved tag cannot supply its suites.
# shellcheck disable=SC2016 # GraphQL, not shell
suite_query='query($name:String!,$tagRef:String!,$after:String!){repository(owner:"devantler-tech",name:$name){
  name ref(qualifiedName:$tagRef){name prefix target{...runs ... on Tag{target{...runs}}}}
}}
fragment runs on Commit{oid checkSuites(first:100,after:$after){'"${suite_fields}"'}}'

unknown() {
  echo "RELEASES UNKNOWN $1"
  exit 2
}

read_more_suites() {
  local candidate="$1" repo tag oid suites cursor page response
  repo="$(jq -er '.repo' <<<"${candidate}")" || return 1
  tag="$(jq -er '.tag' <<<"${candidate}")" || return 1
  oid="$(jq -er '.oid' <<<"${candidate}")" || return 1
  suites="$(jq -ce '.runs + {cursors:[.runs.suitePage.endCursor]}' <<<"${candidate}")" || return 1
  for ((page = 2; page <= max_suite_pages; page++)); do
    cursor="$(jq -er '.suitePage.endCursor' <<<"${suites}")" || return 1
    response="$(gh api graphql -f query="${suite_query}" -f name="${repo}" \
      -f tagRef="refs/tags/${tag}" -f after="${cursor}" 2>/dev/null)" || return 1
    suites="$(jq -cse --arg repo "${repo}" --arg tag "${tag}" --arg oid "${oid}" '
      def nonempty_string: type == "string" and length > 0;
      .[0] as $seen | .[1] as $response
      | $response.data.repository as $repository
      | ($repository.ref.target | .target // .) as $commit
      | $commit.checkSuites as $page
      | ($seen.totalCount - ($seen.nodes | length)) as $remaining
      | if length != 2 or ($response.errors // []) != [] or $repository.name != $repo
          or $repository.ref.name != $tag or $repository.ref.prefix != "refs/tags/" or $commit.oid != $oid
          or $page.totalCount != $seen.totalCount or ($page.nodes | type) != "array"
          or ($page.nodes | length) != ([$remaining, 100] | min)
          or $page.suitePage.hasNextPage != ($remaining > 100)
          or ($page.suitePage.endCursor | nonempty_string | not)
          or ($seen.cursors | index($page.suitePage.endCursor)) != null
        then error("incomplete suite page") else
          $seen | .nodes += $page.nodes | .suitePage = $page.suitePage | .cursors += [$page.suitePage.endCursor]
        end
      | if any(.nodes[]; (.id | nonempty_string | not)) or ([.nodes[].id] | unique | length) != (.nodes | length)
        then error("overlapping or incomplete suite pages") else . end
    ' <<<"${suites}"$'\n'"${response}" 2>/dev/null)" || return 1
    if [[ "$(jq -r '.suitePage.hasNextPage' <<<"${suites}")" = false ]]; then
      jq -c 'del(.cursors)' <<<"${suites}"
      return
    fi
  done
  return 1
}

data="$(gh api graphql --paginate -f query="${query}" 2>/dev/null)" || unknown read-failed
[[ "${data}" = *[![:space:]]* ]] || unknown empty-read

repos="$(jq -cs '
  if any(.[]; (.errors // []) != []) then error("errors") else . end
  | [.[].data.organization.repositories] as $pages
  | {totalCount: $pages[-1].totalCount, nodes: [$pages[].nodes[]]}
  | if (.nodes | length) > 0 and (.nodes | length) == .totalCount
      and all(.nodes[]; type == "object" and (.name | type) == "string" and has("latestRelease")
        and (.refs.nodes | type) == "array" and all(.refs.nodes[]; (.name | type) == "string"))
    then . else error("partial repository list") end
' <<<"${data}" 2>/dev/null)" || unknown malformed-read

completed='{}'
while :; do
  found="$(jq -cs --argjson max_suites "$((max_suite_pages * 100))" '
    .[0] as $repos | .[1] as $completed
    | def plain: gsub("[^A-Za-z0-9_./:=@+-]+"; "_");
      def failure: IN("FAILURE", "TIMED_OUT", "STARTUP_FAILURE", "CANCELLED", "ACTION_REQUIRED");
      def nonempty_string: type == "string" and length > 0;
      def valid_suite:
        type == "object" and has("conclusion") and has("branch") and has("workflowRun")
        and (.branch | . == null or (type == "object" and (.name | nonempty_string)))
        and (.conclusion | . == null or failure or IN("NEUTRAL", "SKIPPED", "STALE", "SUCCESS"))
        and (.workflowRun | . == null or type == "object");
      def truncated:
        (.nodes | length) == 100 and (.totalCount | type) == "number"
        and .totalCount > 100 and .totalCount <= $max_suites and .totalCount == (.totalCount | floor)
        and .suitePage.hasNextPage == true and (.suitePage.endCursor | nonempty_string);
      # Decide the newest tag first. An unfinished tag with no failure falls through to the next one.
      def judged($repo): .tag as $tag | .commit.oid as $oid
        | "RELEASE \($repo | plain) \($tag | plain)" as $line
        | {unknown: ["\($line) UNKNOWN incomplete-runs"]} as $unknown
        | ($completed[$repo] // {}) as $checked
        | (if $checked | has($tag) then $checked[$tag] else .commit.checkSuites end) as $suites
        | if ($suites.nodes | type) != "array" or any($suites.nodes[]; valid_suite | not) then $unknown
          elif ($suites.nodes | length) != $suites.totalCount or $suites.suitePage.hasNextPage != false then
            if ($checked | has($tag) | not) and ($suites | truncated)
                and ($oid | type == "string" and test("^[a-f0-9]{40}$"))
              then {continuation:{repo:$repo, tag:$tag, oid:$oid, runs:$suites}} else $unknown end
          else ($suites.nodes | map(select(.branch.name == $tag and .workflowRun != null))) as $runs
            | if any($runs[]; (.workflowRun.workflow.id | nonempty_string | not)
                  or (.workflowRun.workflow.name | type) != "string" or (.createdAt | nonempty_string | not))
              then $unknown else
                [$runs | group_by(.workflowRun.workflow.id)[]
                  | (map(select(.conclusion | . == "SUCCESS" or failure))
                      | max_by([.createdAt, (.conclusion | failure)])) as $decided
                  | if $decided.conclusion | failure then $decided else max_by(.createdAt) end]
                | [.[] | select(.conclusion | failure)
                    | "\($line) FAILED \(.workflowRun.workflow.name | plain)=\(.conclusion)"] as $failed
                | if ($failed | length) > 0 then {failed:$failed} elif length == 0 then {without:true}
                  elif any(.[]; .conclusion == null) then empty else {} end
              end
          end;
    {totalCount:$repos.totalCount, verdicts:[$repos.nodes[] | .name as $repo
      | [.refs.nodes[] | select(.name | test("^v?[0-9]")) | {tag:.name, commit:(.target | .target // .)}] as $tags
      | (if ($tags | length) > 0 then $tags elif .latestRelease != null
          then [.latestRelease | {tag:.tagName, commit:.tagCommit}] else empty end)
      | first(.[] | judged($repo)) // {}]}
  ' <<<"${repos}"$'\n'"${completed}" 2>/dev/null)" || unknown malformed-read

  pending="$(jq -c '.verdicts[].continuation // empty' <<<"${found}")" || unknown malformed-read
  [[ -n "${pending}" ]] || break
  while IFS= read -r candidate; do
    suites="$(read_more_suites "${candidate}")" || suites=null
    completed="$(jq -cs '.[1] as $candidate | .[2] as $suites | .[0] | .[$candidate.repo][$candidate.tag] = $suites' \
      <<<"${completed}"$'\n'"${candidate}"$'\n'"${suites}")" || unknown malformed-read
  done <<<"${pending}"
done

report="$(jq -r '
  (.verdicts[] | (.failed // .unknown // [])[]),
  "RELEASES repos=\(.totalCount) released=\(.verdicts | length) without-runs=\([.verdicts[] | select(.without)] | length) failed=\([.verdicts[].failed // [] | .[]] | length) unknown=\([.verdicts[] | select(.unknown)] | length)"
' <<<"${found}" 2>/dev/null)" || unknown malformed-read

[[ "${report}" = *"RELEASES repos="* ]] || unknown empty-read
printf '%s\n' "${report}"
case "${report}" in
*" FAILED "*) exit 1 ;;
*" UNKNOWN "*) exit 2 ;;
esac
