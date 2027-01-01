#!/usr/bin/env bash
#
# silent-scheduled-workflows.sh — report scheduled workflows that have stopped running
# (monorepo#2928).
#
# The survey judges default-branch health only from runs attached to the current head, so a
# workflow that never runs is invisible to it. For a dispatch-only workflow that is correct: its
# silence is a decision. For a workflow with a `schedule:` trigger it is not — GitHub disables
# schedules on inactive repositories, and a schedule that stops firing reports nothing anywhere.
#
# So this reads each active workflow's DECLARED triggers at the default branch and judges silence
# only for workflows whose `on:` includes `schedule`. The workflow `state` field alone never
# decides: a `disabled_manually` workflow is a recorded decision and is skipped, while
# `disabled_inactivity` is exactly the silent stop this exists to catch.
#
# A schedule is SILENT when no `schedule`-event run in its window completed with `success`, `failure`
# or `skipped` (monorepo#5128). A run is skipped as a whole only when the workflow's own conditions
# left out every job, such as a scan that stays off until a repository chooses it. That is a decision,
# like a workflow without a schedule; a cancelled or waiting run is not. If the longest interval between
# firing days is d days, the window is 2 * (d + 1) days plus one hour. A sub-daily schedule (`*/5 * * * *`) is reported within a few days.
#
# Repositories are judged a few at a time (monorepo#5721), each into files of its own, and reported in
# the order they were given. One whose judging ended early has no closing totals and is UNKNOWN.
# In organization mode, a complete live repository census replaces the caller's repository list.
#
# Every content and history read for one repository is pinned to ONE commit: the default branch's
# head, resolved once (monorepo#3672). A branch that moves mid-scan would otherwise let the directory,
# the file and its history describe different commits. Run history cannot be pinned, so before a
# silence is reported the head is resolved again; if it moved, the repository is judged once more at
# the new head, because the schedule may have changed or gone in between.
#
# A schedule is judged on its run history only when it has run CONTINUOUSLY since the window began:
# the file held the same crons at the window start and at every commit that touched it inside the
# window (monorepo#3671). A schedule that was added, changed, or removed and re-added inside the
# window is not yet due, so it is skipped rather than judged on runs from before it began.
#
# A workflow that was DISABLED and switched back on inside the window is not yet due either, and no
# read can show it: the file and its crons never changed, and GitHub's workflow `updated_at` also moves
# on any edit, so gracing from it would hide a stopped schedule on a busy file for good. The only
# evidence is having seen it disabled. With `--state-file` each sweep records the workflows it finds
# disabled, and a later sweep that finds one active with no scheduled result skips it while the last such
# sighting is inside the window. Only a sighting grants that grace, never an edit. A disable and
# re-enable that both fall between two sweeps leaves no sighting and is judged as before.
#
# Usage:
#   silent-scheduled-workflows.sh --repo <owner/repo> [--repo …] [--state-file <path>] [--now <epoch>]
#   silent-scheduled-workflows.sh --org devantler-tech [--state-file <path>] [--now <epoch>]
#
# The state file holds one `<owner/repo><TAB><path><TAB><epoch>` row per workflow last seen disabled. It
# is created when missing; one that cannot be read, validated or written is UNKNOWN, and the scan
# then runs without it, so it can only ever withhold a grace.
#
# Output, one line per finding:
#   SILENT-WORKFLOW <owner/repo> <path> — <reason>
#   QUERY-UNKNOWN <owner/repo> [<path>] — <what failed>
#   EMPTY-REPOSITORY <owner/repo> — no commits, so no schedule to judge   (never UNKNOWN: GitHub said so outright)
#   CHECKED <n> scheduled workflow(s) across <m> repositor(ies)[; skipped <k> empty repositor(ies)]
#     (always last, so a clean exit shows what it examined)
#
# Exit codes:
#   0  every scheduled workflow had a result within its window or is not yet due
#   1  at least one SILENT-WORKFLOW
#   2  UNKNOWN: a read failed (never read as clean), or usage error

set -euo pipefail

# Installed first, before ANY work (argument parsing, `date`, `mktemp`): an abort before the end
# must never read as a verdict: bash 3.2 reports it as 0 (clean) and bash 5
# as 1 (a finding). So any exit before the end is UNKNOWN; only reaching it may report 0 or 1.
finished=0
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
cleanup() {
  local rc=$?
  # A repository still being judged after an abort must not write into a directory that is being removed.
  wait
  [ -z "${work:-}" ] || rm -rf "$work"
  rm -f "${state_tmp:-}"
  if [ "$finished" != 1 ]; then
    echo "silent-scheduled-workflows: aborted before finishing; reporting UNKNOWN" >&2
    rc=2
  fi
  exit "$rc"
}
trap cleanup EXIT

usage() {
  sed -n '/^# Usage:/,/^# Exit codes:/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2
  exit 2
}

repos=()
org=""
state_file=""
now="$(date -u +%s)"
while [ "$#" -gt 0 ]; do
  case "$1" in
  --repo)
    [ "$#" -ge 2 ] || usage
    repos+=("$2")
    shift 2
    ;;
  --org)
    [ "$#" -ge 2 ] && [ "$2" = devantler-tech ] && [ -z "$org" ] || usage
    org="$2"
    shift 2
    ;;
  --now)
    [ "$#" -ge 2 ] || usage
    now="$2"
    shift 2
    ;;
  --state-file)
    [ "$#" -ge 2 ] && [ -n "$2" ] || usage
    state_file="$2"
    shift 2
    ;;
  *) usage ;;
  esac
done
[[ "$now" =~ ^[0-9]+$ ]] || usage

discover_repositories() {
  # Include archived repositories in the pagination control, then leave them out of the scan.
  # shellcheck disable=SC2016 # GraphQL and jq variables are literal query text.
  gh api graphql --paginate --slurp -f query='
    query($endCursor:String){organization(login:"devantler-tech"){
      login repositories(first:100,after:$endCursor){totalCount pageInfo{hasNextPage endCursor}
        nodes{name isArchived}}
    }}' 2>/dev/null | jq -er '
    select(type == "array" and length > 0 and all(.[];
      (.errors // []) == [] and .data.organization.login == "devantler-tech"))
    | map(.data.organization.repositories) as $pages
    | $pages[0].totalCount as $count
    | select(all(range(0; $pages | length); . as $i | $pages[$i]
      | .totalCount == $count and (.nodes | type) == "array"
      and .pageInfo.hasNextPage == ($i < (($pages | length) - 1))
      and (if .pageInfo.hasNextPage then
        (.nodes | length) > 0 and (.pageInfo.endCursor | type == "string" and length > 0)
        else true end)))
    | select([$pages[] | select(.pageInfo.hasNextPage) | .pageInfo.endCursor]
      | length == (unique | length))
    | [$pages[].nodes[]]
    | select(length == $count and all(.[];
      (.name | type == "string" and test("\\A[A-Za-z0-9._-]+\\z") and . != "." and . != "..")
      and (.isArchived | type) == "boolean")
      and ([.[].name | ascii_downcase] | unique | length) == $count)
    | [ .[] | select(.isArchived | not) | "devantler-tech/" + .name ] | sort | join("\n")' 2>/dev/null
}

if [ -n "$org" ]; then
  [ "${#repos[@]}" -eq 0 ] || usage
  if ! discovered="$(discover_repositories)"; then
    echo "QUERY-UNKNOWN ${org} — repository census failed or was incomplete"
    exit 2
  fi
  while IFS= read -r repo; do
    if [ -n "$repo" ]; then repos+=("$repo"); fi
  done <<<"$discovered"
else
  [ "${#repos[@]}" -gt 0 ] || usage
fi

hour=3600
day=$((24 * hour))

# Longest gap, in whole days, between two firing DAYS of one 5-field cron expression, measured by
# evaluating the day-of-month, month and day-of-week fields (lists, ranges, steps, names, and cron's
# rule that a restricted day-of-month and day-of-week are ALTERNATIVES) on every day of an 8-year span
# from 2024-01-01, so leap years are covered. Prints 0 when the expression never fires in that span
# or cannot be parsed. Computing the gap replaced a field-literal estimate after review kept finding
# spellings it misjudged (`1-12` for every month, `29 2 1` for February Mondays, `1,29 2`).
# shellcheck disable=SC2016 # a jq program: its `$` are jq variables
cron_gap_jq='
def names($n): if $n == "mon" then {"JAN":1,"FEB":2,"MAR":3,"APR":4,"MAY":5,"JUN":6,"JUL":7,"AUG":8,"SEP":9,"OCT":10,"NOV":11,"DEC":12}
  else {"SUN":0,"MON":1,"TUE":2,"WED":3,"THU":4,"FRI":5,"SAT":6} end;
def num($s; $n): ($s | ascii_upcase) as $u | (names($n)[$u] // ($u | tonumber));
def field($f; $lo; $hi; $n):
  [ $f | split(",")[] | split("/") as $p
    | ($p[1] // "1" | tonumber) as $step
    | (if $p[0] == "*" or $p[0] == "?" then [$lo, $hi]
       elif ($p[0] | test("-")) then ($p[0] | split("-") | map(num(.; $n)))
       elif $p[1] != null then [num($p[0]; $n), $hi]
       else [num($p[0]; $n), num($p[0]; $n)] end) as $r
    | if $step < 1 then error("step") else range($r[0]; $r[1] + 1; $step) end ]
  | map(if $n == "dow" and . == 7 then 0 else . end) | unique;
def parsed($c):
  ($c | split(" ") | map(select(. != ""))) as $f
  | if ($f | length) != 5 then null else
    { dom: (try field($f[2]; 1; 31; "dom") catch null),
      mon: (try field($f[3]; 1; 12; "mon") catch null),
      dow: (try field($f[4]; 0; 6; "dow") catch null),
      domr: (($f[2] | startswith("*") | not) and $f[2] != "?"), dowr: (($f[4] | startswith("*") | not) and $f[4] != "?") }
    | if .dom == null or .mon == null or .dow == null then null else . end end;
def hit($p; $t):
  ($p.mon | index($t[1] + 1)) != null
  and (if $p.domr and $p.dowr then (($p.dom | index($t[2])) != null or ($p.dow | index($t[6])) != null)
       elif $p.domr then ($p.dom | index($t[2])) != null
       elif $p.dowr then ($p.dow | index($t[6])) != null
       else true end);
# Several cron lines fire on the UNION of their days (Jan 1 + Jul 1 is every six months, though each
# line alone is annual), so the gap is measured on the union.
[$c | split("\n")[] | select(length > 0) | parsed(.)] as $ps
| if ($ps | length) == 0 or any($ps[]; . == null) then 0
  # A line that fires every day settles the union without walking eight years (monorepo#5721).
  elif any($ps[]; .mon == [range(1; 13)] and (.domr | not) and (.dowr | not)) then 1
  else
  [ range(0; 8 * 366) as $i | (1704067200 + $i * 86400 | gmtime) as $t
    | select(any($ps[]; hit(.; $t))) | $i ]
  | if length < 2 then 0 else [range(1; length) as $k | .[$k] - .[$k - 1]] | max end
  end'
cron_gap_days() { jq -rn --arg c "$1" "$cron_gap_jq"; } # $1: the cron lines, one per line

# GitHub returns workflow timestamps with a UTC offset and milliseconds
# (`2024-04-14T02:42:29.000+02:00`) but run timestamps in `Z` form, and BSD and GNU `date` parse
# neither the same way. Convert in jq, where both shapes are handled identically, and check every
# result is an integer before comparing it — a failed conversion must never read as "recent".
# shellcheck disable=SC2016 # a jq program: its `$` are jq variables
jq_epoch='def epoch: if test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]+)?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])$") then . else error("timestamp") end | ((.[0:19] + "Z" | fromdate) as $u | if ($u | todate)[0:19] == .[0:19] then $u else error("calendar") end) - ((capture("(?<s>[+-])(?<h>[0-9]{2}):(?<m>[0-9]{2})$") // {s: "+", h: "0", m: "0"}) | ((.h | tonumber) * 3600 + (.m | tonumber) * 60) * (if .s == "+" then 1 else -1 end));'
is_epoch() { [[ "$1" =~ ^[0-9]+$ ]]; }

# The cron lines a workflow file declares (empty when it has no schedule). `on:` parses as the
# boolean key `true` under YAML 1.1, so read both spellings.
cron_selector='(.on // .true // {}) | select(tag == "!!map") | .schedule // [] | .[].cron'
crons_of() {
  yq -r "$cron_selector" <<<"$1" 2>/dev/null
}

# Parse the complete pinned blobs in one YAML process (monorepo#5721). `from_yaml` only reads
# the first document, so ignore an optional opening marker and leave streams with later
# document markers to the existing parser. A failed batch falls back to the original pinned
# blobs individually.
crons_of_batch() {
  jq -c 'with_entries(select(.value
    | sub("^\uFEFF?([ \\t]*(#[^\\r\\n]*)?\\r?\\n)*---[ \\t]*(#[^\\r\\n]*)?\\r?(\\n|$)"; "")
    | test("(^|[\\r\\n])\uFEFF?(---|[.][.][.])([[:space:]]|$)") | not))' <<<"$1" |
    yq -p=json -o=json -I=0 "with_entries(.value |= [from_yaml | $cron_selector])" 2>/dev/null
}

# Read the same evidence from both run listings. Pending runs explicitly have a null conclusion.
# A completed run needs a conclusion, and only success, failure or skipped proves a scheduled result.
jq_run='
  def valid_run_state:
    if .status == "completed" then (.conclusion | type == "string" and test("^[a-z_]+$"))
    else (.status | IN("requested", "waiting", "pending", "queued", "in_progress")) and has("conclusion") and .conclusion == null
    end;
  def run_evidence:
    if (.event | type == "string" and test("^[a-z_]+$")) and (.created_at | type == "string") and valid_run_state
    then [(.created_at | epoch), (.event == "schedule" and .status == "completed" and (.conclusion | IN("success", "failure", "skipped")))]
    else error("workflow run record")
    end;'

# The newest scheduled runs of a whole repository, one `id<TAB>epoch<TAB>has-result` row each. One request
# settles most of its schedules, where asking about each starts gh once more. It can miss runs, like the
# list below, so it only ever shows that a schedule works. Anything malformed settles nothing.
recent_results() { # <repo>
  gh api "repos/$1/actions/runs?event=schedule&per_page=100" \
    --jq "${jq_epoch} ${jq_run} [.workflow_runs[] | [(.workflow_id | numbers | tostring)] + run_evidence | select(length == 3)] | .[] | @tsv" 2>/dev/null
}

# Whether GitHub's list of scheduled runs shows a recent result. That list can miss runs.
# Every answer without a result leads to the full list.
# Asking this first spares most workflows a page of 100 complete run records (monorepo#5721).
ran_since() { # <repo> <workflow id> <cutoff>
  local at
  at="$(gh api "repos/$1/actions/workflows/$2/runs?event=schedule&per_page=1" \
    --jq "${jq_epoch} ${jq_run} .workflow_runs | arrays | select(length == 1) | .[0] | run_evidence | select(.[1]) | .[0]" 2>/dev/null)" ||
    return 1
  is_epoch "${at:-x}" && [ "$at" -ge "$3" ]
}

# One page of a workflow's runs, newest first, as `epoch<TAB>has-scheduled-result` rows. Every read
# that can report a silence goes through here, so every one is validated the same way: the page must hold
# exactly the rows its `total_count` implies for its offset (100, or the remainder on the last page),
# and every record must carry a valid event, time and run state. Anything else — a
# failed read, a short page, a malformed record — returns 1, which callers treat as UNKNOWN.
read_run_page() { # <repo> <workflow id> <page>
  local out total rows expected got
  out="$(gh api "repos/$1/actions/workflows/$2/runs?per_page=100&page=$3" \
    --jq "${jq_epoch} ${jq_run}
      if (.total_count | type) == \"number\" and (.total_count | floor) == .total_count and (.workflow_runs | type) == \"array\"
      then (\"TOTAL\t\(.total_count)\", (.workflow_runs[] | run_evidence | @tsv))
      else \"BAD\" end")" ||
    return 1
  total="$(awk -F'\t' '$1 == "TOTAL" { print $2; exit }' <<<"$out")"
  is_epoch "${total:-x}" || return 1
  rows="$(grep -v $'^TOTAL\t' <<<"$out" || true)"
  expected=$((total - ($3 - 1) * 100))
  [ "$expected" -gt 100 ] && expected=100
  [ "$expected" -lt 0 ] && expected=0
  got="$(grep -c . <<<"$rows" || true)"
  [ "$got" -eq "$expected" ] || return 1
  if [ -n "$rows" ] && ! awk -F'\t' 'NF != 2 || $1 !~ /^[0-9]+$/ || $2 !~ /^(true|false)$/ { bad = 1 } END { exit bad }' <<<"$rows"; then
    return 1
  fi
  printf '%s' "$rows"
}

# Read the default branch and its commit together on the ordinary path (monorepo#5721).
# An absent or unusable result needs the independent REST reads, including empty-repository proof.
# shellcheck disable=SC2016 # GraphQL variables, not shell expansions
default_head() { # <repo>
  local row repo branch kind sha
  row="$(gh api graphql -f owner="${1%%/*}" -f name="${1#*/}" \
    -f query='query($owner: String!, $name: String!) {
      repository(owner: $owner, name: $name) {
        nameWithOwner defaultBranchRef { name target { __typename oid } }
      }
    }' --jq '
      select((.errors // []) == []) | .data.repository
      | select((.nameWithOwner | type) == "string" and
          (.defaultBranchRef.target.oid | type) == "string" and
          (.defaultBranchRef.name | type == "string" and length > 0 and
            ((contains("\\") or test("[[:space:][:cntrl:]]")) | not)))
      | [.nameWithOwner, .defaultBranchRef.name, .defaultBranchRef.target.__typename, .defaultBranchRef.target.oid]
      | @tsv
    ' 2>/dev/null)" || return 1
  [[ "$row" != *$'\n'* ]] || return 1
  IFS=$'\t' read -r repo branch kind sha <<<"$row"
  [ "$repo" = "$1" ] && [ -n "$branch" ] && [ "$kind" = Commit ] && [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '%s\t%s' "$branch" "$sha"
}

# The default branch's head commit, which every content and history read of one repository is pinned
# to. The branch name comes from the API, so each segment is percent-encoded; the single-ref endpoint
# matches exactly, never a prefix, and the reply must name that same branch and a full commit SHA.
# Anything else returns 1, which callers treat as UNKNOWN.
resolve_head() { # <repo> <branch>
  local encoded out ref kind sha
  encoded="$(jq -rn --arg b "$2" '$b | split("/") | map(@uri) | join("/")')" || return 1
  out="$(gh api "repos/$1/git/ref/heads/${encoded}" \
    --jq 'if (.ref | type) == "string" and (.object.type | type) == "string" and (.object.sha | type) == "string" then [.ref, .object.type, .object.sha] | @tsv else "BAD" end')" ||
    return 1
  IFS=$'\t' read -r ref kind sha <<<"$out" || return 1
  [ "$ref" = "refs/heads/$2" ] && [ "$kind" = commit ] && [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '%s' "$sha"
}

# Whether GitHub says outright that the repository has no commits (monorepo#4087). Such a repository
# holds no workflow file, so there is no schedule in it to judge. Only that exact refusal of the head
# read counts: the request must fail, and its reply must carry status 409 and the message
# "Git Repository is empty.". A head that resolves after all, any other status or message, and a
# reply jq cannot read those two fields from all return 1, so the caller keeps the repository UNKNOWN.
repo_is_empty() { # <repo> <branch>
  local encoded body
  encoded="$(jq -rn --arg b "$2" '$b | split("/") | map(@uri) | join("/")')" || return 1
  if body="$(gh api "repos/$1/git/ref/heads/${encoded}" 2>/dev/null)"; then return 1; fi
  jq -e '.message == "Git Repository is empty." and (.status | tostring) == "409"' \
    <<<"$body" >/dev/null 2>&1
}

# One page of a workflow file's history at the pinned head: the newest version at or before the
# window start, and the versions committed inside the window, newest first, each with its full text.
# A version whose `file` is null is a commit where the file did not exist (it was deleted there).
# GraphQL returns every version's text in one request, where the REST API needs one per version.
history_page_size=50
max_history_pages=6
# shellcheck disable=SC2016 # GraphQL variables, not shell expansions
history_query='query($owner: String!, $name: String!, $oid: GitObjectID!, $path: String!, $since: GitTimestamp!, $after: String) {
  repository(owner: $owner, name: $name) {
    object(oid: $oid) {
      ... on Commit {
        before: history(path: $path, until: $since, first: 1) {
          nodes { file(path: $path) { object { ... on Blob { isTruncated text } } } }
        }
        window: history(path: $path, since: $since, first: '"${history_page_size}"', after: $after) {
          totalCount
          pageInfo { hasNextPage endCursor }
          nodes { file(path: $path) { object { ... on Blob { isTruncated text } } } }
        }
      }
    }
  }
}'
# Shapes one history page into `BEFORE …`, `WINDOW …` and a closing `PAGE <total> <count> <more>
# <cursor>` line, where each version is `NONE` (no commit before the window), `ABSENT` (no file at that
# commit) or `TEXT <json string>`. A node missing its `file` key, a truncated or non-text blob, or a
# malformed envelope is `BAD`, so a partial payload can never read as "absent" and grant the grace.
#
# GitHub answers a version where the file does not exist with a null `file` PLUS a top-level
# NOT_FOUND error whose path names that node's `file` (measured on monorepo at 665092ec), and gh then
# exits 1. That is the only error tolerated: every entry must be such a NOT_FOUND for a node in
# `before` or `window` whose `file` really is null. Any other error, or a failed request (`$failed`)
# whose reply is not exactly such an answer, is `BAD`.
# shellcheck disable=SC2016 # a jq program: its `$` are jq variables
history_jq='
def version: if type != "object" or (has("file") | not) then "BAD"
  elif .file == null then "ABSENT"
  elif (.file.object | type) == "object" and .file.object.isTruncated == false and (.file.object.text | type) == "string"
    then "TEXT " + (.file.object.text | @json)
  else "BAD" end;
def absent_file($data): . as $e | try (
  ($e.type == "NOT_FOUND" and ($e.path | type) == "array" and ($e.path | length) == 6
    and $e.path[0] == "repository" and $e.path[1] == "object" and ($e.path[2] == "before" or $e.path[2] == "window")
    and $e.path[3] == "nodes" and ($e.path[4] | type) == "number" and $e.path[4] >= 0
    and ($e.path[4] | floor) == $e.path[4] and $e.path[5] == "file")
  and ($data | getpath($e.path[0:5]) | type == "object" and has("file") and .file == null)
) catch false;
if type != "object" then "BAD"
elif (.errors // null) != null and ((.errors | type) != "array" or (.errors | length) == 0
    or (.data as $d | any(.errors[]; absent_file($d) | not))) then "BAD"
elif $failed and ((.errors // []) | length) == 0 then "BAD"
else
  .data.repository.object as $c
  | if ($c | type) != "object" or ($c.before.nodes | type) != "array" or ($c.window.nodes | type) != "array"
      or ($c.window.totalCount | type) != "number" or ($c.window.pageInfo.hasNextPage | type) != "boolean"
      or ($c.window.pageInfo.hasNextPage and ($c.window.pageInfo.endCursor | type) != "string") then "BAD"
    else
      (if ($c.before.nodes | length) == 0 then "BEFORE NONE" else "BEFORE " + ($c.before.nodes[0] | version) end),
      ($c.window.nodes[] | "WINDOW " + version),
      "PAGE \($c.window.totalCount) \($c.window.nodes | length) \($c.window.pageInfo.hasNextPage) \($c.window.pageInfo.endCursor // "" | @json)"
    end
  end'

# Whether the current schedule has run continuously since the window start (monorepo#3671). Comparing
# only the window-start version with today's would pass a schedule that was removed and re-added
# inside the window, so every version committed inside the window is compared too. Prints JUDGE when
# all of them hold today's crons; GRACE when any one proves otherwise (other crons, no schedule, no
# file, or no commit before the window), because the current schedule then began inside the window and
# is not yet due; or `UNKNOWN <reason>`. Only a proven difference grants the grace: a version that
# cannot be parsed could be the tool, not the file, and a walk that fails or does not reach the window
# start within its bound is UNKNOWN.
schedule_continuity() { # <repo> <path> <pinned head> <window start, ISO 8601> <current crons>
  local after="" page out line text version_crons total count more cursor seen=0 unparseable="" args failed
  for ((page = 1; page <= max_history_pages; page++)); do
    args=(-f query="$history_query" -f owner="${1%%/*}" -f name="${1#*/}" -f oid="$3" -f path="$2" -f since="$4")
    [ -z "$after" ] || args+=(-f after="$after")
    # A reply carrying `errors` makes gh exit 1 and skip --jq, and an absent version always carries
    # one, so read the raw reply whatever gh's status and let the filter judge it.
    failed=false
    out="$(gh api graphql "${args[@]}" 2>"$err")" || failed=true
    if [ -z "$out" ] || ! out="$(jq -r --argjson failed "$failed" "$history_jq" <<<"$out" 2>/dev/null)" ||
      grep -qE '(^| )BAD$' <<<"$out"; then
      echo "UNKNOWN file history at the pinned head unreadable"
      return 0
    fi
    total="" count="" more="" cursor=""
    while IFS= read -r line; do
      case "$line" in
      "BEFORE "*) [ "$page" -eq 1 ] || continue ;; # every page repeats it
      esac
      case "$line" in
      "BEFORE NONE" | "BEFORE ABSENT" | "WINDOW ABSENT")
        echo GRACE
        return 0
        ;;
      "BEFORE TEXT "* | "WINDOW TEXT "*)
        if ! text="$(jq -r . <<<"${line#* TEXT }")" || [ -z "$text" ] || ! version_crons="$(crons_of "$text")"; then
          # An empty body parses as "no schedule", so it is unparseable here, never a difference.
          case "$line" in
          BEFORE*) unparseable="file at the window start unparseable" ;;
          *) unparseable="file version inside the window unparseable" ;;
          esac
          continue
        fi
        if [ "$version_crons" != "$5" ]; then
          echo GRACE
          return 0
        fi
        ;;
      "PAGE "*) read -r _ total count more cursor <<<"$line" ;;
      *)
        echo "UNKNOWN file history at the pinned head unreadable"
        return 0
        ;;
      esac
    done <<<"$out"
    if ! is_epoch "${total:-x}" || ! is_epoch "${count:-x}"; then
      echo "UNKNOWN file history at the pinned head unreadable"
      return 0
    fi
    seen=$((seen + count))
    case "$more" in
    false)
      if [ "$seen" -ne "$total" ]; then
        echo "UNKNOWN file history inside the window incomplete (${seen} of ${total})"
      elif [ -n "$unparseable" ]; then
        echo "UNKNOWN ${unparseable}"
      else
        echo JUDGE
      fi
      return 0
      ;;
    true) ;;
    *)
      echo "UNKNOWN file history at the pinned head unreadable"
      return 0
      ;;
    esac
    if [ "$count" -eq 0 ] || ! after="$(jq -r . <<<"$cursor")" || [ -z "$after" ]; then
      echo "UNKNOWN file history at the pinned head unreadable"
      return 0
    fi
  done
  echo "UNKNOWN file history inside the window exceeds $((max_history_pages * history_page_size)) commits"
}

# The disabled-workflow sightings (see the header). Every row is validated before any is trusted: the
# file is local state, yet a row that does not parse must never be read as "no sighting" for some
# workflows and a sighting for others. Rows older than the longest window the gap calculator can
# produce (an 8-year span, doubled) can no longer grant a grace and are dropped on write.
state_row_re='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+'$'\t''[.]github/workflows/[A-Za-z0-9._#-]+'$'\t''[0-9]+$'
state_horizon=$((2 * (8 * 366 + 1) * day + hour))
valid_state() { # <file>: every non-empty row has the three validated fields
  local rc=0
  # BSD grep does not select a line holding a NUL byte, so such a line would pass unseen.
  # shellcheck disable=SC2094 # both sides only read the file
  LC_ALL=C tr -d '\000' <"$1" | cmp -s - "$1" || return 1
  # grep exits 1 only when it read the file and no row failed the pattern; 2 is a failed read.
  grep -qvE "^\$|${state_row_re}" -- "$1" || rc=$?
  [ "$rc" -eq 1 ] || return 1
  # A sighting dated after this sweep would grant a grace that never runs out (a stepped clock, a
  # hand edit). The hour allows for a sweep that started later and has already written.
  awk -F'\t' -v latest="$((now + hour))" '$3 + 0 > latest { bad = 1 } END { exit bad }' "$1"
}
# Records that <repo> <path> is disabled now. A repository name the row format cannot hold is not
# recorded, which only withholds a later grace.
saw_disabled() { # <repo> <path>
  [ "$state_mode" = on ] || return 0
  [[ "$(printf '%s\t%s\t%s' "$1" "$2" "$now")" =~ $state_row_re ]] || return 0
  printf '%s\t%s\t%s\n' "$1" "$2" "$now" >>"$seen_disabled"
}
# The newest time <repo> <path> was seen disabled, from earlier sweeps; 0 when never.
last_seen_disabled() { # <repo> <path>
  [ "$state_mode" = on ] || {
    echo 0
    return 0
  }
  awk -F'\t' -v r="$1" -v p="$2" '$1 == r && $2 == p && $3 + 0 > m { m = $3 + 0 } END { printf "%d\n", m }' "$sightings"
}
# Merges this sweep's sightings into the state file. The file is read again here, so the rows of a
# sweep that finished meanwhile are kept, and replaced by rename, so a reader never sees half of it.
# Two sweeps that both read before either renames can still lose one's new sightings; no lock is
# taken, because a lost sighting only withholds a grace and the workflow is seen again next sweep.
write_state() {
  local dir merged
  dir="$(dirname -- "$state_file")"
  mkdir -p -- "$dir" || return 1
  if [ -e "$state_file" ]; then
    [ -f "$state_file" ] && [ -r "$state_file" ] && valid_state "$state_file" || return 1
    cat -- "$state_file" >>"$seen_disabled" || return 1
  fi
  merged="$(awk -F'\t' -v floor="$((now - state_horizon))" 'NF == 3 && $3 + 0 >= floor { k = $1 FS $2; if (!(k in m) || $3 + 0 > m[k]) m[k] = $3 + 0 }
    END { for (k in m) printf "%s\t%d\n", k, m[k] }' "$seen_disabled" | LC_ALL=C sort)" || return 1
  state_tmp="$(mktemp "${dir}/.silent-scheduled-workflows.XXXXXX")" || return 1
  if [ -n "$merged" ]; then printf '%s\n' "$merged" >"$state_tmp"; else : >"$state_tmp"; fi || return 1
  mv -f -- "$state_tmp" "$state_file" || return 1
  state_tmp=""
}

# Reuse the pinned workflow text already fetched to screen for schedules (#5721).
# A separate list marks text that cannot name a schedule, even through a YAML escape.
# Missing or unusable entries still require their own pinned content read.
# shellcheck disable=SC2016 # GraphQL variables, not shell expansions
files_query='query($owner: String!, $name: String!, $oid: GitObjectID!) {
  repository(owner: $owner, name: $name) {
    object(oid: $oid) {
      ... on Commit {
        oid
        file(path: ".github/workflows") {
          object { ... on Tree { entries { path mode object { ... on Blob { isTruncated text } } } } }
        }
      }
    }
  }
}'
# Mode 33188 or 33261 is a regular file. The text of a symbolic link is only the path it points to.
read_workflow_texts() { # <repo> <pinned head>
  gh api graphql -f query="$files_query" -f owner="${1%%/*}" -f name="${1#*/}" -f oid="$2" \
    2>/dev/null | jq -ces --arg head "$2" '
      select(length == 1) | .[0] | select((.errors // []) == [])
      | .data.repository.object | select(.oid == $head)
      | .file.object.entries
      | select(type == "array" and all(.[]; (.path | type) == "string") and (map(.path) | unique | length) == length)
      | map(select((.mode == 33188 or .mode == 33261) and .object.isTruncated == false)
          | select((.object.text | type) == "string" and .object.text != "")
          | {key: .path, value: (.object.text | if test("schedule|\\\\[xuU]") then . else "" end)})
      | {unscheduled: map(select(.value == "") | .key), text: (map(select(.value != "")) | from_entries)}
    ' 2>/dev/null
}

# Judges every workflow in `workflows` for one repository, with every content and history read pinned
# to <head>. Prints its findings and sets scan_checked, scan_silent and scan_unknown, so the caller can
# confirm the head before reporting.
scan_repo() { # <repo> <pinned head>
  local repo="$1" head="$2" wf_files wf_dir id state path created encoded_path content crons gap_days
  local window limit cutoff cutoff_iso continuity found verdict page rows oldest at result recheck
  local disabled_at files unscheduled workflow_texts workflow_crons='{}' recent="" recent_asked=""
  scan_checked=0
  scan_silent=0
  scan_unknown=0
  # Which workflow files exist on the default branch, from the directory listing. A workflow can stay
  # listed `active` after its file left the default branch (it ran on some other ref), and only a
  # file ON the default branch can fire a schedule. A single file's 404 cannot tell "removed" from
  # "this token cannot read contents", so the directory listing decides: absent from it means
  # removed; present but unreadable is UNKNOWN. An unreadable directory leaves every file unknown,
  # and so does a listing at the Contents API's 1,000-entry cap, which may be truncated.
  if wf_files="$(gh api --method GET "repos/${repo}/contents/.github/workflows" -f ref="${head}" \
    --jq 'if type != "array" or length >= 1000 then "BAD" else (.[] | if (.type | type) != "string" then "BAD" elif .type != "file" then empty elif (.path | type) == "string" and (.path | test("^[^\\n]+$")) then .path else "BAD" end) end' 2>"$err")" &&
    ! grep -qx 'BAD' <<<"$wf_files"; then
    wf_dir=readable
  else
    wf_dir=unreadable
  fi
  files="$(read_workflow_texts "$repo" "$head")" || files='{"unscheduled":[],"text":{}}'
  unscheduled="$(jq -r '.unscheduled[]' <<<"$files")" || unscheduled=""
  workflow_texts="$(jq -c '.text' <<<"$files")" || workflow_texts='{}'
  if [ "$workflow_texts" != '{}' ]; then
    workflow_crons="$(crons_of_batch "$workflow_texts")" || workflow_crons='{}'
  fi
  while IFS=$'\t' read -r id state path created; do
    [ -n "$id" ] || continue
    case "$path" in .github/workflows/*) ;; *) continue ;; esac # dynamic / GitHub-managed
    # Whitelist the documented states: an unknown or future one is never assumed to be active.
    case "$state" in
    active) ;;
    disabled_inactivity) saw_disabled "$repo" "$path" ;;
    disabled_manually)
      saw_disabled "$repo" "$path"
      continue # a decision
      ;;
    disabled_fork | deleted) continue ;; # a policy, or gone
    *)
      echo "QUERY-UNKNOWN ${repo} ${path} — unrecognised workflow state '${state}'"
      scan_unknown=1
      continue
      ;;
    esac
    if [ "$wf_dir" != readable ]; then
      echo "QUERY-UNKNOWN ${repo} ${path} — workflow directory on the default branch unreadable"
      scan_unknown=1
      continue
    fi
    # Both lists hold one path per line, and a listed path holds no newline.
    case $'\n'"$wf_files"$'\n' in *$'\n'"$path"$'\n'*) ;; *) continue ;; esac # removed from the default branch
    case $'\n'"$unscheduled"$'\n' in *$'\n'"$path"$'\n'*) continue ;; esac    # no schedule in the complete file
    if [ "$workflow_crons" = '{}' ] || ! crons="$(jq -er --arg p "$path" '
      .[$p] | select(type == "array" and all(.[]; type == "string")) | join("\n")
    ' <<<"$workflow_crons" 2>/dev/null)"; then
      if ! content="$(jq -er --arg p "$path" '.[$p]' <<<"$workflow_texts" 2>/dev/null)"; then
        # Encode each path segment and pass the pinned commit as a GET field.
        encoded_path="$(jq -rn --arg p "$path" '$p | split("/") | map(@uri) | join("/")')"
        if ! content="$(gh api --method GET -H 'Accept: application/vnd.github.raw' \
          "repos/${repo}/contents/${encoded_path}" -f ref="${head}" 2>"$err")"; then
          echo "QUERY-UNKNOWN ${repo} ${path} — workflow file read failed"
          scan_unknown=1
          continue
        fi
      fi
      if [ -z "$content" ]; then
        echo "QUERY-UNKNOWN ${repo} ${path} — workflow file empty"
        scan_unknown=1
        continue
      fi
      if ! crons="$(crons_of "$content")"; then
        echo "QUERY-UNKNOWN ${repo} ${path} — workflow triggers unparseable"
        scan_unknown=1
        continue
      fi
    fi
    [ -n "$crons" ] || continue # no schedule: silence is not evidence

    # The gap is measured on the union of every cron line's firing days. A line that cannot be
    # parsed, or a schedule that never fires, is UNKNOWN.
    gap_days="$(cron_gap_days "$crons")" || gap_days=0
    if ! is_epoch "$gap_days" || [ "$gap_days" -eq 0 ]; then
      echo "QUERY-UNKNOWN ${repo} ${path} — schedule '$(tr '\n' ';' <<<"$crons" | sed 's/;$//')' unparseable or never fires"
      scan_unknown=1
      continue
    fi
    # The extra day covers where in its day the firing falls; the grace hour covers queueing delay.
    window=$(((gap_days + 1) * day))
    limit=$((2 * window + hour))
    scan_checked=$((scan_checked + 1))

    if [ "$state" = "disabled_inactivity" ]; then
      echo "SILENT-WORKFLOW ${repo} ${path} — schedule disabled by GitHub for repository inactivity"
      scan_silent=1
      continue
    fi

    cutoff=$((now - limit))
    # Too new to have missed a firing yet?
    if ! is_epoch "$created"; then
      echo "QUERY-UNKNOWN ${repo} ${path} — workflow creation time unparseable"
      scan_unknown=1
      continue
    fi
    [ "$created" -gt "$cutoff" ] && continue
    if [ -z "$recent_asked" ]; then
      recent_asked=1
      recent="$(recent_results "$repo")" || recent=""
    fi
    awk -F'\t' -v i="$id" -v c="$cutoff" '$1 == i && $2 >= c && $3 == "true" { hit = 1 } END { exit hit ? 0 : 1 }' <<<"$recent" && continue
    ran_since "$repo" "$id" "$cutoff" && continue
    # 🔴 Never judge a silence by the run list filtered with `event=schedule`: that listing is INCOMPLETE —
    # measured 2026-09-29 on a monthly workflow, it returned 3 runs (newest July) while the
    # unfiltered listing held September's. Read the unfiltered, newest-first listing instead and
    # page back only until a page crosses the window edge.
    found=""
    verdict=""
    for ((page = 1; page <= max_pages; page++)); do
      if ! rows="$(read_run_page "$repo" "$id" "$page")"; then
        verdict="unknown"
        break
      fi
      if [ -z "$rows" ]; then
        verdict="edge"
        break
      fi
      oldest=""
      while IFS=$'\t' read -r at result; do
        oldest="$at"
        if [ "$result" = true ] && [ "$at" -ge "$cutoff" ]; then
          found=1
          break
        fi
      done <<<"$rows"
      [ -n "$found" ] && break
      [ "$oldest" -lt "$cutoff" ] && {
        verdict="edge"
        break
      }
    done
    # A scheduled result inside the window proves the schedule works, whenever it began, so only a
    # missing result needs the schedule's history (and its up to 300 file versions).
    [ -n "$found" ] && continue

    # The creation time is not enough: an old dispatch-only workflow that GAINS a schedule was
    # created long ago, yet its first firing may not be due. And the file's newest commit is not
    # enough either, because unrelated edits (a pin bump every month) would renew that grace
    # forever. So judge the schedule itself: only one that has held today's crons since the window
    # start is judged on its run history.
    cutoff_iso="$(jq -rn --argjson e "$cutoff" '$e | todate')"
    continuity="$(schedule_continuity "$repo" "$path" "$head" "$cutoff_iso" "$crons")"
    case "$continuity" in
    JUDGE) ;;
    GRACE) continue ;;
    "UNKNOWN "*)
      echo "QUERY-UNKNOWN ${repo} ${path} — ${continuity#UNKNOWN }"
      scan_unknown=1
      continue
      ;;
    *)
      echo "QUERY-UNKNOWN ${repo} ${path} — schedule history gave no verdict"
      scan_unknown=1
      continue
      ;;
    esac

    # When this workflow was last seen disabled, from earlier sweeps (see the header).
    disabled_at="$(last_seen_disabled "$repo" "$path")" || disabled_at=""
    if ! is_epoch "$disabled_at"; then
      echo "QUERY-UNKNOWN ${repo} ${path} — disabled-workflow state unreadable"
      scan_unknown=1
      continue
    fi

    if [ "$verdict" = "unknown" ]; then
      echo "QUERY-UNKNOWN ${repo} ${path} — run list read failed"
      scan_unknown=1
    elif [ "$verdict" != "edge" ]; then
      echo "QUERY-UNKNOWN ${repo} ${path} — window not reached within ${max_pages} pages of runs"
      scan_unknown=1
    elif [ "$disabled_at" -gt "$cutoff" ]; then
      # Seen disabled inside the window: it was switched back on after that sighting, so it has not
      # yet been silent for a whole window. A sighting at or before the window start proves nothing.
      # Judged only after the run list was read to the window edge, so the sighting can excuse a
      # silence but never an incomplete read.
      :
    else
      # A run can arrive or finish after page 1 was read. Re-read page 1 before reporting a stop.
      # The re-read goes through the same validated reader as the scan.
      if ! recheck="$(read_run_page "$repo" "$id" 1)"; then
        echo "QUERY-UNKNOWN ${repo} ${path} — run list re-read failed"
        scan_unknown=1
      elif ! awk -F'\t' -v c="$cutoff" '$1 >= c && $2 == "true" { hit = 1 } END { exit hit ? 0 : 1 }' \
        <<<"$recheck"; then
        echo "SILENT-WORKFLOW ${repo} ${path} — no scheduled run succeeded, failed or was skipped in the last $((limit / hour))h (its cron fires at least every ${gap_days}d)"
        scan_silent=1
      fi
    fi
  done <<<"$workflows"
}

# Turns every silence in the scan buffer into an UNKNOWN naming <reason>: a silence whose schedule
# could not be confirmed at the current head is never reported, and never read as clean.
unconfirmed() { # <reason>
  local rewritten
  rewritten="$(awk -v r="$1" '$1 == "SILENT-WORKFLOW" { print "QUERY-UNKNOWN " $2 " " $3 " — silence not confirmed: " r; next } { print }' "$buf")"
  printf '%s\n' "$rewritten" >"$buf"
  scan_silent=0
  scan_unknown=1
}

silent=0
checked=0
repos_read=0
repos_empty=0
max_pages=5
repos_at_once=8
work="$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/silent-scheduled-workflows.XXXXXX")"
unknown=0
# Load the sightings once, into a private copy, so every repository is judged against the same state
# whatever another sweep writes meanwhile.
state_mode=off
seen_disabled=""
sightings=""
state_tmp=""
if [ -n "$state_file" ]; then
  seen_disabled="$work/seen-disabled"
  sightings="$work/sightings"
  : >"$seen_disabled"
  : >"$sightings"
  if [ ! -e "$state_file" ]; then
    state_mode=on
  elif [ -f "$state_file" ] && [ -r "$state_file" ] && cat -- "$state_file" >"$sightings" && valid_state "$sightings"; then
    state_mode=on
  else
    echo "QUERY-UNKNOWN — state file unreadable or malformed; scanned without it"
    unknown=1
  fi
fi

# Judges one repository. Its report goes to standard output and its totals, written last, to
# <files>.totals: read, empty, checked, silent and unknown.
totals() { printf '%s %s %s %s %s\n' "$@" >"${files}.totals"; }
judge_repo() { # <repo> <files>
  local repo="$1" files="$2" branch listing total workflows listed head="" branch_head attempt latest
  local err="${2}.err" buf="${2}.buf" seen_disabled="${2}.disabled"
  : >"$err"
  : >"$seen_disabled"
  # A null or missing default_branch reads as the string "null" through a bare filter; require a
  # non-empty string, or every content read 404s and is skipped as though the file were gone.
  if branch_head="$(default_head "$repo")"; then
    IFS=$'\t' read -r branch head <<<"$branch_head"
  elif ! branch="$(gh api "repos/${repo}" --jq 'if (.default_branch | type) == "string" and .default_branch != "" then .default_branch else "" end')" || [ -z "$branch" ]; then
    echo "QUERY-UNKNOWN ${repo} — default branch read failed"
    totals 0 0 0 0 1
    return 0
  fi
  # Each page also emits its `total_count`, so a successful but short or empty listing is caught
  # rather than read as a repository with nothing scheduled.
  if ! listing="$(gh api --paginate "repos/${repo}/actions/workflows?per_page=100" \
    --jq "${jq_epoch} if (.total_count | type) == \"number\" and (.total_count | floor) == .total_count and (.workflows | type) == \"array\" then (\"TOTAL\t\(.total_count)\", (.workflows[] | if (.id | type) == \"number\" and (.state | type) == \"string\" and (.path | type) == \"string\" and (if (.path | startswith(\".github/workflows/\")) then (.path | test(\"^[.]github/workflows/[A-Za-z0-9._#-]+$\")) else (.path | test(\"^[!-~]+$\")) end) and (.created_at | type) == \"string\" then [.id, .state, .path, (.created_at | epoch)] | @tsv else \"BAD\" end)) else \"BAD\" end")"; then
    echo "QUERY-UNKNOWN ${repo} — workflow list read failed"
    totals 0 0 0 0 1
    return 0
  fi
  total="$(awk -F'\t' '$1 == "TOTAL" { print $2; exit }' <<<"$listing")"
  workflows="$(grep -v $'^TOTAL\t' <<<"$listing" || true)"
  listed="$(grep -c . <<<"$workflows" || true)"
  if ! is_epoch "${total:-x}" || [ "$listed" -ne "$total" ]; then
    echo "QUERY-UNKNOWN ${repo} — workflow list incomplete (${listed} of ${total:-unknown})"
    totals 0 0 0 0 1
    return 0
  fi
  # A record missing a required field would shift the TSV columns and be skipped by the path
  # guard below, so any malformed record makes the whole listing UNKNOWN.
  if grep -qx 'BAD' <<<"$workflows"; then
    echo "QUERY-UNKNOWN ${repo} — workflow list holds a malformed record"
    totals 0 0 0 0 1
    return 0
  fi
  if [ -z "$head" ] && ! head="$(resolve_head "$repo" "$branch")"; then
    # A repository that lists no workflow and that GitHub reports as having no commits has nothing
    # to judge. It is named and counted apart, so the closing line still shows what was examined.
    if [ "$total" -eq 0 ] && repo_is_empty "$repo" "$branch"; then
      echo "EMPTY-REPOSITORY ${repo} — no commits, so no schedule to judge"
      totals 0 1 0 0 0
      return 0
    fi
    echo "QUERY-UNKNOWN ${repo} — default branch head unresolvable"
    totals 0 0 0 0 1
    return 0
  fi
  # Run history is read live, not at the pinned head, so a silence holds only while the head it was
  # judged at is still the head. Confirm that before reporting; if the branch moved, the schedule may
  # have changed or gone, so judge the repository once more at the new head. A branch that moves
  # again turns each silence into UNKNOWN rather than a report.
  for attempt in 1 2; do
    scan_repo "$repo" "$head" >"$buf"
    [ "$scan_silent" -eq 1 ] || break
    if ! latest="$(resolve_head "$repo" "$branch")"; then
      unconfirmed "default branch head unresolvable before reporting"
      break
    fi
    [ "$latest" != "$head" ] || break
    if [ "$attempt" -eq 2 ]; then
      unconfirmed "default branch moved again while it was re-judged"
      break
    fi
    head="$latest"
  done
  cat "$buf"
  totals 1 0 "$scan_checked" "$scan_silent" "$scan_unknown"
}

# One worker per place, because bash 3.2 has no `wait -n`. Each takes every repos_at_once-th repository, so
# a slow one holds up only its own worker.
work_from() { # <first index>
  local index
  for ((index = $1; index < ${#repos[@]}; index += repos_at_once)); do
    # Its own process, so one that ends early doesn't end the worker.
    judge_repo "${repos[index]}" "$work/$index" >"$work/$index.report" </dev/null &
    wait "$!" || :
  done
}
for ((first = 0; first < repos_at_once; first++)); do
  work_from "$first" &
done
wait
for index in "${!repos[@]}"; do
  cat "$work/$index.report"
  # Only a repository that was judged to the end has totals, and only then are its sightings whole.
  if ! read -r was_read was_empty was_checked was_silent was_unknown 2>/dev/null <"$work/$index.totals"; then
    echo "QUERY-UNKNOWN ${repos[index]} — judging ended early"
    unknown=1
    continue
  fi
  repos_read=$((repos_read + was_read))
  repos_empty=$((repos_empty + was_empty))
  checked=$((checked + was_checked))
  [ "$was_silent" -eq 0 ] || silent=1
  [ "$was_unknown" -eq 0 ] || unknown=1
  [ "$state_mode" != on ] || cat "$work/$index.disabled" >>"$seen_disabled"
done

if [ "$state_mode" = on ] && ! write_state; then
  echo "QUERY-UNKNOWN — state file could not be written"
  unknown=1
fi
skipped=""
[ "$repos_empty" -eq 0 ] || skipped="; skipped ${repos_empty} empty repositor(ies)"
echo "CHECKED ${checked} scheduled workflow(s) across ${repos_read} repositor(ies)${skipped}"
finished=1
[ "$unknown" -eq 0 ] || exit 2
[ "$silent" -eq 0 ] || exit 1
exit 0
