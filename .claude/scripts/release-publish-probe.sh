#!/usr/bin/env bash
# release-publish-probe.sh — did the newest release of every devantler-tech repository get published?
#
# WHY THIS EXISTS
#   A GitHub release appears even when the workflow its tag starts fails, and then nobody can install
#   that version. bookkeeper v1.1.4 and v1.2.0 had no image or chart, and no run noticed
#   (devantler-tech/bookkeeper#143). main-head-rung0-probe.sh reads the head of the default branch, so
#   it loses sight of the failure as soon as the next commit lands.
#
# USAGE
#   release-publish-probe.sh
#   Costs one GraphQL request. Reads only.
#
# OUTPUT
#   RELEASE <repo> <tag> FAILED <workflow>=<conclusion>   one line per failed workflow
#   RELEASE <repo> <tag> UNKNOWN <reason>
#   RELEASES repos=<n> released=<n> without-runs=<n> failed=<n> unknown=<n>
#   `without-runs` counts releases whose tag started no workflow. That is normal for a repository
#   that publishes nothing but the release itself.
#   Only the newest run of each workflow at the tag counts, so a successful rerun clears a failure.
#   An unfinished run is not a failure. A tag without a release is not covered.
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
query='{organization(login:"devantler-tech"){repositories(first:100,isArchived:false){totalCount nodes{
  name latestRelease{tagName tagCommit{checkSuites(first:100){totalCount nodes{
    conclusion createdAt branch{name} workflowRun{workflow{name}}}}}}}}}}'

unknown() {
  echo "RELEASES UNKNOWN $1"
  exit 2
}

data="$(gh api graphql -f query="${query}" 2>/dev/null)" || unknown read-failed
[ -n "${data}" ] || unknown empty-read

report="$(jq -r '
  # Names come from GitHub, so only plain characters reach the output.
  def plain: gsub("[^A-Za-z0-9_./:=@+-]+"; "_");
  if (.errors // []) != [] then error("errors") else . end
  | .data.organization.repositories as $r
  | if ($r.nodes | type) == "array" and ($r.nodes | length) > 0 and ($r.nodes | length) == $r.totalCount
      and all($r.nodes[]; type == "object" and (.name | type) == "string" and has("latestRelease"))
    then . else error("partial repository list") end
  | [$r.nodes[] | select(.latestRelease != null) | (.name | plain) as $repo | .latestRelease
      | .tagName as $tag | "RELEASE \($repo) \($tag | plain)" as $line | .tagCommit.checkSuites as $s
      | if ($s.nodes | type) != "array" or ($s.nodes | length) != $s.totalCount
          or any($s.nodes[]; type != "object" or (has("conclusion") and has("branch") and has("workflowRun") | not))
        then {unknown: "\($line) UNKNOWN incomplete-runs"}
        else ($s.nodes | map(select(.branch.name == $tag and .workflowRun != null))
          | if length == 0 then {without: true} else group_by(.workflowRun.workflow.name)[] | max_by(.createdAt)
          | select(.conclusion | IN("FAILURE", "TIMED_OUT", "STARTUP_FAILURE", "CANCELLED", "ACTION_REQUIRED"))
          | {failed: "\($line) FAILED \(.workflowRun.workflow.name | plain)=\(.conclusion)"} end) end] as $found
  | ($found[] | .failed // .unknown // empty),
    "RELEASES repos=\($r.totalCount) released=\([$r.nodes[] | select(.latestRelease != null)] | length) without-runs=\([$found[] | select(.without)] | length) failed=\([$found[] | select(.failed)] | length) unknown=\([$found[] | select(.unknown)] | length)"
' <<<"${data}" 2>/dev/null)" || unknown malformed-read

[[ "${report}" = *"RELEASES repos="* ]] || unknown empty-read
printf '%s\n' "${report}"
case "${report}" in
*" FAILED "*) exit 1 ;;
*" UNKNOWN "*) exit 2 ;;
esac
