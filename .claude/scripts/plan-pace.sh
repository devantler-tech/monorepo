#!/usr/bin/env bash
# plan-pace.sh — say whether each subscription's week will be used up before it resets, read-only.
#
# WHY THIS EXISTS (monorepo#5687)
#   A paced run compares the plan with its line at its own start, so it can skip or speed up. No run
#   can see that all of them together are too few: the week then ends with a share left, which the
#   reset takes away. This script compares the use of a plan's runs with what is still needed, so
#   that whoever reads it can add or take away starts.
#
# WHAT IT READS
#   The reports of the lane's runs, through kagent-lane-runs.sh. Each names the used share of the
#   plan's week and its reset. A run cut off at its deadline may leave no report.
#
# USAGE
#   plan-pace.sh [--plan claude|openai] [--days N] [--now YYYY-MM-DDTHH:MM:SSZ]
#
#   --plan  one plan; default both
#   --days  how many UTC dates of runs to read, today included; default 2, at most 14
#   --now   the time to judge at, for tests and for looking back
#
# OUTPUT (stdout), one line for each plan and one for each week that ended in the time read
#   WEEK <plan> ended used=<percent> last_reading=<time>
#   PACE <plan> <verdict> used=<percent> resets=<time> plan_ends=<time> rate=<r> needed=<n>
#   rate and needed are percent of the week per hour. rate covers the readings of the current week in
#   the time read, from the week's start when that is in it. needed is what uses up the rest from now to
#   plan_ends, the time the plan's week is to be used up (the guide's lead before the reset).
#
#   USED_UP    nothing is left
#   ON_PACE    the rate uses up the week in time
#   TOO_SLOW   it does not: more has to run, or run faster
#   TOO_EARLY  the readings span less than six hours, so a rate would be a guess
#   UNKNOWN    no run of this week left a reading, or the last one is more than eight hours old: longer
#              than the longest gap between starts and a whole run
#
# EXIT CODES
#   0  each plan is USED_UP or ON_PACE
#   1  a plan is TOO_SLOW
#   2  a plan is TOO_EARLY or UNKNOWN and none is TOO_SLOW, a read failed, or a usage error.
#      Never read 2 as on pace.
set -euo pipefail

prog='plan-pace'
fail() {
  printf '%s: UNKNOWN: %s\n' "$prog" "$1" >&2
  exit 2
}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
reader=${PLAN_PACE_READER:-$here/kagent-lane-runs.sh}
plans='claude openai'
days=2
now=''
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || fail "$1 needs a value"
  case "$1" in
  --plan)
    case "$2" in claude | openai) plans=$2 ;; *) fail 'the plan is claude or openai' ;; esac
    ;;
  --days)
    case "$2" in [1-9] | 1[0-4]) days=$2 ;; *) fail 'days is a number from 1 to 14' ;; esac
    ;;
  --now) now=$2 ;;
  *) fail "unknown argument: $1" ;;
  esac
  shift 2
done
[ -n "$now" ] || now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
jq -en --arg t "$now" '$t | fromdateiso8601' >/dev/null 2>&1 || fail 'the time is not YYYY-MM-DDTHH:MM:SSZ'

# The UTC dates to read, newest last.
dates=$(jq -rn --arg t "$now" --argjson n "$days" \
  '($t | fromdateiso8601) as $s | range($n - 1; -1; -1) | $s - . * 86400 | todate[0:10]')

# readings <plan>: one line "<ended> <used> <resets>" for each run of the plan that named its week.
readings() {
  local stores agent limit store known date run report
  case "$1" in
  claude)
    stores='agentic-engineer agentic-engineer-claude-2 agent-improver'
    agent='claude-subscription' limit='seven_day'
    ;;
  openai)
    stores='agentic-engineer-openai agentic-engineer-openai-2 agentic-engineer-openai-3 agent-improver'
    agent='openai-subscription' limit='primary of 10080 minutes'
    ;;
  esac
  for store in $stores; do
    known=$("$reader" list --store "$store") || return 1
    for date in $dates; do
      # A date without a folder has no runs yet. Asking for it would be an error.
      grep -qxF -- "$date" <<<"$known" || continue
      for run in $("$reader" list "$date" --store "$store" || echo failed); do
        [ "$run" != failed ] || return 1
        if ! report=$("$reader" report "$run" --store "$store" 2>&1); then
          # A run that was cut off may have left no report. Any other failure would hide a reading.
          [[ "$report" == *'(not-found)' ]] || return 1
          continue
        fi
        # Every report names its agent and its end. One that does not, or whose limit has another form, is
        # broken and may hide a reading. One without a limit is a run that could not read it.
        printf '%s\n' "$report" | awk -v agent="$agent" -v limit="$limit" '
          /^## / { exit }
          /^- Agent: ./ { named = 1; mine = index($0, agent) > 0 }
          /^- Ended: [0-9-]+T[0-9:]+Z$/ { ended = $3 }
          index($0, "- Usage limit " limit ": ") == 1 {
            line = substr($0, length("- Usage limit " limit ": ") + 1)
            if (split(line, part, "% used, resets ") == 2) { used = part[1]; resets = part[2] } else broken = 1
          }
          END {
            if (!named || ended == "" || broken) exit 1
            if (mine && used != "") print ended, used, resets
          }' || return 1
      done
    done
  done
}

slow=0 unsure=0
for plan in $plans; do
  # How long before its reset a week is to be used up, in hours: the guide's lead for the plan.
  case "$plan" in claude) lead=6 ;; openai) lead=72 ;; esac
  found=$(readings "$plan") || fail "the runs of the $plan plan could not be read"
  result=$(printf '%s\n' "$found" | jq -Rrn --arg plan "$plan" --arg now "$now" \
    --argjson lead "$lead" --argjson days "$days" '
    def seconds: fromdateiso8601;
    def round2: . * 100 | round / 100;
    ($now | seconds) as $n
    | [inputs | select(. != "") | split(" ")
       | {at: (.[0] | seconds), used: (.[1] | tonumber + 0), resets: (.[2] | seconds)}
       | select(.at <= $n)] | sort_by(.at) as $all
    # A reset is named to the second and can shift by a few, so weeks are told apart by the hour.
    | (reduce $all[] as $r ([];
        if length > 0 and ((.[-1][-1].resets - $r.resets) | fabs) < 3600
        then .[-1] += [$r] else . + [[$r]] end)) as $weeks
    | ($weeks | if length > 0 and .[-1][-1].resets > $n then .[-1] else null end) as $week
    | ($weeks[: ($weeks | length) - (if $week then 1 else 0 end)][]
       | "WEEK \($plan) ended used=\(map(.used) | max) last_reading=\(.[-1].at | todate)"),
      if $week == null then "PACE \($plan) UNKNOWN"
      else
        $week[-1] as $last
        | ($last.resets - 7 * 86400) as $start
        # The week starts at nothing used, which is a reading too when it lies in the time read.
        | (if $start >= ($n - $days * 86400) then {at: $start, used: 0} else $week[0] end) as $first
        | ($last.resets - $lead * 3600) as $end
        | (($last.at - $first.at) / 3600) as $span
        | (100 - $last.used) as $left
        # Past the plan the rest is due before the reset.
        | ((if $end > $n then $end else $last.resets end) - $n) as $time
        | ($left / ($time / 3600)) as $needed
        | (if $span > 0 then ($last.used - $first.used) / $span else 0 end) as $rate
        | (if $left <= 0 then "USED_UP" elif $n - $last.at > 8 * 3600 then "UNKNOWN" elif $span < 6 then "TOO_EARLY"
           elif $rate >= $needed then "ON_PACE" else "TOO_SLOW" end) as $verdict
        | "PACE \($plan) \($verdict) used=\($last.used) resets=\($last.resets | todate)"
          + " plan_ends=\($end | todate) rate=\($rate | round2) needed=\($needed | round2)"
      end') || fail "the $plan readings could not be understood"
  printf '%s\n' "$result"
  case "$result" in
  *"PACE $plan TOO_SLOW"*) slow=1 ;;
  *"PACE $plan USED_UP"* | *"PACE $plan ON_PACE"*) ;;
  *) unsure=1 ;;
  esac
done
[ "$slow" = 0 ] || exit 1
[ "$unsure" = 0 ] || exit 2
