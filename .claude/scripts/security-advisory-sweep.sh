#!/usr/bin/env bash
#
# security-advisory-sweep.sh — list the private vulnerability reports waiting across an organization,
# and report any that has outrun the security policy (monorepo#4294).
#
# Why this exists. Private vulnerability reporting is on across the portfolio. A report arrives as a
# repository security advisory in state `triage`, and no other survey read looks at advisories: on
# 2026-10-17 an outside contributor reported a real vulnerability this way, and it was handled only
# because the maintainer linked it. The security policy promises the reporter an answer within three
# business days, so a report nobody reads is a broken promise.
#
# What it prints. Only the repository, the GHSA id, the state, the severity and the age. Never the
# summary, the description, the reporter or any other advisory text: that text stays private until
# the advisory is published, and an outsider wrote it. Every printed field must match a fixed shape
# first. A value in any other shape is reported UNKNOWN and is never echoed.
#
# Windows, from the security policy's "What Happens Next" (devantler-tech/.github, SECURITY.md):
#   triage  accept or decline within three business days: the deadline is the same time of day on
#           the third weekday (Monday to Friday, in UTC) after the report. There is no holiday
#           calendar, so a holiday can only make the sweep flag a report early, never late.
#   draft   a fixed release within 14 days for critical and high severity, and 90 days for medium
#           and low. A draft with no severity yet is held to 14 days.
# Both count from the advisory's `created_at`. The printed age is in calendar days.
#
# Reads, in order (about two REST calls per public repository, plus two):
#   1. the organization's repositories, every page. Archived repositories are skipped, and so are
#      private ones: GitHub offers private vulnerability reporting and repository advisories only on
#      public repositories, and answers 404 for a private one (measured 2026-10-17).
#   2. each public repository's advisories in state `triage`, then in state `draft`.
#   3. the CONTROL: the organization's advisories with no state filter. Only an organization owner or
#      security manager may read it, and that is what makes it a control. A repository read by
#      anyone else returns published advisories only, so an empty filtered read can mean "nothing
#      reported" or "not allowed to see". The control's `triage` and `draft` advisories in the swept
#      repositories must match the filtered reads exactly, or the sweep is UNKNOWN.
#
# The reads of step 2 run a few at a time, because one after another they took nearly as long as a
# command may (monorepo#5721). Each has a file of its own in a private directory, which the exit
# removes. It holds the four fields the verdict needs and no advisory text. It also has a marker
# that only a finished read gets. No marker means UNKNOWN.
#
# A failed request, a partial set of pages, output that does not parse, an empty answer and a control
# that disagrees are all UNKNOWN. `gh api --paginate` stops at the first failed page AFTER printing
# the pages before it, so only its exit status, never how much it printed, says a read finished.
#
# Usage:
#   security-advisory-sweep.sh [--org <login>] [--now <epoch-seconds>]
#
# Output, one line per item:
#   ADVISORY <owner/repo> <GHSA-id> state=<triage|draft> severity=<level|unset> age=<n>d window=<3bd|<n>d> <OPEN|OVERDUE>
#     (`bd` is business days, `d` calendar days)
#   QUERY-UNKNOWN <owner/repo|org> — <what failed>
#   CHECKED <n> open advisor(ies) across <m> public repositor(ies); skipped <a> archived, <p> private
#     (always last, so a clean exit shows what it examined)
#
# Exit codes:
#   0  every open advisory is inside its window, or there is none and the control agrees
#   1  at least one OVERDUE advisory
#   2  UNKNOWN: a failed, partial, malformed or unconfirmed read (never "no reports"), or a usage error

set -euo pipefail

# Installed before any work: an abort before the end must never read as a verdict. bash 3.2 can
# report it as 0 (clean) and bash 5 as 1 (a finding), so any exit before the end is UNKNOWN.
finished=0
answers=""
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap.
cleanup() {
  local rc=$?
  # A read still running after an abort must not write into a directory that is being removed.
  wait
  [ -z "$answers" ] || rm -rf "$answers"
  if [ "$finished" != 1 ]; then
    echo "security-advisory-sweep: aborted before finishing; reporting UNKNOWN" >&2
    rc=2
  fi
  exit "$rc"
}
trap cleanup EXIT

usage() {
  sed -n '/^# Usage:/,/^# Output, one line per item:/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2
  finished=1
  exit 2
}

fail_usage() {
  echo "security-advisory-sweep: $1" >&2
  finished=1
  exit 2
}

org="devantler-tech"
now=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --org)
    [ "$#" -ge 2 ] || usage
    org="$2"
    shift 2
    ;;
  --now)
    [ "$#" -ge 2 ] || usage
    now="$2"
    shift 2
    ;;
  *) usage ;;
  esac
done

# A here-string, not a pipe: `grep -q` stops reading early, and the writer's SIGPIPE would become the
# status under pipefail. LC_ALL=C keeps the ranges ASCII on every bash and locale.
LC_ALL=C grep -Eq '^[A-Za-z0-9][A-Za-z0-9-]*$' <<<"$org" || fail_usage "--org must be a GitHub login"
if [ -z "$now" ]; then
  now="$(date -u +%s)"
fi
LC_ALL=C grep -Eq '^[0-9]+$' <<<"$now" || fail_usage "--now must be whole seconds since the epoch"
command -v gh >/dev/null 2>&1 || fail_usage "gh is not installed"
command -v jq >/dev/null 2>&1 || fail_usage "jq is not installed"

unknown=0
overdue=0
open_count=0
swept=0
archived_count=0
private_count=0
swept_repos=""
archived_repos=""
failed_repos=""
seen=""

report_unknown() { # <subject> <what failed>
  printf 'QUERY-UNKNOWN %s — %s\n' "$1" "$2"
  unknown=1
}

finish() {
  echo "CHECKED ${open_count} open advisor(ies) across ${swept} public repositor(ies); skipped ${archived_count} archived, ${private_count} private"
  finished=1
  [ "$unknown" -eq 0 ] || exit 2
  [ "$overdue" -eq 0 ] || exit 1
  exit 0
}

in_list() { # <line> <newline-separated list>
  grep -Fxq -- "$1" <<<"$2"
}

# Project the rows from every page of one GET. Each page must be an array and there must be at least
# one. All projections emit no rows for an empty list.
read_pages() { # <api path> <projection> [<jq arguments>...]
  local endpoint="$1" projection="$2" raw
  local filter='if length > 0 and all(.[]; type == "array") then add else "" | halt_error(30) end'
  local empty_pages_re=$'^([ \t\r\n]*\\[[ \t\r\n]*\\])+[ \t\r\n]*$'
  shift 2
  raw="$(gh api --paginate "$endpoint" 2>/dev/null)" || return 30
  # Most filtered reads are empty. Recognize only one or more complete empty arrays, with JSON
  # whitespace, after gh succeeds. Every other response still goes through the full parser.
  [[ "$raw" =~ $empty_pages_re ]] && return 0
  # Distinguish a projection error from malformed JSON without depending on jq's parse exit code.
  jq -crs "$@" "$filter | try ($projection) catch (\"\" | halt_error(31))" <<<"$raw" 2>/dev/null
}

# Read both states of every public repository, eight reads at a time. bash 3.2 has no `wait -n`,
# so each group of eight ends before the next one starts.
reads_at_once=8
read_ahead() { # <repository discovery rows>
  local repo kind state answer running=0
  answers="$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/security-advisory-sweep.XXXXXX")" || return 1
  while IFS=$'\t' read -r repo kind; do
    [ "$kind" = public ] || continue
    for state in triage draft; do
      # The validated owner contains no underscores, so replacing the slash keeps keys distinct.
      answer="${answers}/${repo/\//_}.${state}"
      (
        umask 077
        # Only validated verdict rows go to disk. A partial response cannot set the finish marker.
        if read_pages "repos/${repo}/security-advisories?state=${state}&per_page=100" \
          "$advisory_row" --arg state "$state" --arg re "$ghsa_re" >"${answer}.rows"; then
          : >"${answer}.finished"
        elif [ "$?" -eq 31 ]; then
          : >"${answer}.unparsed"
        fi
      ) </dev/null &
      running=$((running + 1))
      if [ "$running" -ge "$reads_at_once" ]; then
        wait
        running=0
      fi
    done
  done <<<"$1"
  wait
}

ghsa_re='GHSA(-[23456789cfghjmpqrvwx]{4}){3}'

# One advisory from a filtered read -> "<id>\t<severity>\t<created epoch>", or MALFORMED. The state
# must be the one asked for: a filter the API ignored is a malformed read, not a different answer.
# shellcheck disable=SC2016 # jq program text; $state and $re are jq variables.
advisory_row='
  .[] |
  if type == "object" and (.ghsa_id | type) == "string" and (.ghsa_id | test("^" + $re + "$"))
     and .state == $state
     and (.created_at | type) == "string"
     and (.created_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
     and (.severity == null
          or ((.severity | type) == "string" and (.severity | test("^(critical|high|medium|low)$"))))
  then [.ghsa_id, (.severity // "unset"), (.created_at | fromdateiso8601 | floor | tostring)] | @tsv
  else "MALFORMED" end'

# One advisory from the control -> "<owner/repo> <id> <state>" for triage and draft, nothing for a
# published, closed or withdrawn one, and MALFORMED for anything else. The repository comes from the
# advisory's own API URL, whose id must match the advisory's.
# shellcheck disable=SC2016 # jq program text; $re is a jq variable.
control_row='
  .[] |
  if (.state | type) == "string" and (.state | test("^(triage|draft|published|closed|withdrawn)$"))
     and (.ghsa_id | type) == "string" and (.ghsa_id | test("^" + $re + "$"))
     and (.url | type) == "string"
     and (.url | test("/repos/[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+/security-advisories/" + $re + "$"))
  then
    if .state == "triage" or .state == "draft" then
      (.url | capture("/repos/(?<repo>[^/]+/[^/]+)/security-advisories/(?<id>[^/]+)$")) as $u
      | if $u.id == .ghsa_id then [$u.repo, .ghsa_id, .state] | join(" ") else "MALFORMED" end
    else empty end
  else "MALFORMED" end'

# Set `deadline` to the same time of day on the <n>th weekday after <epoch>, in UTC. Day 0 of the
# epoch was a Thursday, so (days + 4) % 7 is the weekday with 0 for Sunday and 6 for Saturday.
business_deadline() { # <epoch> <n>
  local remaining="$2" weekday
  deadline="$1"
  while [ "$remaining" -gt 0 ]; do
    deadline=$((deadline + 86400))
    weekday=$(((deadline / 86400 + 4) % 7))
    if [ "$weekday" -ge 1 ] && [ "$weekday" -le 5 ]; then
      remaining=$((remaining - 1))
    fi
  done
}

sweep_state() { # <owner/repo> <triage|draft>
  local repo="$1" state="$2" rows id severity created age_s window deadline verdict
  local answer="${answers}/${repo/\//_}.${state}"
  if [ -e "${answer}.unparsed" ]; then
    report_unknown "$repo" "the ${state} advisory read did not parse"
    failed_repos+="${repo}"$'\n'
    return 0
  fi
  if [ ! -e "${answer}.finished" ] || ! rows="$(<"${answer}.rows")"; then
    report_unknown "$repo" "the ${state} advisory read failed or returned a partial set of pages"
    failed_repos+="${repo}"$'\n'
    return 0
  fi
  while IFS=$'\t' read -r id severity created; do
    [ -n "$id" ] || continue
    if [ "$id" = MALFORMED ]; then
      report_unknown "$repo" "a ${state} advisory had an unexpected shape, so it is not printed"
      failed_repos+="${repo}"$'\n'
      continue
    fi
    age_s=$((now - created))
    [ "$age_s" -ge 0 ] || age_s=0
    case "${state}:${severity}" in
    triage:*)
      window=3bd
      business_deadline "$created" 3
      ;;
    draft:medium | draft:low)
      window=90d
      deadline=$((created + 90 * 86400))
      ;;
    *)
      window=14d
      deadline=$((created + 14 * 86400))
      ;;
    esac
    if [ "$now" -gt "$deadline" ]; then
      verdict=OVERDUE
      overdue=1
    else
      verdict=OPEN
    fi
    printf 'ADVISORY %s %s state=%s severity=%s age=%sd window=%s %s\n' \
      "$repo" "$id" "$state" "$severity" "$((age_s / 86400))" "$window" "$verdict"
    open_count=$((open_count + 1))
    seen+="${repo} ${id} ${state}"$'\n'
  done <<EOF
$rows
EOF
}

# 1. Discovery.
# shellcheck disable=SC2016 # jq program text; $org is a jq variable.
if repo_rows="$(read_pages "orgs/${org}/repos?type=all&per_page=100" '
  .[] |
  if (.full_name | type) == "string"
     and (.full_name | test("^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$"))
     and ((.full_name | split("/")[0] | ascii_downcase) == ($org | ascii_downcase))
     and (.archived | type) == "boolean" and (.private | type) == "boolean"
  then [.full_name, (if .archived then "archived" elif .private then "private" else "public" end)] | @tsv
  else "MALFORMED" end' --arg org "$org")"; then
  :
elif [ "$?" -eq 31 ]; then
  report_unknown "$org" "repository discovery did not parse"
  finish
else
  report_unknown "$org" "repository discovery failed or returned a partial set of pages"
  finish
fi
if [ -z "$repo_rows" ]; then
  report_unknown "$org" "repository discovery returned no repositories"
  finish
fi
if in_list MALFORMED "$repo_rows"; then
  report_unknown "$org" "repository discovery returned a repository with an unexpected shape"
  finish
fi

# 2. The filtered reads.
if ! read_ahead "$repo_rows"; then
  report_unknown "$org" "the filtered reads could not be started"
  finish
fi
while IFS=$'\t' read -r repo kind; do
  case "$kind" in
  archived)
    archived_count=$((archived_count + 1))
    archived_repos+="${repo}"$'\n'
    ;;
  private)
    private_count=$((private_count + 1))
    ;;
  *)
    swept=$((swept + 1))
    swept_repos+="${repo}"$'\n'
    sweep_state "$repo" triage
    sweep_state "$repo" draft
    ;;
  esac
done <<EOF
$repo_rows
EOF

# 3. The control.
if control_rows="$(read_pages "orgs/${org}/security-advisories?per_page=100" "$control_row" --arg re "$ghsa_re")"; then
  :
elif [ "$?" -eq 31 ]; then
  report_unknown "$org" "the control read did not parse"
  finish
else
  report_unknown "$org" "the control read of every advisory failed; it needs an organization owner or security manager"
  finish
fi
expected=""
while read -r repo id state; do
  [ -n "$repo" ] || continue
  if [ "$repo" = MALFORMED ]; then
    report_unknown "$org" "the control returned an advisory with an unexpected shape, so it is not printed"
    continue
  fi
  # Archived repositories are outside the census; a repository whose read already failed is UNKNOWN.
  if in_list "$repo" "$archived_repos" || in_list "$repo" "$failed_repos"; then
    continue
  fi
  if ! in_list "$repo" "$swept_repos"; then
    report_unknown "$repo" "the control lists ${id} as ${state} in a repository the sweep did not read"
    continue
  fi
  expected+="${repo} ${id} ${state}"$'\n'
  if ! in_list "${repo} ${id} ${state}" "$seen"; then
    report_unknown "$repo" "the control lists ${id} as ${state}, but the filtered read did not return it"
  fi
done <<EOF
$control_rows
EOF
while read -r repo id state; do
  [ -n "$repo" ] || continue
  in_list "$repo" "$failed_repos" && continue
  if ! in_list "${repo} ${id} ${state}" "$expected"; then
    report_unknown "$repo" "the filtered read returned ${id} as ${state}, but the control did not list it"
  fi
done <<EOF
$seen
EOF

finish
