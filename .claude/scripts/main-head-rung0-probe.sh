#!/usr/bin/env bash
# main-head-rung0-probe.sh — is every live devantler-tech repository's default-branch head free of red CI?
# (monorepo#3623, monorepo#4518, monorepo#5721, monorepo#5891)
#
# WHY THIS EXISTS
#   A run that ends after rung 0 to save its weekly limit must never call a broken head clean. Reading
#   check runs alone misses a workflow that fails before it creates a job: such a run publishes no
#   check run at all (the shape required-gate-completeness.sh already
#   documents, ksail#6645). It can leave zero check runs at the head, or only green check runs from
#   another workflow. So this probe reads the head's workflow runs as well as its check runs, and
#   treats missing evidence of either kind as UNKNOWN rather than clean. The rung-0 census is the
#   live organization, not the Portfolio map (egress-and-privacy guide), so `--org` enumerates it and an
#   incomplete enumeration is UNKNOWN too.
#   A commit SHA can be on several branches. Read the full inventory at the SHA for check-suite
#   ownership, but only workflow runs on the probed branch or its merge queue can decide its CI.
#   Independent repository reads run four at a time so a portfolio scan fits the scheduled startup.
#   Each worker writes one record, and records are read back in census order.
#   Organization scans read the validated default-branch refs in batches. Missing or rejected
#   refs use the per-repository REST lookup, which also distinguishes empty repositories.
#
# USAGE
#   main-head-rung0-probe.sh --org devantler-tech
#   main-head-rung0-probe.sh --repo devantler-tech/<name> [--repo devantler-tech/<name> …]
#   `--org` probes every non-archived repository on its default branch; `--repo` probes `main`.
#   The owner is pinned to devantler-tech; any other target is a usage error.
#
# OUTPUT
#   With `--org`, first one line: `RUNG0-ORG devantler-tech repos=<n> live=<n>`, or
#   `RUNG0-ORG devantler-tech UNKNOWN <reason>` when the list cannot be proven complete.
#   Then one line per repository:
#   RUNG0 <owner>/<repo> sha=<sha> checks=<n> runs=<n> OK
#   RUNG0 <owner>/<repo> sha=<sha> checks=<n> runs=<n> BREAKAGE <kind>:<name>=<conclusion>[,…]
#   RUNG0 <owner>/<repo> EMPTY          the repository has no branch, so no head can be red
#   RUNG0 <owner>/<repo> UNKNOWN <reason>
#   A failed check run or workflow run is BREAKAGE even when the other kind is missing or truncated.
#   Only the latest run of each workflow and event counts, so a failure a later run of the same
#   workflow superseded at the same head is not breakage; another workflow's run never supersedes
#   it. A check run that a listed workflow run created (same check suite) is judged through that
#   run, so superseding covers its job checks too. A check suite linked exclusively to unrelated
#   runs is excluded. Without proven suite ownership, a failed check counts on its own. A
#   cancelled run has no verdict, so a later successful run of the same workflow at the head
#   replaces it whatever that run's event (monorepo#4527: a dispatch cancelled the push run it
#   re-ran, and the stale cancel kept weekly pacing off). The latest MEANINGFUL run decides: runs
#   without a verdict (pending, skipped, neutral) and replaced cancellations are dropped before the
#   latest run is chosen, so they never hide an earlier failure (monorepo#4529). A cancelled
#   `merge_group` run is dropped too (monorepo#4814): the queue landed the head, so its required checks
#   had passed, and no merge group re-runs at that SHA; failed (not cancelled) jobs in its suite still
#   count. Without breakage, UNKNOWN reasons are: read-failed <what>, malformed <what>,
#   truncated <what>, inconsistent page totals, duplicate or malformed IDs, no-check-runs and
#   no-workflow-runs or unproven workflow-run branch. An unfinished run is not a failure; the next
#   run re-reads it.
#
# EXIT CODES
#   0  every repository read OK or EMPTY
#   1  at least one repository has a failed check run or workflow run at its head
#   2  no breakage was found, but the organization list or a repository is UNKNOWN (or a usage error)
set -euo pipefail

usage() {
  sed -n '/^# USAGE$/,/^# OUTPUT$/p' "$0" | sed '$d' >&2
  exit 2
}

org=""
repos=()
while [ "$#" -gt 0 ]; do
  case "$1" in
  --repo)
    [ "$#" -ge 2 ] || usage
    [[ "$2" =~ ^devantler-tech/[A-Za-z0-9_.-]+$ ]] || usage
    case "${2#*/}" in . | ..) usage ;; esac
    repos+=("$2 main")
    shift 2
    ;;
  --org)
    [ "$#" -ge 2 ] && [ "$2" = devantler-tech ] && [ -z "${org}" ] || usage
    org="$2"
    shift 2
    ;;
  *) usage ;;
  esac
done
# Exactly one form: an org census, or an explicit repository list.
if [ -n "${org}" ]; then [ "${#repos[@]}" = 0 ] || usage; else [ "${#repos[@]}" -gt 0 ] || usage; fi

# A conclusion that means the head is red. `startup_failure` exists only on workflow runs.
failed='["failure","timed_out","cancelled","action_required","startup_failure"]'

# read_json <gh api args…> — capture first; a failed or empty read fails, never yields empty data.
read_json() {
  local out
  out="$(gh api "$@" 2>/dev/null)" && [ -n "${out}" ] && printf '%s\n' "${out}"
}

worst=0
note() { # note <rc> — keep the worst outcome: breakage beats UNKNOWN beats OK
  case "$1" in
  0) ;;
  1) worst=1 ;;
  *) [ "${worst}" = 1 ] || worst=2 ;;
  esac
}

if [ -n "${org}" ]; then
  # The repository list has no total_count, so its length is proven against the org's own counts.
  census() {
    local meta expected pages listed
    meta="$(read_json "orgs/${org}")" || {
      echo "RUNG0-ORG ${org} UNKNOWN read-failed org"
      return 2
    }
    expected="$(jq -r 'if (.public_repos | type) == "number" and (.total_private_repos | type) == "number"
      then .public_repos + .total_private_repos else error("count") end' <<<"${meta}" 2>/dev/null)" ||
      {
        echo "RUNG0-ORG ${org} UNKNOWN malformed org-count"
        return 2
      }
    pages="$(read_json --paginate "orgs/${org}/repos?type=all&per_page=100")" ||
      {
        echo "RUNG0-ORG ${org} UNKNOWN read-failed repos"
        return 2
      }
    listed="$(jq -s -r 'if all(.[]; type == "array") then [.[][]] else error("shape") end
      | if all(.[]; (.name | type) == "string" and (.archived | type) == "boolean"
          and (.default_branch | type) == "string")
        then .[] | select(.archived | not) | "\(.name) \(.default_branch)" else error("shape") end' \
      <<<"${pages}" 2>/dev/null)" || {
      echo "RUNG0-ORG ${org} UNKNOWN malformed repos"
      return 2
    }
    local total
    total="$(jq -s '[.[][]] | length' <<<"${pages}")"
    [ "${total}" = "${expected}" ] ||
      {
        echo "RUNG0-ORG ${org} UNKNOWN truncated repos fetched=${total} total=${expected}"
        return 2
      }
    local name branch
    while read -r name branch; do
      [ -n "${name}" ] || continue
      # A forge-supplied name or branch only reaches a request path once it passes the allowlist.
      if [[ "${name}" =~ ^[A-Za-z0-9_.-]+$ ]] && [ "${name}" != . ] && [ "${name}" != .. ] &&
        [[ "${branch}" =~ ^[A-Za-z0-9._/-]+$ ]] && [[ "${branch}" != *..* ]]; then
        repos+=("${org}/${name} ${branch}")
      else
        echo "RUNG0-ORG ${org} UNKNOWN unsupported-name"
        return 2
      fi
    done <<<"${listed}"
    echo "RUNG0-ORG ${org} repos=${total} live=${#repos[@]}"
  }
  rc=0
  census || rc=$?
  note "${rc}"
  # An unproven list never probes a partial set as if it were the whole organization.
  [ "${rc}" = 0 ] || exit "${worst}"
  # A complete census can contain only archived repositories.
  [ "${#repos[@]}" -gt 0 ] || exit 0
fi

batched_heads=()
if [ -n "${org}" ]; then
  for ((start = 0; start < ${#repos[@]}; start += 8)); do
    query='query {'
    index=0
    for entry in "${repos[@]:start:8}"; do
      name="${entry% *}"
      branch="${entry##* }"
      query+=" r${index}: repository(owner: \"${org}\", name: \"${name#*/}\") { nameWithOwner"
      query+=" ref(qualifiedName: \"refs/heads/${branch}\") { name prefix target { ... on Commit { oid } } } }"
      index=$((index + 1))
    done
    batch="$(read_json graphql -f "query=${query} }" --jq '
      .data[] | select(.ref.prefix == "refs/heads/")
      | [.nameWithOwner, .ref.name, .ref.target.oid] | @tsv')" || continue
    while IFS=$'\t' read -r name branch oid; do
      [[ "${oid}" =~ ^[0-9a-f]{40}$ ]] || continue
      batched_heads+=("${name} ${branch} ${oid}")
    done <<<"${batch}"
  done
fi

# Each collection record has six NUL-delimited fields. The shell's captured API responses
# cannot contain NULs, so malformed JSON stays inside its own record.
collect() {
  local repo="$1" branch="$2" sha='' head check_pages run_pages
  for head in "${batched_heads[@]+"${batched_heads[@]}"}"; do
    if [ "${head% *}" = "${repo} ${branch}" ]; then
      sha="${head##* }"
      break
    fi
  done
  if [ -z "${sha}" ] && ! sha="$(gh api "repos/${repo}/commits/${branch}" --jq '.sha // ""' 2>/dev/null)"; then
    # An empty repository has no head to be red; any other failed read stays UNKNOWN.
    if [ "$(gh api "repos/${repo}/branches?per_page=1" \
      --jq 'if type == "array" and length == 0 then "EMPTY" else "" end' 2>/dev/null)" = "EMPTY" ]; then
      printf '%s\0' "${repo}" "${branch}" "EMPTY" "" "" ""
    else
      printf '%s\0' "${repo}" "${branch}" "UNKNOWN read-failed head" "" "" ""
    fi
    return
  fi
  [[ "${sha}" =~ ^[0-9a-f]{40}$ ]] || {
    printf '%s\0' "${repo}" "${branch}" "UNKNOWN malformed head" "" "" ""
    return
  }

  # A failed read leaves an empty field so the other inventory can still prove breakage.
  check_pages="$(read_json --paginate --slurp "repos/${repo}/commits/${sha}/check-runs?per_page=100")" || check_pages=""
  run_pages="$(read_json --paginate --slurp "repos/${repo}/actions/runs?head_sha=${sha}&per_page=100")" || run_pages=""
  printf '%s\0' "${repo}" "${branch}" "" "${sha}" "${check_pages}" "${run_pages}"
}

collect_all() (
  local entry record
  local workers=()
  # Bash 3.2 can discard function locals before running a subshell's EXIT trap.
  records=()
  collect_finished=0
  record_dir=$(mktemp -d "${TMPDIR:-/tmp}/main-head-rung0.XXXXXX") || return 2
  # shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
  cleanup_records() {
    local status=$?
    if [ "${#records[@]}" -gt 0 ]; then rm -f -- "${records[@]}" || status=2; fi
    rmdir -- "$record_dir" || status=2
    if [ "$collect_finished" != 1 ] && [ "$status" -eq 0 ]; then status=2; fi
    exit "$status"
  }
  trap cleanup_records EXIT

  wait_batch() {
    local pid status=0
    for pid in "${workers[@]}"; do wait "$pid" || status=2; done
    workers=()
    return "$status"
  }
  for entry in "${repos[@]}"; do
    record="$record_dir/${#records[@]}"
    records+=("$record")
    collect "${entry% *}" "${entry##* }" >"$record" &
    workers+=("$!")
    if [ "${#workers[@]}" -eq 4 ]; then wait_batch || return 2; fi
  done
  if [ "${#workers[@]}" -gt 0 ]; then wait_batch || return 2; fi
  cat -- "${records[@]}" || return 2
  collect_finished=1
)

# Read each repository's inventories once for shape, completeness and verdict.
if ! verdicts="$(collect_all | jq -Rrs --argjson count "${#repos[@]}" --argjson f "${failed}" '
    def inventory($payload; $key):
      try ($payload | fromjson | . as $pages
           | if type == "array" and length > 0
                and all($pages[]; (.[$key] | type) == "array")
                and (($pages[0].total_count | type) == "number")
             then {nodes: [$pages[][$key][]], totals: [$pages[].total_count]} else null end) catch null;
    def result($code; $line): [$code, $line] | @tsv;
    def whole_number: type == "number" and . == floor;
    def positive_id: whole_number and . > 0;
    def inventory_problem($key):
      .totals[0] as $total
      | (.nodes | length) as $seen
      # New records can shift across page boundaries during a read. Equal row counts alone can
      # hide a repeated record and a missing record, so require stable totals and unique IDs.
      | if (all(.totals[]; whole_number and . >= 0 and . == $total) | not) then
          "inconsistent \($key) page totals"
        elif $seen != $total then
          "truncated \($key) fetched=\($seen) total=\($total)"
        elif (all(.nodes[]; type == "object" and (.id | positive_id)) | not) then
          "malformed \($key) IDs"
        elif ([.nodes[].id] | unique | length) != $seen then
          "duplicate \($key) IDs"
        else null end;
    # true attributes a run to the head, false proves another branch, and null leaves it unproven.
    def branch_scope($branch):
      if type != "object" then null
      elif (.head_branch | type) != "string" or .head_branch == "" then null
      elif .head_branch == $branch then true
      else "gh-readonly-queue/\($branch)/pr-" as $queue_prefix
        # A slash after the prefix can belong to a nested target branch.
        | if (.head_branch | startswith($queue_prefix) and
              (ltrimstr($queue_prefix) | length > 0 and (contains("/") | not))) then
            if (.event | type) == "string" and .event != "" then .event == "merge_group" else null end
          else false end
      end;
    def groupable:
      (.workflow_id | type) == "number" and (.event | type) == "string" and (.run_number | type) == "number";
    # A suite is excluded only when every known owner is proven unrelated. A single groupable run
    # on the branch can decide its job checks. A missing or ambiguous owner leaves them independent.
    def suite_owners($scoped):
      [$scoped[] | select((.run | objects | .check_suite_id) | positive_id)]
      | group_by(.run.check_suite_id)
      | map({key: (.[0].run.check_suite_id | floor | tostring),
             value: (if all(.[]; .scope == false and (.run.id | positive_id)) then false
                    elif length == 1 and .[0].scope == true and (.[0].run | groupable) then .[0].run
                    else null end)})
      | from_entries;
    def check_owner($owners):
      (.check_suite | if type == "object" then .id else null end) as $suite
      | if ($suite | positive_id) then $owners[$suite | floor | tostring] else null end;
    # A cancelled merge-queue run at the head has no verdict and nothing can replace it (#4814): the
    # queue only lands a commit whose required checks passed, and a merge group never runs again at
    # that SHA. The failed jobs in its suite still count on their own; its cancelled jobs do not.
    def merge_group_cancel: .event == "merge_group" and .conclusion == "cancelled";
    def failures($checks; $runs):
      # A failed job in an in-progress run counts independently unless a later run superseded it.
      [ ($checks[] | .owner as $own | .check
        | select(.conclusion as $x | $f | index($x)) | . as $chk
        | select(if $own != null and ($own | merge_group_cancel) then $chk.conclusion != "cancelled"
            else $own == null or ((($own.conclusion as $x | ["success"] + $f | index($x)) | not)
            and ([$runs[] | select(.workflow_id == $own.workflow_id and .event == $own.event
                and .run_number > $own.run_number and .conclusion == "success")] | length) == 0) end)
        | "check:\(.name)=\(.conclusion)"),
        # Filter BEFORE choosing the latest run (monorepo#4529): choosing first let a cancellation, a
        # pending run or a non-deciding conclusion discard an earlier genuine failure.
        ($runs | map(select(merge_group_cancel | not)) | group_by([.workflow_id, .event]) | .[]
          | map(select(.conclusion as $x | ["success"] + $f | index($x)))
          | map(select(. as $c | $c.conclusion != "cancelled" or ([$runs[] | select(.workflow_id == $c.workflow_id
              and .run_number > $c.run_number and .conclusion == "success")]
              | length) == 0))
          | select(length > 0) | max_by(.run_number)
          | select(.conclusion as $x | $f | index($x))
          | "workflow:\(.path // .name)=\(.conclusion)") ]
      | map(gsub("[^A-Za-z0-9_./:=@+-]"; "_")) | join(",");

    def judge($label; $branch; $sha; $check_pages; $run_pages):
      inventory($check_pages; "check_runs") as $checks
    | inventory($run_pages; "workflow_runs") as $workflows
    | ($workflows.nodes // [] | map({run: ., scope: branch_scope($branch)})) as $scoped
    | [$scoped[] | select(.scope == true) | .run] as $attributed
    # An ungroupable run leaves the verdict unproven, but cannot hide an independent failed check.
    | ($attributed | map(select(groupable))) as $runs
    | suite_owners($scoped) as $owners
    | [$checks.nodes[]? | objects | {check: ., owner: check_owner($owners)}
       | select(.owner != false)] as $relevant_checks
    | ($checks.nodes // [] | length) as $checks_seen
    | ($scoped | length) as $runs_seen
    | "\($label) sha=\($sha) checks=\($checks_seen) runs=\($runs_seen)" as $head
    | (try failures($relevant_checks; $runs) catch null) as $bad
    | if $bad == null then result(2; "\($label) UNKNOWN malformed conclusions")
      elif $bad != "" then result(1; "\($head) BREAKAGE \($bad)")
      elif $check_pages == "" then result(2; "\($label) UNKNOWN read-failed check-runs")
      elif $run_pages == "" then result(2; "\($label) UNKNOWN read-failed workflow-runs")
      elif $checks == null then result(2; "\($label) UNKNOWN malformed check_runs")
      elif $workflows == null then result(2; "\($label) UNKNOWN malformed workflow_runs")
      else
        (($checks | inventory_problem("check_runs")) //
         ($workflows | inventory_problem("workflow_runs"))) as $problem
        | if $problem != null then result(2; "\($label) UNKNOWN \($problem)")
          elif ($runs | length) != ($attributed | length) then result(2; "\($label) UNKNOWN malformed conclusions")
          elif ($relevant_checks | length) == 0 then result(2; "\($label) UNKNOWN no-check-runs")
          elif ($attributed | length) == 0 then result(2; "\($label) UNKNOWN no-workflow-runs")
          elif any($scoped[]; .scope == null) then result(2; "\($label) UNKNOWN unproven workflow-run branch")
          else result(0; "\($head) OK") end
      end;

    split("\u0000") as $fields
    | if ($fields | length) != ($count * 6 + 1) or $fields[-1] != ""
      then error("incomplete collection")
      else range(0; $count * 6; 6) as $offset
        | $fields[$offset:$offset+6] as [$repo, $branch, $status, $sha, $checks, $runs]
        | "RUNG0 \($repo)" as $label
        | if $status == "" then judge($label; $branch; $sha; $checks; $runs)
          elif $status == "EMPTY" then result(0; "\($label) EMPTY")
          else result(2; "\($label) \($status)") end
      end' 2>/dev/null)"; then
  echo "RUNG0 UNKNOWN could not judge repository evidence"
  exit 2
fi

while IFS=$'\t' read -r rc line; do
  printf '%s\n' "${line}"
  note "${rc}"
done <<<"${verdicts}"
exit "${worst}"
