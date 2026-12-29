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
#
# USAGE
#   release-publish-probe.sh
#   Costs one GraphQL request for every ten repositories. Reads only.
#
# OUTPUT
#   RELEASE <repo> <tag> FAILED <workflow>=<conclusion>   one line per failed workflow
#   RELEASE <repo> <tag> UNKNOWN <reason>
#   RELEASES repos=<n> released=<n> without-runs=<n> failed=<n> unknown=<n>
#   `without-runs` counts releases whose tag started no workflow. That is normal for a repository
#   that publishes nothing but the release itself.
#   Only the newest run of each workflow at the tag counts, so a successful rerun clears a failure.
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

# shellcheck disable=SC2016 # GraphQL, not shell
query='query($endCursor:String){organization(login:"devantler-tech"){repositories(
  first:10,after:$endCursor,isArchived:false){totalCount pageInfo{hasNextPage endCursor} nodes{
  name latestRelease{tagName tagCommit{...runs}}
  refs(refPrefix:"refs/tags/",first:5,orderBy:{field:TAG_COMMIT_DATE,direction:DESC}){nodes{
    name target{... on Commit{...runs} ... on Tag{target{... on Commit{...runs}}}}}}}}}}
fragment runs on Commit{checkSuites(first:100){totalCount nodes{
  conclusion createdAt branch{name} workflowRun{workflow{name}}}}}'

unknown() {
  echo "RELEASES UNKNOWN $1"
  exit 2
}

data="$(gh api graphql --paginate -f query="${query}" 2>/dev/null)" || unknown read-failed
[[ "${data}" = *[![:space:]]* ]] || unknown empty-read

report="$(jq -rs '
  # Names come from GitHub, so only plain characters reach the output.
  def plain: gsub("[^A-Za-z0-9_./:=@+-]+"; "_");
  if any(.[]; (.errors // []) != []) then error("errors") else . end
  | [.[].data.organization.repositories] as $pages
  | {totalCount: $pages[-1].totalCount, nodes: [$pages[].nodes[]]} as $r
  | if ($r.nodes | type) == "array" and ($r.nodes | length) > 0 and ($r.nodes | length) == $r.totalCount
      and all($r.nodes[]; type == "object" and (.name | type) == "string" and has("latestRelease")
        and (.refs.nodes | type) == "array" and all(.refs.nodes[]; (.name | type) == "string"))
    then . else error("partial repository list") end
  # The findings at one tag: none when its runs are still going and none has failed.
  | def judged($repo): .tag as $tag | "RELEASE \($repo) \($tag | plain)" as $line | .runs as $s
      | if ($s.nodes | type) != "array" or ($s.nodes | length) != $s.totalCount
          or any($s.nodes[]; type != "object" or (has("conclusion") and has("branch") and has("workflowRun") | not))
        then {unknown: ["\($line) UNKNOWN incomplete-runs"]}
        else [$s.nodes | map(select(.branch.name == $tag and .workflowRun != null))
            | group_by(.workflowRun.workflow.name)[] | max_by(.createdAt)]
          | [.[] | select(.conclusion | IN("FAILURE", "TIMED_OUT", "STARTUP_FAILURE", "CANCELLED", "ACTION_REQUIRED"))
              | "\($line) FAILED \(.workflowRun.workflow.name | plain)=\(.conclusion)"] as $failed
          | if ($failed | length) > 0 then {failed: $failed} elif length == 0 then {without: true}
            elif any(.[]; .conclusion == null) then empty else {} end end;
  [$r.nodes[] | (.name | plain) as $repo
      | [.refs.nodes[] | select(.name | test("^v?[0-9]"))
          | {tag: .name, runs: (.target | .checkSuites // .target.checkSuites)}] as $tags
      | (if ($tags | length) > 0 then $tags elif .latestRelease != null
          then [.latestRelease | {tag: .tagName, runs: .tagCommit.checkSuites}] else empty end)
      | [first(.[] | judged($repo))] | {verdict: (.[0] // {})}] as $found
  | ($found[].verdict | (.failed // .unknown // [])[]),
    "RELEASES repos=\($r.totalCount) released=\($found | length) without-runs=\([$found[] | select(.verdict.without)] | length) failed=\([$found[].verdict.failed // [] | .[]] | length) unknown=\([$found[] | select(.verdict.unknown)] | length)"
' <<<"${data}" 2>/dev/null)" || unknown malformed-read

[[ "${report}" = *"RELEASES repos="* ]] || unknown empty-read
printf '%s\n' "${report}"
case "${report}" in
*" FAILED "*) exit 1 ;;
*" UNKNOWN "*) exit 2 ;;
esac
